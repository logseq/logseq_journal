(** {1 TLDR}

    Derive the Journal startup phase from the manager and worker snapshots.
    {!Presentation} owns process-local root-screen and loading-grace state.
    The module also encodes and decodes the worker startup configuration. *)

type startup_phase =
  | Signed_out
  | Loading_catalog
  | Awaiting_selection
  | Restoring_local
  | Bootstrapping
  | Deleting_local
  | Awaiting_e2ee_password
  | Ready
  | Failed

type startup_error_owner =
  | Authentication
  | Catalog
  | Local_restore
  | Bootstrap
  | E2ee
  | Graph
  | Local_deletion

type startup_recovery =
  | Sign_in
  | Refresh_catalog
  | Begin_online_recovery
  | Submit_e2ee_password
  | Retry_graph_open

type startup_error =
  { owner : startup_error_owner
  ; message : string
  ; recovery : startup_recovery option
  }

type startup_state =
  { phase : startup_phase
  ; error : startup_error option
  }

val derive
  :  snapshot:Logseq_db_worker_lui.Logseq_db_worker_lui_service.snapshot
  -> graph:Logseq_db_worker.graph_state
  -> startup_state

(** {1 Minimal usage example}

    Given the latest manager [snapshot] and worker [graph], inspect the phase:
    {[
      let startup = derive ~snapshot ~graph in
      startup.phase
    ]}
    Use {!Presentation} to incorporate account results, feed readiness, and
    foreground changes across successive observations. *)

(** {1 Capability details} *)

module Error : sig
  type t

  val to_string : t -> string
end

type t = Logseq_db_worker.Config.t

(** Encode and decode the byte-exact LDB1 configuration envelope nested
    inside the framework-owned BFR1 runtime envelope. Decoding is bounded and
    performs no filesystem or database work. *)
val encode : t -> (bytes, Error.t) result

val decode : bytes -> (t, Error.t) result

module Presentation : sig
  (** {1 TLDR}

      Reduce observations and asynchronous completions to a root screen and
      its loading grace. [initial] starts a cold attempt. [step] is pure and
      returns an empty [effects] list. The caller owns account lookup and timer
      scheduling and reads the current requests from the installed state. *)

  type ticket = private int64
  (** Process-local generation issued by [account_ticket] for account lookup
      or by [loading_request] for a timer. Retain it with the corresponding
      operation until that operation responds. *)

  type observation =
    { manager : Logseq_db_worker_lui.Logseq_db_worker_lui_service.snapshot option
    ; graph : Logseq_db_worker.graph_state
    ; graph_ready : bool
    ; feed_loaded : bool
    ; password_pending : bool
    ; graph_error : bool
    }
  type account_result = Local | No_local | User | No_user
  type screen = Waiting | Timeline | Interaction of startup_state | Account_failure
  type t
  type input_event =
    | Observe of observation
    | Account of ticket * account_result
    | Account_error of ticket
    | Begin_operation
    | Retry
    | Signed_out
    | Foreground of bool
    | Elapsed of ticket * float
  type output_instruction = |
  type config = unit
  type init_error = |

  include Stm_spec.S
    with type t := t
     and type input_event := input_event
     and type output_instruction := output_instruction
     and type config := config
     and type init_error := init_error

  (** {1 Minimal usage example}

      The caller supplies [observation] and keeps the resulting state before
      reading its screen or reconciling its timer:
      {[
        let state = ref (Result.get_ok (initial ())) in
        let transition = step !state (Observe observation) in
        state := transition.next;
        screen !state, loading_request !state
      ]}
      Queue asynchronous completions as input events on a later serialized turn. *)

  (** {1 Lifecycle and recovery}

      Retry invalidates both ticket generations. Sign-out and an observed
      account generation change invalidate outstanding account replies.
      Leaving foreground suppresses loading. Returning to a waiting screen
      in the foreground starts a fresh grace. Callbacks with superseded
      tickets leave the state unchanged. *)

  (** {1 Observation and helpers} *)

  val foreground : t -> bool
  val screen : t -> screen
  val loading_indicator : t -> bool
  val loading_delay : t -> float
  val loading_request : t -> ticket option
  val account_ticket : t -> ticket
  val initial_attempt : t -> bool
  val equal_presentation : t -> t -> bool

  (** Generate observations and current or superseded callbacks for the
      supplied state. Check presentation and ticket invariants on the
      resulting transition. *)
  module Test : Stm_spec.TEST
    with type t = t
     and type input_event = input_event
     and type output_instruction = output_instruction
     and type transition = transition
     and type config = config
     and type init_error = init_error
end
