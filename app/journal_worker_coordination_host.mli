module Worker = Journal_worker_coordination.Worker_api
module Core = Journal_worker_coordination.Worker_pure_coordinator
module Runner = Journal_worker_coordination.Worker_effect_runner

(** Presentation text plus the complete typed diagnostic for error ledgers.
    Database causes and context are retained without reconstructing them. *)
val error_message : Worker.error -> string
val diagnostic_error : Worker.error -> Logseq_db_worker.Error.t
val admission_error : Worker.admission_error -> Worker.error
val admission_diagnostic : Worker.admission_error -> Logseq_db_worker.Error.t
val interruption_error : Worker.interruption -> Worker.error
val interruption_diagnostic : Worker.interruption -> Logseq_db_worker.Error.t
val reply_error : 'a Worker.reply -> Worker.error option
val reply_error_message : fallback:string -> 'a Worker.reply -> string

module Pure_source_recovery : sig
  (** {1 TLDR}

      Select source-evidence reads for pending asset imports and settle their
      completions against the current Worker coordinator state. The caller owns
      the returned process-local state and executes the ordered instructions.
      The reducer performs no I/O. *)

  type t
  type attempt_id

  type read = private
    { session : Worker.session
    ; intent : Worker.asset_import_intent
    ; attempt : int
    ; id : attempt_id
    }

  type input_event =
    | Reconcile of { coordinator : Core.t; pending : Worker.asset_import_intent Rrbvec.t }
    | Read_completed of { coordinator : Core.t; read : read; error : Worker.error option }

  type output_instruction = private
    | Request_read of read
    | Report_failure of Worker.session * Worker.error

  type config =
    { coordinator : Core.t
    ; sample_inputs : (Core.t * Worker.asset_import_intent Rrbvec.t) list
    }

  type init_error = |

  include Stm_spec.S
    with type t := t
     and type input_event := input_event
     and type output_instruction := output_instruction
     and type config := config
     and type init_error := init_error

  (** {1 Minimal usage example}

      The caller supplies [pending], [coordinator], and [interpret].
      {[
        let state = ref (Result.get_ok (initial { coordinator; sample_inputs = [] })) in
        let dispatch event =
          let transition = step !state event in
          state := transition.next;
          List.iter interpret transition.effects
        in
        dispatch (Reconcile { coordinator; pending })
      ]}
      For an asynchronous read, retain the issued [read] and dispatch
      [Read_completed] on a later serialized turn with the latest coordinator
      snapshot. A synchronous admission error may settle on the current turn. *)

  (** {1 Construction and validation}

      [initial] starts with no reads. The initial coordinator and optional
      [sample_inputs] supply snapshots and pending imports for {!Test}'s input
      generator. Each production event supplies its own coordinator snapshot. *)

  (** {1 Lifecycle and recovery}

      Reconciliation keeps only pending imports that can be restored for an open,
      currently authorized session. Reads are ordered by session and encoded
      intent. A candidate already reading or finished issues no duplicate read.

      Each issued read has a distinct identity within the state lineage. After
      pruning, a reintroduced candidate starts at attempt zero with a new
      identity. Completions for pruned, superseded, or settled reads are ignored.
      The first service failure may retry once while its session is current.
      Success, scope errors, and completions for revoked sessions settle without
      reporting a failure. Other final failures report once while current. *)

  (** {1 Observation and helpers} *)

  module Test : Stm_spec.TEST
    with type t = t
     and type input_event = input_event
     and type output_instruction = output_instruction
     and type config = config
     and type init_error = init_error
     and type transition = transition
end

type t

val create
  :  client:Runner.client
  -> client_id:Worker.Uuid.t
  -> managed_origin:string
  -> user_id:string
  -> enqueue:((unit -> unit) -> unit)
  -> changed:(Core.view -> unit)
  -> (t, Worker.error) result

val view : t -> Core.view

val request
  :  t
  -> Worker.session
  -> 'a Worker.request
  -> ('a Core.ticket, Worker.error) result

val reconcile_mutation
  : t -> presentation:Worker.presentation -> Worker.durable_intent
  -> (Core.mutation_reconciliation, Worker.error) result

val settle_applied_mutation
  : t -> presentation:Worker.presentation -> applied_presentation:Worker.presentation -> Worker.durable_intent
  -> (Core.mutation_settlement, Worker.error) result

val begin_change_application
  :  t
  -> Worker.change_batch
  -> root:Worker.Uuid.t
  -> (Core.change_application, Worker.error) result

val post : t -> Core.event -> unit

val plan_query
  :  t
  -> owner:Logseq_db_worker_lui.Logseq_db_worker_lui_service.timeline_scope
  -> maximum_items:int
  -> maximum_bytes:int
  -> 'a Worker.query
  -> ('a Core.ticket, Worker.error) result

(** Retain the same pure ticket on pre-admission Full and retry only after real
    capacity. Session replacement still revokes its original send authority. *)
val plan_query_when_available
  :  t
  -> owner:Logseq_db_worker_lui.Logseq_db_worker_lui_service.timeline_scope
  -> maximum_items:int
  -> maximum_bytes:int
  -> 'a Worker.query
  -> ('a Core.ticket, Worker.error) result

(** A host-owned callback outlet only. The coordinator owns admission, cancellation
    and terminal consumption; completed tickets are forgotten on a later queued
    turn before the business callback is delivered. *)
val watch : t -> 'a Core.ticket -> f:('a Worker.reply -> unit) -> unit

(** Capture pure query provenance before the scheduled Forget, then deliver it on
    the same later business callback turn. No session is inferred from the latest
    projection; non-query or unsent tickets carry None. *)
val watch_read
  :  t
  -> 'a Core.ticket
  -> f:((Worker.session * Worker.read_budget) option -> 'a Worker.reply -> unit)
  -> unit

val validate_session
  :  ?owner:Logseq_db_worker_lui.Logseq_db_worker_lui_service.timeline_scope
  -> t
  -> Worker.session
  -> (unit, Worker.error) result

val on_event
  :  t
  -> (Logseq_db_worker_lui.Logseq_db_worker_lui_service.response, Logseq_db_worker_lui.Logseq_db_worker_lui_service.push) Logseq_db_worker_lui.Journal_worker.event
  -> Runner.delivery

val shutdown : t -> Runner.shutdown_state

(** Queued business outlets only. Exact plan/admission/cleanup/one-use decisions
    remain in Core; the host supplies real legacy retirement facts through post. *)
val prepare_host_change : ?legacy_pending:bool -> t -> Worker.host_change -> (Worker.handoff_id,Worker.error)result
val authorize_host_change : t -> Worker.handoff_receipt -> (unit,Worker.error)result
val watch_handoff : t -> Worker.handoff_id -> f:(Worker.handoff_state -> unit) -> unit

val host_change_blocks : t -> owner:Logseq_db_worker_lui.Logseq_db_worker_lui_service.timeline_scope -> bool

(** Read only the original source evidence of actually pending imports; no replay or review ACK. *)
val recover_import_sources : t -> Worker.asset_import_intent Rrbvec.t
  -> failed:(Worker.session -> Worker.error -> unit) -> unit
