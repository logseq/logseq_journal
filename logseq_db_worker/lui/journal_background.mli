(** Headless application controller. All operations except [wakeup] run on
    the same serialized host thread as foreground application calls. *)
module Service = Logseq_db_worker_lui_service

type reason =
  | Completed
  | Foreground_active
  | Authentication_required
  | Unlock_required
  | Storage_unavailable
  | Local_restore_failed
  | Ineligible
  | System_expired
  | Deadline_elapsed
  | Revoked
  | Busy
  | Worker_unavailable

type next_wake = No_wake | After_seconds of int
type outcome = { task_id : int64; reason : reason; success : bool; next_wake : next_wake }
type t

(** [monotonic_now] defaults to the process monotonic clock. A supplied clock
    returns seconds and may be sampled from the deadline thread. *)
val start
  :  ?monotonic_now:(unit -> float)
  -> ?unread:(Service.asset_scope -> (Service.request * (Service.graph_id Rrbvec.t -> unit)) option)
  -> service:
       ( Logseq_db_worker.Config.t
       , Journal_worker_session.Service.request
       , Journal_worker_session.Service.response
       , Journal_worker_session.Service.push ) Journal_worker.Service.t
  -> config:Logseq_db_worker.Config.t
  -> cognito:Journal_cognito_session.t
  -> load_binding:(unit -> ((string * string) option, Journal_cognito_session.error) result)
  -> wakeup:(unit -> unit)
  -> unit
  -> (t, string) result

val session : t -> Journal_worker_session.t

(** The most recent target stays available for the native terminal log after
    outcome consumption. Only its matching delivery can read it. *)
val target_graph : t -> task_id:int64 -> Service.graph_id option

(** Bounded, sanitized context for the matching worker-unavailable outcome.
    Like the target, it remains available after the native callback consumes it. *)
type worker_failure = private string
val worker_failure : t -> task_id:int64 -> worker_failure option

type stage =
  | Checking_account
  | Restoring_graph
  | Reconciling_account
  | Syncing of Service.sync_phase option
  | Updating_unread

(** Last observed stage and milliseconds left until Journal's soft deadline
    for this live delivery. Reads the current snapshot without pumping. *)
val active_progress : t -> task_id:int64 -> (stage * int) option

(** Initial foreground-exit demand, based on the latest observed worker
    snapshot and live client phase. This reads memory without pumping the
    controller, verifying credentials, or producing a task outcome. *)
val recommended_next_wake : t -> next_wake

(** IDs are positive and strictly increasing per controller. A duplicate or
    stale delivery returns false and never produces another outcome. The
    controller derives the soft deadline from the clock and its run budget.
    The caller schedules a pump on every wakeup, including while UI is absent. *)
val deliver : t -> task_id:int64 -> bool

(** Interrupts the live delivery with this ID and returns the same wake decision
    as its queued outcome. If the delivery has already finished but its outcome
    is still queued, returns that outcome's wake decision without consuming it.
    [None] means the ID has neither a live delivery nor a queued outcome. *)
val expire : t -> task_id:int64 -> next_wake option

val pump : t -> unit
val take_outcome : t -> outcome option
val stop : t -> unit
