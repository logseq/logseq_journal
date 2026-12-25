(** Explicit durable import runs independently of download demand. The
    interpreter owns persistence, upload and staging release. Use {!checkpoint}
    for durable recovery. Cancellation requests cleanup and does not prove
    rollback. *)

module Intent = Logseq_db_types.Asset_upload_intent

module Scope = Logseq_sync_pure_reducer.Core

type t

type config =
  { scope : Scope.graph_scope
  ; available : bool
  }

type init_error = |

(** Install [next] before interpreting effects in order. Queue completions with
    their exact ticket. Restore the stored intent to retain its operation ID. *)

(**
    Set [available] only when foreground networking
    and the graph key are available. Local durability and cancellation remain
    active while paused. [Start] and [Restore] admit only a matching graph,
    account and sync origin. *)

type failure =
  | Network
  | Authentication
  | Missing_source
  | Size_rejected
  | Revoked_access
  | Invalid_content
  | Persistence_failed of string

type status =
  | Preparing
  | Waiting
  | Sending
  | Publishing
  | Cancelling
  | Uploaded
  | Cancelled
  | Failed_upload of failure

(**
    The reducer issues each ticket for an exact graph scope and import operation.
    The runner holds it until completion; {!ticket_current} rejects retired or
    superseded work. Tickets are process-local. [Retry] resumes retained work,
    and [Shutdown] cancels pending work
    and stops the reducer without certifying physical cleanup or deleting intent.
    A retired ticket or a completion of the wrong kind cannot advance a live
    upload. Cancellation during a write waits for its completion before issuing
    a replacement write. *)

type ticket = private
  { id : int
  ; scope : Scope.graph_scope
  ; operation : Logseq_db_types.Graph_types.Uuid.t
  }

type observation =
  | Absent
  | Local_present
  | Metadata_present
  | Publication_acknowledged
  | Entity_cancelled

type completion =
  | Persisted
  | Inspected of observation
  | Local_applied
  | Put_succeeded
  | Metadata_applied
  | Publication_acked
  | Failed of failure

type instruction =
  | Persist of ticket * Intent.t * int option
  | Inspect of ticket * Intent.t
  | Apply_local of ticket * Intent.t
  | Put of ticket * Intent.t
  | Apply_metadata of ticket * Intent.t
  | Await_publication of ticket * Intent.t
  | Release_staging of Intent.t
  | Cancel_operation of ticket

type event =
  | Start of Intent.t
  | Restore of Intent.t
  | Completed of ticket * completion
  | Cancel
  | Retry
  | Availability_changed of bool
  | Shutdown

(** Diagnostics describe the
    protocol stage and omit account, asset and failure payloads. *)
include Stm_spec.S
  with type t := t
   and type input_event = event
   and type output_instruction = instruction
   and type config := config
   and type init_error := init_error

val checkpoint : t -> Intent.t option
val failure : t -> failure option
val ticket_current : t -> ticket -> bool
val status : t -> status option

(** Whether accepted progress reached local commit, including after a
    checkpoint failure or cancellation. *)
val local_committed : t -> bool

(** Whether Retry has retained failed work to resume; offline work still obeys
    availability. *)
val retry_pending : t -> bool

(** The contract generates lifecycle inputs, compatible completion events and
    retired-ticket replays. It checks durable checkpoints and effect authority
    against the observed transition. *)
module Test :
  Stm_spec.TEST
    with type t = t
     and type input_event = event
     and type output_instruction = instruction
     and type transition = transition
     and type config = config
     and type init_error = init_error
