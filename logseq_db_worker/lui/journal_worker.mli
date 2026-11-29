(** {1 TLDR}

    Typed domain-0 client and Worker Domain service contract. Services own their
    session state; clients enqueue requests and receive correlated outcomes.
    [send] reports admission, not completion. Latest controls can supersede
    queued state independently of ordinary request admission.
    {!Lifecycle} owns the client phase and orders shutdown instructions. The
    runner commits each transition before executing its instructions, and
    confirms stop only after it clears the retained controls.

    {1 Minimal usage example}

    Given a ready [client] and service [request], retain the admitted ID and
    match it against later {!event} responses:
    {[
      match send client request with
      | Accepted request_id -> track request_id
      | Full | Not_ready | Stopping -> defer_request request
    ]}
    [track] and [defer_request] are caller-supplied callbacks. Cancellation does
    not imply rollback of an already accepted durable operation.

    {1 Construction and validation} *)

type mono_clock = Eio.Time.Mono.ty Eio.Resource.t
type net = [ `Generic ] Eio.Net.ty Eio.Resource.t
type data_dir = Eio.Fs.dir_ty Eio.Path.t
type environment = Journal_worker_eio_backend.environment

(** A client-bound capability for one reply. New tickets retire older replies
    on the same topic. Tickets cannot be forged or transferred to another client. *)
type control_ticket

type control_admission =
  | Reply of control_ticket
  | Latest of
      { topic : int
      ; key : string
      ; invalidates : int option
      }

type control_send_result =
  | Control_accepted
  | Control_duplicate
  | Control_stale
  | Control_not_ready
  | Control_stopping
  | Control_unsupported

module Session_context : sig
  type 'push t

  val switch : 'push t -> Eio.Switch.t
  val environment : 'push t -> environment
  val clock : 'push t -> mono_clock
  val net : 'push t -> net
  val data_dir : 'push t -> data_dir option
  val emit : 'push t -> topic:Journal_worker_ids.Worker.push_topic -> 'push -> unit
  val fork_daemon : 'push t -> name:string -> (unit -> unit) -> unit

  (** Register one current reply capability in a configured fixed topic.
      Supersedes its previous ticket and pending reply: the service must cancel
      the previous obligation before issuing a replacement. Returns [None]
      during stop or while an invalidating latest update is pending. *)
  val issue_control : 'push t -> topic:int -> control_ticket option

  (** Number of distinct latest-state keys admitted on this session's topic,
      including superseded/coalesced updates and updates whose ordinary request
      was full or cancelled. Identical consecutive keys do not advance it.
      [None] means no latest-state admission; reply topics also return [None].
      Read atomically under the control mutex; this is not a handler count and
      may already include an update newer than the executing handler. *)
  val latest_control_version : 'push t -> topic:int -> int option
end

module Request_context : sig
  type 'push t

  val request_id : 'push t -> Journal_worker_ids.Worker.request_id
  val switch : 'push t -> Eio.Switch.t
  val environment : 'push t -> environment
  val clock : 'push t -> mono_clock
  val net : 'push t -> net
  val data_dir : 'push t -> data_dir option
  val emit : 'push t -> topic:Journal_worker_ids.Worker.push_topic -> 'push -> unit
end

type 'response outcome =
  | Completed of 'response
  | Failed of string
  | Cancelled
  | Shutdown

type ('response, 'push) event =
  | Response of
      { runtime_epoch : Journal_worker_ids.Runtime.epoch
      ; worker_generation : Journal_worker_ids.Worker.generation
      ; request_id : Journal_worker_ids.Worker.request_id
      ; outcome : 'response outcome
      }
  | Push of
      { runtime_epoch : Journal_worker_ids.Runtime.epoch
      ; worker_generation : Journal_worker_ids.Worker.generation
      ; push_sequence : Journal_worker_ids.Worker.push_sequence
      ; topic : Journal_worker_ids.Worker.push_topic
      ; payload : 'push
      }
  | Terminal of
      { runtime_epoch : Journal_worker_ids.Runtime.epoch
      ; worker_generation : Journal_worker_ids.Worker.generation
      ; error : string
      }

type send_result =
  | Accepted of Journal_worker_ids.Worker.request_id
  | Full
  | Not_ready
  | Stopping

type ('request, 'response, 'push) client

module Service : sig
  type concurrency =
    | Serial
    | Concurrent of { max_in_flight : int }

  type ('config, 'request, 'response, 'push) t

  (** [discard_response] settles a successful handler result that cancellation,
      stop or handler-switch failure prevents from being published. It runs once
      in the Worker Domain, under cancellation protection, outside Mailbox locks,
      before the replacement terminal is observable. It may perform cleanup I/O;
      an exception is a fatal Service error. Published results retain ownership.
      The Service still owns cleanup of all retained resources at shutdown.

      [request_settled] records that an Accepted request can no longer execute
      its unique creator. It runs in the Worker Domain, protected and outside
      Mailbox locks, after the handler Switch and discarded-result cleanup,
      before terminal publication. It also covers requests cancelled/stopped
      before their handler starts. It grants no physical resource release ACK. *)
  val create
    :  push_topic_count:int
    -> concurrency:concurrency
    -> ?merge_push:(topic:Journal_worker_ids.Worker.push_topic -> 'push -> 'push -> 'push)
    -> ?data_directory:('config -> (string, string) result)
    -> ?control_topic_count:int
    -> ?classify_control:('request -> control_admission option)
    -> ?handle_control:('state -> 'request -> unit)
    -> ?discard_response:('state -> request_id:Journal_worker_ids.Worker.request_id -> 'request -> 'response -> unit)
    -> ?request_settled:('state -> request_id:Journal_worker_ids.Worker.request_id -> 'request -> unit)
    -> init:('push Session_context.t -> 'config -> ('state, string) result)
    -> handle:
         ('push Request_context.t -> 'state -> 'request -> ('response, string) result)
    -> shutdown:('state -> unit)
    -> unit
    -> ('config, 'request, 'response, 'push) t
end

(** Non-blocking domain-0 data enqueue. For a classified [Latest] update, its
    short control state is mirrored before data admission, including on [Full].
    Its data handler waits for that control version (or a newer coalesced version)
    after taking its ordinary handler permit and before invoking the data handler.
    Other data work keeps existing
    FIFO/backpressure and response semantics. *)
val send : ('request, 'response, 'push) client -> 'request -> send_result

(** Non-blocking domain-0 control submission. Fixed topics (at most 64) retain
    one pending payload each. A topic has one role; a latest topic keeps a fixed
    invalidation target throughout the session. Replies accept only the current client ticket and
    first answer; latest updates coalesce identical complete state keys and
    revoke unclaimed replies immediately when the key changes. Every invalidating
    topic must finish its current version before a new reply ticket can be issued.
    Execution claims are atomic under the short control lock; already claimed
    callbacks may finish and always run outside that lock.
    Accepted means stored, not executed. No data response is produced.
    The service handler runs on the Worker coordinator without the data handler
    semaphore. It must be short and perform no network/DB waits. Control work
    yields and gives data admission a turn after a bounded batch. *)
val send_control : ('request, 'response, 'push) client -> 'request -> control_send_result

(** Requests cooperative cancellation without entering the bounded request
    lane. *)
val cancel
  :  ('request, 'response, 'push) client
  -> request_id:Journal_worker_ids.Worker.request_id
  -> unit

(** Registers a domain-0 event handler. The handler is invoked only by a
    later accepted drain on the application thread. *)
val on_event
  :  ('request, 'response, 'push) client
  -> (('response, 'push) event -> unit)
  -> unit

val runtime_epoch
  :  ('request, 'response, 'push) client
  -> Journal_worker_ids.Runtime.epoch

val worker_generation
  :  ('request, 'response, 'push) client
  -> Journal_worker_ids.Worker.generation

module Private : sig
  type packed_startup
  type packed_client

  type metrics =
    { configured_concurrency_limit : int
    ; queued_requests : int
    ; active_request_fibers : int
    ; waiting_request_fibers : int
    ; active_handlers : int
    ; peak_active_handlers : int
    ; active_background_fibers : int
    ; peak_active_background_fibers : int
    ; request_queue_wait_count : int
    ; max_request_queue_wait_ns : int64
    ; handler_wall_count : int
    ; max_handler_wall_ns : int64
    ; cancellation_unwind_count : int
    ; max_cancellation_unwind_ns : int64
    ; session_cancellation_duration_ns : int64 option
    ; shutdown_duration_ns : int64 option
    }

  type run_result =
    | Session_stopped
    | Session_startup_failed of string
    | Session_callback_failed of string

  val prepare
    :  runtime_epoch:Journal_worker_ids.Runtime.epoch
    -> worker_generation:Journal_worker_ids.Worker.generation
    -> ('config, 'request, 'response, 'push) Service.t
    -> 'config
    -> ('request, 'response, 'push) client * packed_startup

  (** Optional scheduler observation after extracting control work and before
      its execution claim. Runs without the control mutex; production omits it. *)
  val run_session
    :  ?on_control_taken:(unit -> unit)
    -> packed_startup
    -> environment:Journal_worker_eio_backend.environment
    -> session_switch:Eio.Switch.t
    -> on_startup:((unit, string) result -> unit)
    -> on_idle_wait:(unit -> unit)
    -> on_yield:(unit -> unit)
    -> run_result

  val pack_client : ('request, 'response, 'push) client -> packed_client
  val metrics : packed_client -> metrics
  val request_stop : ('request, 'response, 'push) client -> unit
  val request_stop_packed : packed_client -> unit
  val await_stopped : ('request, 'response, 'push) client -> unit
  val await_stopped_packed : packed_client -> unit
  val fail_unrecoverable : packed_client -> string -> unit

  (** Drains pending events and invokes every registered subscriber for each,
      in drain order. Must be called on the application thread (the lui pump
      entry point), never from worker fibers. *)
  val deliver : ('request, 'response, 'push) client -> max_events:int -> unit

  (** Registers the callback invoked on the producing domain whenever new
      output (responses, pushes, terminal events) lands in the client's
      mailboxes. Install a thread-safe thunk that hops to the application
      thread and calls {!deliver}; do not wait on OCaml
      [Mutex]/[Condition] from an application-domain systhread here — a
      waiter that holds a shared mutex while blocked re-acquiring its own
      domain lock deadlocks against producer domains. *)
  val set_output_wakeup : ('request, 'response, 'push) client -> (unit -> unit) -> unit
end

(** {1 Client lifecycle and recovery} *)

module Lifecycle : sig
  type phase = Starting | Ready | Stopping | Stopped | Terminal

  (** [stop_requested] records explicit cancellation even when startup has
      already failed. Startup failure alone can reach [Stopped] without it.
      [startup_pending] records whether the coordinator can still resolve
      startup. *)
  type t = private
    { phase : phase
    ; stop_requested : bool
    ; startup_pending : bool
    }

  (** [Startup_completed] resolves a successful initialization. If a stop
      request won first, reply with an error and keep the initialized service
      on the shutdown path. A duplicate completion has no effect.
      Report [Startup_failed] after notifying the caller of an initialization
      failure. Report [Shutdown_completed] after requests, daemons and service
      cleanup finish.
      Report [Terminal_published] after publishing the terminal output. *)
  type input_event =
    | Startup_completed
    | Startup_failed
    | Stop_requested
    | Shutdown_completed
    | Terminal_published

  (** Execute the instructions in order after installing [next]. Applying a
      phase is distinct from acknowledging it to stop waiters. Repeated stop
      requests still close the mailbox and wake the coordinator. *)
  type output_instruction =
    | Report_startup of (unit, string) result
    | Clear_service_controls
    | Close_request_mailbox
    | Wake_coordinator
    | Acknowledge_stopped
    | Wake_output_waiters

  type init_error = |

  include Stm_spec.S
    with type t := t
     and type input_event := input_event
     and type output_instruction := output_instruction
     and type config = unit
     and type init_error := init_error
end

(** {1 Observation and testing} *)

(** Generates inputs for the current client lifecycle and checks phase, startup
    replies, stop intent and instruction ordering without running the worker. *)
module Test :
  Stm_spec.TEST
    with type t = Lifecycle.t
     and type input_event = Lifecycle.input_event
     and type output_instruction = Lifecycle.output_instruction
     and type config = Lifecycle.config
     and type init_error = Lifecycle.init_error
     and type transition = Lifecycle.transition

module For_testing : sig
  val drain_events
    :  ('request, 'response, 'push) client
    -> max_events:int
    -> ('response, 'push) event list

  val await_output : ('request, 'response, 'push) client -> unit
  val pending_output_count : ('request, 'response, 'push) client -> int
  val is_stopping : ('request, 'response, 'push) client -> bool
  val pending_control_count : ('request, 'response, 'push) client -> int

  val inject_push
    :  ('request, 'response, 'push) client
    -> runtime_epoch:Journal_worker_ids.Runtime.epoch
    -> worker_generation:Journal_worker_ids.Worker.generation
    -> push_sequence:Journal_worker_ids.Worker.push_sequence
    -> topic:Journal_worker_ids.Worker.push_topic
    -> 'push
    -> unit
end
