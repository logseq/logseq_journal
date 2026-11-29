(** Refresh admission diagnostics for the current graph.

    {1 TLDR}

    This pure machine tracks the diagnostics panel and correlates asynchronous
    inspection results. The caller owns the graph lifecycle and runs the
    instructions. A refresh during an inspection queues one follow-up. *)

type t

type observation =
  | Unavailable
  | Loading
  | Available of Worker_pure_data.admission_inspection

type result =
  | Inspected of Worker_pure_data.admission_inspection
  | Inspection_unavailable

type graph_status =
  { graph_generation : int
  ; graph_open : bool
  }

type input_event =
  | Opened of graph_status
  | Refresh_requested of graph_status
  | Inspection_completed of Journal_graph_request.admission_request * result
  | Closed

type output_instruction = Inspect_admission of Journal_graph_request.admission_request
type config = unit
type init_error = |

include
  Stm_spec.S
  with type t := t
   and type input_event := input_event
   and type output_instruction := output_instruction
   and type config := config
   and type init_error := init_error

(** {1 Minimal usage example}

    The caller provides [graph_generation] and [send_inspection]:
    {[
      let state = ref (match initial () with Ok state -> state | Error _ -> .) in
      let dispatch event =
        let { next; effects } = step !state event in
        state := next;
        List.iter (fun (Inspect_admission ticket) -> send_inspection ticket) effects
      in
      dispatch (Opened { graph_generation; graph_open = true })
    ]}
    Deliver the worker result as [Inspection_completed] with the original
    ticket on a later serialized turn. *)

(** {1 Lifecycle and recovery}

    A ticket binds a request to both its graph and request generations. It is
    process-local. Closing the panel or switching to another graph invalidates
    the active ticket. A late completion leaves the current state unchanged.
    When the graph is unavailable, an open panel waits for a refresh with an
    open graph. *)

(** {1 Observation and helpers} *)

val observation : t -> observation

module Test :
  Stm_spec.TEST
  with type t = t
   and type input_event = input_event
   and type output_instruction = output_instruction
   and type transition = transition
   and type config = config
   and type init_error = init_error
