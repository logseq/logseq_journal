(** {1 TLDR}

    Hosts at most one worker session on a reusable, process-wide OCaml Domain.
    The runtime owns the Domain and session resources. A successful [start]
    returns an initialized client. [stop] waits for that session to settle and
    leaves the Domain available for reuse. *)

type state =
  | Not_started
  | Idle
  | Attached
  | Stopping
  | Stopped
  | Terminal

val start
  :  runtime_epoch:Journal_worker_ids.Runtime.epoch
  -> ('config, 'request, 'response, 'push) Journal_worker.Service.t
  -> 'config
  -> (('request, 'response, 'push) Journal_worker.client, string) result

(** Cooperatively removes one attached session. This never joins the
    process-wide Worker Domain. *)
val stop : ('request, 'response, 'push) Journal_worker.client -> unit

(** {1 Minimal usage example}

    The caller supplies [runtime_epoch], [service], [config] and [use_client].
    {[
      match start ~runtime_epoch service config with
      | Error _ as error -> error
      | Ok client ->
        Fun.protect ~finally:(fun () -> stop client) (fun () -> Ok (use_client client))
    ]} *)

(** {1 Lifecycle and recovery}

    The runtime uses this pure machine to make decisions under its control
    mutex. The runtime executes the instructions and reports completion.
    Startup reserves a single spawn before publishing [Idle]. Session
    completion releases the attachment, including after startup fails. Final
    shutdown reserves a single join and publishes [Stopped] after any session
    and Domain have settled. A completion outside its owning phase leaves the
    state unchanged. [Terminal] rejects future starts and can still be shut
    down. *)
module Lifecycle : sig
  type t

  type input_event =
    | Start_requested
    | Domain_spawned
    | Domain_spawn_failed
    | Attach_requested
    | Session_finished
    | Loop_failed
    | Shutdown_requested
    | Shutdown_finished

  type start_error =
    | Busy
    | Not_running
    | Already_stopped
    | Unrecoverable

  type output_instruction =
    | Spawn_domain
    | Await_spawn
    | Start_ready
    | Start_rejected of start_error
    | Attach_session
    | Join_domain
    | Stop_session_and_join_domain
    | Await_shutdown

  type config = unit
  type init_error = |

  include Stm_spec.S
    with type t := t
     and type input_event := input_event
     and type output_instruction := output_instruction
     and type config := config
     and type init_error := init_error

  (** A reserved spawn still appears as [Not_started]. A loop failure during
      shutdown appears as [Terminal] until the join owner finishes. *)
  val phase : t -> state
end

module Test : Stm_spec.TEST
  with type t = Lifecycle.t
   and type input_event = Lifecycle.input_event
   and type output_instruction = Lifecycle.output_instruction
   and type config = Lifecycle.config
   and type init_error = Lifecycle.init_error
   and type transition = Lifecycle.transition

(** {1 Observation and helpers} *)

type diagnostics =
  { state : state
  ; spawn_count : int
  ; join_count : int
  ; worker_domain_id : Journal_worker_ids.Worker.domain_id option
  ; active_sessions : int
  ; peak_active_sessions : int
  ; idle_wait_count : int
  ; backend_run_count : int
  ; backend_running : bool
  ; coordinator_start_count : int
  ; active_coordinators : int
  ; peak_active_coordinators : int
  ; coordinator_yield_count : int
  ; configured_concurrency_limit : int option
  ; queued_requests : int
  ; active_request_fibers : int
  ; waiting_request_fibers : int
  ; active_handlers : int
  ; peak_active_handlers : int
  ; active_background_fibers : int
  ; peak_active_background_fibers : int
  ; logical_live_fibers : int
  ; request_queue_wait_count : int
  ; max_request_queue_wait_ns : int64
  ; handler_wall_count : int
  ; max_handler_wall_ns : int64
  ; cancellation_unwind_count : int
  ; max_cancellation_unwind_ns : int64
  ; session_cancellation_duration_ns : int64 option
  ; shutdown_duration_ns : int64 option
  ; backend_identity : string
  ; backend_version : string
  }

module For_testing : sig
  val diagnostics : unit -> diagnostics
  val await_state : state -> unit
  val await_idle_wait_count : int -> unit

  (** Stops and joins the process-wide Worker Domain exactly once when a
      Domain was successfully spawned. *)
  val final_shutdown : unit -> unit

  val crash_worker_loop : unit -> unit
  val fail_next_spawn : exn -> unit
end
