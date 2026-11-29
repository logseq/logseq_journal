(** Serialize action deliveries to a non-reentrant application reducer.

    {1 TLDR}

    The dispatcher owns the currently outstanding delivery and the FIFO of
    reentrant submissions. The runner executes each [Deliver] synchronously
    and reports [Delivery_returned] after that call returns. A step emits at
    most one instruction. *)

module Make (Action : sig
    type t

    val show : t -> string
    val gen : t QCheck.Gen.t
  end) : sig
  type input_event = Submit of Action.t | Delivery_returned
  type output_instruction = private Deliver of Action.t
  type init_error = |

  include
    Stm_spec.S
    with type config = unit
     and type init_error := init_error
     and type input_event := input_event
     and type output_instruction := output_instruction

  (** {1 Minimal usage example}

      Given a [state] reference initialized via [initial ()] and a synchronous
      [deliver] callback, submit work with [advance (Submit action)]. The
      callback may reenter [advance] with additional submissions.
      {[
        let rec advance event =
          let { next; effects } = step !state event in
          state := next;
          match effects with
          | [] -> ()
          | effects ->
            List.iter (fun (Deliver action) -> deliver action) effects;
            advance Delivery_returned
      ]} *)

  (** {1 Lifecycle and recovery}

      An idle submission requests delivery immediately. Submissions during
      delivery wait in arrival order. Each return requests the oldest pending
      delivery, or leaves the dispatcher idle if there are none. A return
      while idle leaves the dispatcher unchanged. *)

  (** {1 Observation and helpers} *)

  module Test :
    Stm_spec.TEST
    with type t = t
     and type input_event = input_event
     and type output_instruction = output_instruction
     and type transition = transition
     and type config = config
     and type init_error = init_error
end
