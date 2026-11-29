(** {1 TLDR}

    Own pure DB Worker lifecycle and request routing, including graph state,
    pending requests, Sync delegation and resource cleanup ledgers. The host owns
    {!state}; {!initial} validates construction, and {!step} returns a {!transition}
    with [next] and ordered [effects]. Install [next] before interpreting effects;
    callbacks queue exact completion events for a later serialized turn. No DB,
    network, clock or callback I/O occurs in this reducer.

    The [Stm_spec.S] contract uses [t], [input_event], [output_instruction] and
    [init_error] as aliases for [state], [event], [instruction] and [create_error].
    {[
      val initial : config -> (t, init_error) result
      val step : t -> input_event -> transition
      val view : state -> view
    ]}
    Cleanup admission is not a physical ACK. Scope/attempt identity must still be
    checked at runtime; process-local tickets do not replace durable intent. *)

(** {1 Minimal usage example}

    The caller supplies validated [config] and the worker runner's [interpret]:
    {[
      match initial config with
      | Error error -> Error error
      | Ok first ->
        let state = ref first in
        let transition = step !state Start in
        state := transition.next;
        List.iter interpret transition.effects;
        Ok state
    ]}
    [interpret] queues real completions, preserving the original effect ticket.
    The host applies later events with the same install-before-interpret order.
    On retirement feed [Shutdown], then continue processing admitted cleanup and
    callback barriers; the view's shutdown flag alone is not a physical join. *)

(** {1 Construction and validation} *)

type config

val config
  :  worker:Logseq_db_worker_contract.Config.t
  -> sync:Logseq_sync_pure_reducer.Core.config
  -> config

(** {1 Capability details} *)

type graph_phase =
  | Graph_closed
  | Graph_opening
  | Graph_open
  | Graph_closing
  | Graph_failed

type graph_state =
  { generation : int
  ; graph_id : Logseq_db_types.Graph_types.Uuid.t option
  ; phase : graph_phase
  ; error : Logseq_db_worker_contract.Error.t option
  }

(** {2 Request and execution identities} *)

type request_id

val request_id_of_int64 : int64 -> request_id
val request_id_to_int64 : request_id -> int64
val equal_request_id : request_id -> request_id -> bool

type database_handle
type database_opened

val database_opened
  :  database_id:string
  -> graph_id:Logseq_db_types.Graph_types.Uuid.t
  -> database_opened

val database_handle_id : database_handle -> string
val opened_database_handle : database_opened -> database_handle
val opened_graph_id : database_opened -> Logseq_db_types.Graph_types.Uuid.t

type effect_id
type ticket

val effect_id_to_string : effect_id -> string

type lifecycle_result =
  | Lifecycle_unchanged
  | Lifecycle_opened of database_opened * int
  | Lifecycle_closed of int
  | Lifecycle_failed of int * Logseq_db_worker_contract.Error.t

type sync_worker_result =
  { event : Logseq_sync_pure_reducer.Core.event option
  ; lifecycle : lifecycle_result
  }

type _ runner_request =
  | Execute_request :
      { database : database_handle
      ; read : Worker_pure_read.packed_query
      }
      -> Worker_pure_read.answer runner_request
  | Close_database : database_handle -> unit runner_request
  | Handle_sync_worker_effect :
      Logseq_sync_pure_reducer.Core.worker_effect
      -> sync_worker_result runner_request

type runner_effect = Request : ticket * 'a runner_request -> runner_effect
type effect_error = Logseq_db_worker_contract.Error.t

type runner_completion =
  | Execute_request_completed of
      ticket * (Worker_pure_read.answer, effect_error) result
  | Close_database_completed of ticket * (unit, effect_error) result
  | Sync_worker_effect_completed of ticket * (sync_worker_result, effect_error) result

type asset_notice =
  | Asset_availability of
      { consumer : string
      ; asset : Logseq_db_types.Graph_types.Uuid.t
      ; descriptor : Logseq_db_types.Asset_descriptor.t
      ; availability : Logseq_sync_pure_reducer.Asset_transfer.availability
      }
  | Asset_demand_accepted of string
  | Asset_backpressure of string
  | Asset_capacity_available
  | Upload_status of
      { operation : Logseq_db_types.Graph_types.Uuid.t
      ; asset : Logseq_db_types.Graph_types.Uuid.t
      ; target : Logseq_db_types.Graph_types.Uuid.t
      ; title : string
      ; status : Asset_upload.status
      }

type output =
  | Asset_notice of Logseq_sync_pure_reducer.Core.graph_scope * asset_notice
  | Reply of request_id * Worker_pure_read.answer
  | Graph_push of Worker_pure_data.changefeed_signal
  | Sync_output of Logseq_sync_pure_reducer.Core.output
  | Graph_state_changed of graph_state
  | Scoped_graph_state_changed of Logseq_sync_pure_reducer.Core.graph_scope * graph_state
  | Scoped_graph_push of Logseq_sync_pure_reducer.Core.graph_scope * Worker_pure_data.changefeed_signal
  | Diagnostic of string

(** {2 Upload recovery and instructions} *)

type upload_recovery_ticket = private
  { scope : Logseq_sync_pure_reducer.Core.graph_scope
  ; after : Logseq_db_types.Graph_types.Uuid.t option
  ; limit : int
  ; serial : int
  }

type instruction =
  | Sync_io_fence_reached of int64 * Logseq_sync_pure_reducer.Core.effect_scope * (unit,string) result
  | Asset_cleanup_barrier_reached of int64
  | Deliver_protected_result of Logseq_sync_pure_reducer.Core.protected_output
  | Deliver_asset_result of Logseq_sync_pure_reducer.Core.asset_output
  | Read_uploads of upload_recovery_ticket
  | Run_upload of Logseq_sync_pure_reducer.Core.asset_context * Asset_upload.instruction
  | Run_asset of
      Logseq_sync_pure_reducer.Core.asset_context
      * Logseq_sync_pure_reducer.Asset_transfer.instruction
  | Close_asset_scope of Logseq_sync_pure_reducer.Core.graph_scope
  | Run_worker of runner_effect
  | Run_sync of Logseq_sync_pure_reducer.Core.runner_effect
  | Publish of output

val instruction_diagnostic : instruction -> string
val equal_instruction : instruction -> instruction -> bool
val equal_instructions : instruction list -> instruction list -> bool

type view =
  { graph : graph_state
  ; sync : Logseq_sync_pure_reducer.Core.state
  ; pending_requests : int
  ; pending_effects : int
  ; shutdown : bool
  }

val equal_view : view -> view -> bool

type state
type create_error = Invalid_create of string

val view : state -> view

type event =
  | Asset_cleanup_barrier of int64
  | Upload_requested of
      { graph_generation : int
      ; operation : Logseq_db_types.Graph_types.Uuid.t
      ; event : Asset_upload.event
      }
  | Uploads_loaded of
      upload_recovery_ticket * (Logseq_db_types.Asset_upload_intent.t list, string) result
  | Upload_completed of Asset_upload.ticket * Asset_upload.completion
  | Asset_requested of
      { graph_generation : int
      ; event : Logseq_sync_pure_reducer.Asset_transfer.event
      }
  | Asset_completed of
      Logseq_sync_pure_reducer.Core.graph_scope
      * Logseq_sync_pure_reducer.Asset_transfer.event
  | Graph_request_for_scope of
      { scope : Logseq_sync_pure_reducer.Core.graph_scope
      ; id : request_id
      ; read : Worker_pure_read.packed_query
      }
  | Projection_push_for_scope of Logseq_sync_pure_reducer.Core.graph_scope * Worker_pure_data.changefeed_signal
  | Asset_requested_for_scope of Logseq_sync_pure_reducer.Core.graph_scope * Logseq_sync_pure_reducer.Asset_transfer.event
  | Upload_requested_for_scope of Logseq_sync_pure_reducer.Core.graph_scope * Logseq_db_types.Graph_types.Uuid.t * Asset_upload.event
  | Start
  | Graph_request of
      { id : request_id
      ; read : Worker_pure_read.packed_query
      }
  | Sync_event of Logseq_sync_pure_reducer.Core.event
  | Projection_push of Worker_pure_data.changefeed_signal
  | Set_foreground of bool
  | Runner_completed of runner_completion
  | Shutdown

include Stm_spec.S
  with type t = state
   and type input_event = event
   and type output_instruction = instruction
   and type config := config
   and type init_error = create_error

val complete_execute
  :  runner_effect
  -> (Worker_pure_read.answer, effect_error) result
  -> event option

val asset_ticket_current : state -> Logseq_sync_pure_reducer.Asset_transfer.ticket -> bool
val asset_scope_current : state -> Logseq_sync_pure_reducer.Core.graph_scope -> bool
val upload_ticket_current : state -> Asset_upload.ticket -> bool
val upload_recovery_current : state -> upload_recovery_ticket -> bool

val import_context
  :  state
  -> graph_generation:int
  -> Logseq_sync_pure_reducer.Core.asset_context option

val graph_scopes : state -> Logseq_sync_pure_reducer.Core.graph_scope list

val graph_state_for_scope : state -> Logseq_sync_pure_reducer.Core.graph_scope -> graph_state option

type coordination_state =
  { sync : Logseq_sync_pure_reducer.Core.coordination_state
  ; residents : (Logseq_sync_pure_reducer.Core.graph_scope * graph_state) list
  }
val coordination_state : state -> coordination_state
val import_context_for_scope : state -> Logseq_sync_pure_reducer.Core.graph_scope -> Logseq_sync_pure_reducer.Core.asset_context option

(** {1 Lifecycle and recovery} *)

(** Pure admission/epoch/tombstone ownership for real query subscriptions.
    Physical listeners and snapshot leases remain with the effect owner. A
    released logical ID cannot allocate later if Cancel overtook registration.
    This registry never infers a physical release ACK. *)
module Observation_registry : sig
  (** {3 TLDR}

      Track query admission, publication epochs and retirement by registration
      and logical ID. The runner owns this process-local state and the physical
      listeners and read leases. Install [step]'s [next] before acting on its
      decision. Only a matching physical completion releases active capacity. *)

  type t
  type key = int64 * Logseq_db_types.Graph_types.Uuid.t

  type decision =
    | Start
    | Existing
    | Retired
    | Full
    | Mismatch
    | Invalid

  type release =
    | Release
    | Already_released
    | Unknown
    | Release_full
    | Wrong_owner

  type input_event =
    | Reserve_requested of
        key * Logseq_sync_pure_reducer.Core.graph_scope * Worker_pure_read.packed_query
    | Release_requested of key * Logseq_sync_pure_reducer.Core.graph_scope
    | Unallocated_release_requested of key * Logseq_sync_pure_reducer.Core.timeline_scope
    | Physical_release_completed of key * Logseq_sync_pure_reducer.Core.graph_scope
    | Advance_requested of key
    | Creator_completed of key
    | Finalize_requested of key * Logseq_sync_pure_reducer.Core.timeline_scope
    | Registration_retired of int64

  (** Synchronous decisions for the requesting caller. Completion and retirement
      events produce no instructions. *)
  type output_instruction =
    | Reserved of decision
    | Release_decided of release
    | Epoch_advanced of int64 option
    | Finalized of (unit, string) result

  include
    Stm_spec.S
    with type t := t
     and type input_event := input_event
     and type output_instruction := output_instruction
     and type config = unit

  (** {3 Minimal usage example}

      The runner supplies [state], the subscription [key] and original [scope].
      It closes the listener and joins outstanding reads in [close_listener]:
      {[
        let decision = step !state (Release_requested (key, scope)) in
        state := decision.next;
        match decision.effects with
        | [ Release_decided (Release | Already_released | Unknown) ] ->
          close_listener key;
          state := (step !state (Physical_release_completed (key, scope))).next;
          Ok ()
        | [ Release_decided (Release_full | Wrong_owner) ] ->
          Error "Observation cleanup was refused"
        | _ -> assert false
      ]}
      Use [Creator_completed] after the accepted creator exits. Once the caller
      consumes the successful release and returns its capability,
      [Finalize_requested] joins the recorded creator and release facts. *)

  (** {3 Construction and validation} *)

  val empty : t

  (** {3 Lifecycle and recovery}

      The operation-specific entry points apply the same transitions as [step].
      Installation and interpretation remain the caller's responsibility. *)

  val reserve
    :  t
    -> registration:int64
    -> id:Logseq_db_types.Graph_types.Uuid.t
    -> scope:Logseq_sync_pure_reducer.Core.graph_scope
    -> read:Worker_pure_read.packed_query
    -> t * decision

  val release
    :  t
    -> registration:int64
    -> id:Logseq_db_types.Graph_types.Uuid.t
    -> scope:Logseq_sync_pure_reducer.Core.graph_scope
    -> t * release

  (** Fence an unallocated logical ID even after its graph owner has disappeared.
      This cannot release a known live/closing resource or grant a graph fence. *)
  val release_unallocated
    :  t
    -> registration:int64
    -> id:Logseq_db_types.Graph_types.Uuid.t
    -> owner:Logseq_sync_pure_reducer.Core.timeline_scope
    -> t * release

  (** External completion after physical listener/read cleanup; only then is
      its active-resource capacity reusable. *)
  val released
    :  t
    -> registration:int64
    -> id:Logseq_db_types.Graph_types.Uuid.t
    -> scope:Logseq_sync_pure_reducer.Core.graph_scope
    -> t

  val advance
    :  t
    -> registration:int64
    -> id:Logseq_db_types.Graph_types.Uuid.t
    -> t * int64 option

  (** Applied only after the unique Accepted creator has exited its actual
      request Switch and discarded-result handling, including no-handler cancel.
      This is not a physical cleanup ACK. *)
  val creator_finished
    :  t
    -> registration:int64
    -> id:Logseq_db_types.Graph_types.Uuid.t
    -> t

  (** Forget only after the caller consumed release success and returned its
      capability. Existing entries require the original owner, creator completion
      and physical settlement. Already absent is a non-allocating no-op; it grants
      no release or host fence. Failures retain the same finalization obligation. *)
  val finalize
    :  t
    -> registration:int64
    -> id:Logseq_db_types.Graph_types.Uuid.t
    -> owner:Logseq_sync_pure_reducer.Core.timeline_scope
    -> t * (unit, string) result

  (** Authoritative monotonic registration retirement, only after its physical
      listeners/read leases settled. Fences this and older creator callbacks;
      resources of another registration retain their own cleanup ledger. *)
  val retire_registration : t -> registration:int64 -> t

  (** {3 Observation and helpers} *)

  val current
    :  t
    -> registration:int64
    -> id:Logseq_db_types.Graph_types.Uuid.t
    -> epoch:int64
    -> bool

  val scope
    :  t
    -> registration:int64
    -> id:Logseq_db_types.Graph_types.Uuid.t
    -> Logseq_sync_pure_reducer.Core.graph_scope option

  val epoch
    :  t
    -> registration:int64
    -> id:Logseq_db_types.Graph_types.Uuid.t
    -> int64 option

  val active : t -> int
  val retained : t -> int

  module Test :
    Stm_spec.TEST
    with type t = t
     and type input_event = input_event
     and type output_instruction = output_instruction
     and type transition = transition
     and type config = config
     and type init_error = init_error
end

(** {2 Changefeed ownership} *)

(** Own the changefeed delivery and retention accounting for one physical DB session. *)
module Changefeed_owner : sig
  (** {1 TLDR}

      The effect runner owns physical history and I/O. This pure reducer admits
      one registration at a time, retains an unapplied batch for exact query
      retries and accepts ACKs backed by that owner's delivery. A [Pull] or
      [Remember] must carry a query budget bound to the event's registration.
      Apply [step] serially and install the next state before interpreting
      instructions. *)

  type t

  type pull =
    | Read
    | Cached of Worker_pure_read.change_batch
    | Refused

  type ack = { registration : int64; generation : string; through : string }

  type input_event =
    | Claim of int64
    | Pull of { registration : int64; read : Worker_pure_read.packed_query }
    | Remember of
        { registration : int64
        ; read : Worker_pure_read.packed_query
        ; batch : Worker_pure_read.change_batch
        }
    | Check_ack of ack
    | Acknowledged of ack
    | Retain_window of int
    | Release_windows of { count : int; encoded_bytes : int }
    | Invalidate
    | Retire of int64

  type output_instruction =
    | Claim_result of bool
    | Pull_result of pull
    | Remember_result of (unit, string) result
    | Ack_allowed of bool
    | Window_retained
    | Discard_history
    | Release_rejected

  type init_error = |

  include Stm_spec.S
    with type t := t
     and type input_event := input_event
     and type output_instruction := output_instruction
     and type config = unit
     and type init_error := init_error

  (** {1 Minimal usage example}

      The runner supplies a session [state] reference, live [registration],
      validated packed [read] and its instruction interpreter [interpret].
      On an admitted claim, first ask whether the query requires a physical read
      or can return a cached batch.
      {[
        let claim = step !state (Claim registration) in
        state := claim.next;
        if claim.effects = [ Claim_result true ] then (
          let pull = step !state (Pull { registration; read }) in
          state := pull.next;
          List.iter interpret pull.effects)
      ]}
      Feed [Remember] with a completed physical read, keeping the original
      packed query and the typed response. Completion callbacks must re-enter
      through the serialized runner. *)

  (** {1 Construction and validation} *)

  val empty : t

  (** {1 Capability details}

      These runner operations apply the same transitions as [step]. *)

  val claim : t -> registration:int64 -> t * bool

  val pull
    :  t
    -> registration:int64
    -> read:Worker_pure_read.packed_query
    -> pull

  val remember
    :  t
    -> registration:int64
    -> read:Worker_pure_read.packed_query
    -> Worker_pure_read.change_batch
    -> (t, string) result

  val may_ack : t -> registration:int64 -> generation:string -> through:string -> bool

  (** Apply after the runner has settled the physical ACK. A pending batch
      is cleared only when both its generation and cursor match the ACK.
      This includes an empty batch that reuses the previous cursor. *)
  val acknowledged
    :  t
    -> registration:int64
    -> generation:string
    -> through:string
    -> t

  (** {1 Lifecycle and recovery}

      A higher registration can replace a retired owner only after actual
      retirement. Retirement clears the former owner's delivery evidence and
      preserves physical retention accounting. Invalidation drops all evidence
      and accounting, marks resync and preserves registration ownership. *)

  (** Physical history has at most 256 windows and one maximum response's
      conservative encoded-byte budget. False requires the I/O owner to discard
      that history and publish resync. *)
  val retain_window : t -> encoded_bytes:int -> t * bool

  (** Remove the acknowledged physical prefix from accounting. The runner
      operation raises [Invalid_argument] when the count or byte total is out of
      range. [step] returns [Release_rejected] and preserves state. *)
  val release_windows : t -> count:int -> encoded_bytes:int -> t

  val invalidate : t -> t
  val retire : t -> registration:int64 -> t

  (** {1 Observation and helpers} *)

  val unclaimed : t -> bool
  val needs_resync : t -> bool

  (** Sample live and stale registrations, original queries, delivered cursors
      and accounting limits from the current state. Refusals are observable
      transitions and can be checked with the same contract. *)
  module Test :
    Stm_spec.TEST
      with type t = t
       and type input_event = input_event
       and type output_instruction = output_instruction
       and type transition = transition
       and type config = config
       and type init_error = init_error
end

(** {2 Orphan resource cleanup} *)

module Orphan_cleanup : sig
  (** {1 TLDR}

      Track retained resources transferred by the Mailbox's discarded success
      callback until their physical release succeeds. Install the state returned
      by [step] before handling a [Release] instruction. The runner owns
      serialization, waiting, diagnostics and release I/O. *)

  type resource = { scope : Logseq_sync_pure_reducer.Core.graph_scope; handle : string }
  type t
  type attempt

  type release = private
    { resource : resource
    ; attempt : attempt
    ; report_failure : bool
    ; retry_delay : float
    }

  type input_event =
    | Track of resource
    | Request_release
    | Release_completed of resource * attempt * (unit, string) result

  type output_instruction = Release of release
  type config = unit
  type init_error = |

  include Stm_spec.S
    with type t := t
     and type input_event := input_event
     and type output_instruction := output_instruction
     and type config := config
     and type init_error := init_error

  val acquisition_open : t -> bool
  (** Acquisition is open when every retained resource has been released. *)

  (** {1 Minimal usage example}

      The runner supplies [resource] and [schedule_release]. The callback
      passed to [schedule_release] posts the physical result on a later
      serialized turn. This runner calls [dispatch Request_release] when ready
      for further work.

      {[
        let state = ref (Result.get_ok (initial ())) in
        let rec dispatch event =
          let transition = step !state event in
          state := transition.next;
          List.iter
            (fun (Release work) ->
              schedule_release work (fun result ->
                dispatch (Release_completed (work.resource, work.attempt, result))))
            transition.effects
        in
        dispatch (Track resource);
        dispatch Request_release
      ]}

      {1 Lifecycle and recovery}

      [Track] adds one live obligation per scope and handle. [Request_release]
      is the only event that emits an instruction and starts the oldest queued
      obligation, if any. A completion matches both
      the resource and its current in-flight attempt. Other completions leave
      the state unchanged. A failed attempt goes to the end of the queue with
      a new token, available for the next request. [retry_delay] is in seconds
      and capped at one second. [report_failure] is set only on the first
      attempt. Tokens and state are process-local.

      {1 Observation and helpers} *)

  val count : t -> int

  module Test : Stm_spec.TEST
    with type t = t
     and type input_event = input_event
     and type output_instruction = output_instruction
     and type transition = transition
     and type config = config
     and type init_error = init_error
end

(** {2 TLDR}

    Track process-local reservation, retirement, and finalization for typed
    asset demand rounds. Install [next] before interpreting the returned
    instructions. The Worker owns physical asset operations and sends
    [Physical_settled] only after the requested cleanup completes. *)
module Demand_registry : sig
  type t

  type owner =
    { registration : int64
    ; scope : Logseq_sync_pure_reducer.Core.graph_scope
    ; consumer : string
    }

  type payload = Logseq_sync_pure_reducer.Asset_transfer.priority * Logseq_db_types.Asset_descriptor.t list
  type input_event =
    | Reserve of owner * payload
    | Retire of owner
    | Physical_settled of owner
    | Creator_finished of { registration : int64; consumer : string }
    | Finalize of owner
    | Forget_settled of int64

  type reservation = Start | Existing | Retired | Mismatch | Full | Invalid
  type retirement = Release of owner | Already_settled | Unknown | Mismatch | Full

  type output_instruction =
    | Reservation of reservation
    | Retirement of retirement
    | Finalized of (unit, string) result

  type config = unit
  type init_error = |

  include Stm_spec.S
    with type t := t
     and type input_event := input_event
     and type output_instruction := output_instruction
     and type config := config
     and type init_error := init_error

  (** {2 Minimal usage example}

      The caller supplies [owner], [priority], [assets], and [interpret].
      The interpreter starts the asset command on [Reservation Start] and
      handles the other decisions as replies. It feeds later creator and
      physical completion events through [apply], in their actual arrival order.
      {[
        let state = ref (Result.get_ok (initial ())) in
        let apply event =
          let { next; effects } = step !state event in
          state := next;
          List.iter interpret effects
        in
        apply (Reserve (owner, (priority, assets)));
        (* In a later turn when the caller releases the demand. *)
        apply (Retire owner)
      ]}
      [Retirement (Release original)] asks the runner to settle the
      original owner's resources. After creator completion and settlement,
      [Finalize owner] can prune the tombstone. *)

  (** {2 Lifecycle and recovery}

      [Reserve] returns one [Reservation]. The pair of registration and
      consumer identifies a round. The original graph incarnation, priority,
      and descriptors must match for an existing reservation. Reservations
      validate the owner and the bounded asset batch before allocating.

      [Retire] returns one [Retirement]. It fences a queued reservation
      before physical cleanup starts. [Unknown] proves there was no allocation
      for the round. [Release original] carries the saved owner, which the
      caller uses for cleanup and for the later [Physical_settled] event.
      Retrying before settlement can return the same cleanup instruction.

      [Finalize] returns one [Finalized]. Existing rounds require matching
      ownership, retirement, physical settlement, and creator completion.
      Finalizing an absent round succeeds without creating an entry.

      The other inputs return no instructions. [Forget_settled] fences this
      and older registrations before pruning settled rounds and their creator
      markers. It retains unsettled owners for subsequent cleanup. *)

  (** {2 Observation and helpers} *)

  val admitted : t -> owner -> bool
  val pending : t -> registration:int64 -> owner Rrbvec.t

  module Test : Stm_spec.TEST
    with type t = t
     and type input_event = input_event
     and type output_instruction = output_instruction
     and type transition = transition
     and type config = config
     and type init_error = init_error
end

module Writer_fence : sig
  (** {3 TLDR}

      Track process-local admission, fences and physical writer completion
      without performing I/O. The runner installs [next] before acting on
      [effects]. Freezing an incarnation blocks data admission across focus and
      foreground changes while still allowing cleanup. *)

  type t
  type operation
  type fence
  type admission = Data | Cleanup
  type error = Fenced | Full
  type config = unit
  type init_error = |

  type input_event =
    | Admit of admission * Logseq_sync_pure_reducer.Core.graph_scope
    | Finish of operation
    | Freeze of Logseq_sync_pure_reducer.Core.graph_scope

  type output_instruction =
    | Admission_result of (operation, error) result
    | Freeze_result of (fence, error) result

  include Stm_spec.S
    with type t := t
     and type input_event := input_event
     and type output_instruction := output_instruction
     and type config := config
     and type init_error := init_error

  (** {3 Minimal usage example}

      Given the runner's [state] reference, requested [event] and [interpret]
      function:
      {[
        let transition = step !state event in
        state := transition.next;
        List.iter interpret transition.effects
      ]}
      For [Admit], the runner starts work only after receiving
      [Admission_result (Ok operation)]. It sends [Finish operation] after the
      actual I/O and callback posting. For [Freeze], the runner uses the
      returned fence to check {!drained} after joining physical work. *)

  (** {3 Lifecycle and recovery}

      Each [Admit] or [Freeze] returns exactly one corresponding result.
      [Finish] has no effects. Duplicate and unrelated completions are inert.
      A repeated freeze of the same incarnation returns its original fence.
      Use operation and fence tokens with their issuing ledger. Tokens are
      process-local and cannot be restored across restarts.

      Data admission requires fewer than 256 live operations and cleanup
      admission requires fewer than 512 live operations, across all scopes.
      At most 8192 incarnations can be frozen per ledger. New tokens share
      a monotonic serial and return [Full] if that serial is exhausted. *)

  (** {3 Observation and helpers} *)

  (** True only for the exact fence when every operation in its incarnation has
      physically finished. This fact carries no resource, deletion or host permit. *)
  val drained : t -> fence -> bool
  val fenced : t -> Logseq_sync_pure_reducer.Core.graph_scope -> bool
  val pending : t -> Logseq_sync_pure_reducer.Core.graph_scope -> int
  val operation_id : operation -> int64

  (** An incarnation is identified by managed origin, user, account generation,
      graph identity and graph generation. Presentation and lifecycle
      generations do not affect this comparison. *)
  val same_incarnation : Logseq_sync_pure_reducer.Core.graph_scope -> Logseq_sync_pure_reducer.Core.graph_scope -> bool

  (** Generate and check pure traces using the same events, tokens and transition
      as the runner. Denied admissions and stale completions are valid inputs. *)
  module Test :
    Stm_spec.TEST
      with type t = t
       and type input_event = input_event
       and type output_instruction = output_instruction
       and type config = config
       and type init_error = init_error
       and type transition = transition
end

module Registration_retirement : sig
  (** {1 TLDR}

      Track the process-local account authority for each coordination
      registration. The worker owns the state and executes cleanup. The reducer
      retains the first authoritative account across revocation and retries. *)

  type t
  type config = unit
  type init_error = |
  type bind_error = Invalid_registration | Already_released | Full

  type release_request =
    { registration : int64
    ; active_account : Logseq_sync_pure_reducer.Core.account_scope option
    ; active_scopes : Logseq_sync_pure_reducer.Core.graph_scope Rrbvec.t
    ; physical_scopes : Logseq_sync_pure_reducer.Core.graph_scope Rrbvec.t
    }

  type input_event =
    | Bind of int64 * Logseq_sync_pure_reducer.Core.account_scope option
    | Observe of int64 option * Logseq_sync_pure_reducer.Core.account_scope option
    | Begin_release of release_request
    | Release_acknowledged of int64

  type plan =
    { owner : Logseq_sync_pure_reducer.Core.account_scope option
    ; scopes : Logseq_sync_pure_reducer.Core.graph_scope Rrbvec.t
    ; join_account : bool
    ; blocked : bool
    }

  type output_instruction =
    | Binding_result of (unit, bind_error) result
    | Retirement_planned of plan

  include Stm_spec.S
    with type t := t
     and type config := config
     and type init_error := init_error
     and type input_event := input_event
     and type output_instruction := output_instruction

  (** {1 Minimal usage example}

      The worker supplies [state], a [request] with current runner facts, and
      [interpret] to handle the plan and queue completion after successful
      settlement:
      {[
        let transition = step !state (Begin_release request) in
        state := transition.next;
        List.iter interpret transition.effects
      ]} *)

  (** {1 Lifecycle and recovery}

      [Bind] returns one [Binding_result]. An existing registration keeps its
      owner even if a later registration has advanced the released watermark.
      [Observe] claims only an unowned registration that has not begun release.
      [Begin_release] returns one [Retirement_planned] and freezes any existing
      registration's owner. The plan excludes active graph incarnations and
      scopes outside the original account generation. A different account or
      lifecycle generation in the same logical namespace blocks physical close.
      If joining account I/O yields, obtain a fresh plan before retiring the
      namespace.

      [Release_acknowledged] removes the registration and advances the released
      watermark. Send it only after successful cleanup and the host ACK.
      [Observe] and [Release_acknowledged] request no instructions. *)

  val bind_error_message : bind_error -> string

  (** {1 Observation and helpers} *)

  module Test : Stm_spec.TEST
    with type t = t
     and type config = config
     and type init_error = init_error
     and type input_event = input_event
     and type output_instruction = output_instruction
     and type transition = transition
end

(** {2 Host handoff} *)

(** Coordinate one-use permissions for graph and account host changes. *)
module Host_handoff : sig
  (** {1 TLDR}

      [step] tracks preparation, physical settlement, and single-use
      consumption in memory. The worker captures facts, applies instructions
      in order, and reports physical acknowledgements on serialized turns. *)

  type t
  type attempt
  (** Issued when preparation starts. A physical result must carry the
      original attempt in the same worker lifetime. *)

  type receipt
  (** Issued after matching physical settlement. It grants one consumption
      for the bound request, owner, registration, and worker lifetime. *)

  type mode = Normal | Force
  type change =
    | Close_graph of Logseq_db_types.Graph_types.Uuid.t
    | Remove_graph of Logseq_db_types.Graph_types.Uuid.t * mode
    | Replace_account
    | Stop_connection

  type facts =
    { authenticated : bool
    ; version : int64
    ; registration : int64 option
    ; account : Logseq_sync_pure_reducer.Core.account_scope option
    ; scopes : Logseq_sync_pure_reducer.Core.graph_scope Rrbvec.t
    ; catalog : Logseq_db_types.Graph_types.Uuid.t Rrbvec.t
    }

  type request =
    { version : int64
    ; id : Logseq_db_types.Graph_types.Uuid.t
    ; registration : int64
    ; owner : Logseq_sync_pure_reducer.Core.account_scope
    ; change : change
    ; expected : Logseq_sync_pure_reducer.Core.graph_scope Rrbvec.t
    ; captured : Logseq_sync_pure_reducer.Core.graph_scope Rrbvec.t
    }

  type error =
    | Busy | Retired | Mismatch | Owner_changed | Scopes_changed
    | Baseline_changed | Full | Missing_copy_witness | Not_settled

  type phase = Preparing | Safe of receipt | Consumed of receipt | Failed of error
  type admission = Start of attempt | Existing of phase | Refused of error

  type input_event =
    | Facts_observed of facts
    | Prepare_requested of facts * request
    | Preparation_finished of facts * attempt * Logseq_overlay_db.Types.mirror_generation option
    | Preparation_failed of facts * attempt
    | Consume_requested of facts * receipt
    | Action_completed of receipt
    | Registration_released of int64

  type output_instruction = private
    | Admission of admission
    | Settlement of (receipt, error) result
    | Consumption of (change, error) result
    | Complete_account_handoff of receipt
    | Release_fence of Logseq_db_types.Graph_types.Uuid.t

  type config = Logseq_db_types.Graph_types.Uuid.t
  (** Fresh worker lifetime supplied by the caller. *)

  type init_error = |

  include Stm_spec.S with type t := t
    and type input_event := input_event
    and type output_instruction := output_instruction
    and type config := config
    and type init_error := init_error

  (** {1 Minimal usage example}

      The caller supplies a fresh [lifetime], captured [facts], the [request],
      and [admit], which handles the admission and queues a later settlement
      turn after any physical preparation.

      {[
        let state = ref (Result.get_ok (initial lifetime)) in
        let transition = step !state (Prepare_requested (facts, request)) in
        state := transition.next;
        List.iter (function Admission decision -> admit decision | _ -> ()) transition.effects
      ]} *)

  (** {1 Construction and validation} *)

  val capture :
    owner:Logseq_sync_pure_reducer.Core.account_scope -> change:change
    -> Logseq_sync_pure_reducer.Core.graph_scope Rrbvec.t
    -> Logseq_sync_pure_reducer.Core.graph_scope Rrbvec.t
  (** Select the physical scopes the requested operation can affect. *)

  (** {1 Lifecycle and recovery}

      A changed owner or a reopened scope invalidates a pending or safe
      attempt. Invalidating pending preparation retains exclusivity until its
      physical result is reported. [Preparation_finished] acknowledges only
      its matching attempt. Removal requires an exclusive copy witness.

      Successful consumption spends the receipt and holds the gate until
      physical action completion or eligible registration cleanup. A matching
      cleanup releases its fence by ID. Account replacement can request a
      queued completion after the original account ceases to be current. *)

  (** {1 Observation and helpers} *)

  val phase : t -> Logseq_db_types.Graph_types.Uuid.t -> phase option
  val current : t -> (request * phase) option
  val receipt_request : receipt -> request
  val receipt_copy_generation : receipt -> Logseq_overlay_db.Types.mirror_generation option

  (** Read-only exact original capability check. Only account replacement and
      connection stop have no post-consumption physical action. Unavailable or
      foreign rounds are errors, never evidence of absence. *)
  val consumed : t -> receipt -> (bool, error) result

  module Test : Stm_spec.TEST with type t = t
    and type input_event = input_event
    and type output_instruction = output_instruction
    and type transition = transition
    and type config = config
    and type init_error = init_error
end

(** {1 Observation and helpers} *)

val host_fence_blocks : state -> Logseq_db_types.Graph_types.Uuid.t -> bool
val host_fence_active : state -> Logseq_sync_pure_reducer.Core.host_fence option

(** Check the Worker-owned read-completion, cleanup barrier and shutdown
    contracts. Pending read completions are generated from current Worker tickets,
    including hidden resident graphs. Late or duplicate read completions remain
    admissible observations and must not publish a second reply. *)
module Test :
  Stm_spec.TEST
    with type t = state
     and type input_event = event
     and type output_instruction = instruction
     and type config = config
     and type init_error = create_error
     and type transition = transition
