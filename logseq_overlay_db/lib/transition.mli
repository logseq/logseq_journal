(** {1 TLDR}

    Govern one outbox request from preparation through durable completion.
    The database serializes events, captures evidence and executes instructions
    under its lock. Each successful preparation carries its reducer state into
    a later commit call. *)

(** {1 Minimal usage example}

    The caller supplies [config], [request], the database status and an
    [interpret] callback. The callback captures evidence or performs the
    requested work and feeds its result back through [dispatch].
    {[
      let state = ref (Result.get_ok (Machine.initial config)) in
      let rec dispatch event =
        let { Machine.next; effects } = Machine.step !state event in
        state := next;
        List.iter (interpret dispatch) effects
      in
      dispatch (Begin { request; database_closed; token_matches });
      (* On the later commit call for a successful preparation. *)
      dispatch (Commit_requested { owner_matches; database_closed })
    ]}
    The runner installs each next state before interpreting its instructions. *)

(** {1 Construction and validation} *)

module Graph = Logseq_db_types.Graph_types

type member =
  { id : Graph.Uuid.t
  ; sequence : int
  ; transport : Types.transport_state
  ; operation : Types.outliner_operation
  ; plaintext_bytes : int
  ; has_protected_wire : bool
  ; baseline : Types.server_cursor option
  ; ordinal : int option
  ; count : int option
  ; observed_origin : Types.server_cursor option
  ; requires : Graph.Uuid.t list
  ; introduces : Graph.Uuid.t list
  }

type terminal =
  | Terminal_stale of
      { through : Types.server_cursor
      ; executed_through : Types.server_cursor option
      }
  | Terminal_accepted of Types.acceptance_barrier
  | Terminal_proven_unexecuted

type target =
  | Submission of member list
  | Existing_batch of
      { id : Types.submission_batch_id
      ; members : member list
      ; terminal : (terminal option, string) result
      }

(** [Submission] captures the requested members that exist in request order.
    [Existing_batch] captures members owned by the specified batch in outbox
    order. Its terminal observation is used for accept and reject events.
    [requires] and [introduces] are needed when partitioning a definitive
    rejection. *)

type config =
  { checkpoint : Types.server_cursor
  ; checkpoint_checksum : string
  ; maximum_wire_bytes : int
  ; revision : int
  }

(** {1 Capability details} *)

type acceptance_position =
  | Awaiting_authoritative
  | Covered of { superseded : bool }

type plan = private
  | Submit of Graph.Uuid.t list
  | Retry of Types.submission_batch_id
  | Accept of Types.submission_batch_id * Types.acceptance_barrier * acceptance_position
  | Reject_stale of
      { batch_id : Types.submission_batch_id
      ; through : Types.server_cursor
      ; covered : bool
      }
  | Reject_definitive of
      { batch_id : Types.submission_batch_id
      ; accepted : Graph.Uuid.t list
      ; blocked : Graph.Uuid.t list
      ; resend : Graph.Uuid.t list
      }
  | Duplicate

type instruction = private
  | Capture_evidence
  | Check_dependencies
  | Apply of plan
  | Deny of Types.outbox_transition_error
  | Validate_commit
  | Write
  | Complete_duplicate
  | Publish_commit
  | Roll_back of Types.outbox_transition_error

type dependency_candidate =
  { mutation_id : Graph.Uuid.t
  ; owner_sequence : int
  ; introduced : Graph.Uuid.t list Lazy.t
  }

type dependency_evidence =
  { required : Graph.Uuid.t list Lazy.t list
  ; candidates : dependency_candidate Seq.t
  }

(** Supply one [required] entry per captured member, in request order.
    [candidates] is a replayable snapshot stream in increasing sequence order.
    Each [introduced] value lists UUIDs owned by a queued record and is empty
    for records outside the queue. The stream and lazy values are pure and
    consumed inside the lock before preparation leaves the runner. *)

type input_event =
  | Begin of
      { request : Types.outbox_transition
      ; database_closed : bool
      ; token_matches : bool
      }
  | Captured of target
  | Dependencies_observed of dependency_evidence
  | Commit_requested of
      { owner_matches : bool
      ; database_closed : bool
      }
  | Commit_checked of
      { revision : int
      ; validation : (unit, Types.outbox_transition_error) result
      }
  | Persistence_finished of (unit, string) result

type state

module Machine :
  Stm_spec.S
  with type t = state
   and type input_event = input_event
   and type output_instruction = instruction
   and type config = config
   and type init_error = unit

module Test : sig
  include
    Stm_spec.TEST
    with type t = Machine.t
     and type input_event = Machine.input_event
     and type output_instruction = Machine.output_instruction
     and type transition = Machine.transition
     and type config = Machine.config
     and type init_error = Machine.init_error

  (** Generate requests against a supplied evidence fixture. *)
  val arb_request : config -> target -> Types.outbox_transition QCheck.arbitrary
end

(** {1 Lifecycle and recovery}

    [Capture_evidence] follows request admission. [Check_dependencies] follows
    member validation and asks for dependency evidence. [Dependencies_observed]
    rejects the first requested member with an unselected earlier queued owner.
    [Apply] creates a preparation.

    Commit checks the owner and closed status before checking consumption.
    [Validate_commit] asks for the checked wire result. Validation errors take
    precedence over stale revisions. Both leave the preparation available.
    [Write] and [Complete_duplicate] consume the preparation and its protection
    request before effects run. [Persistence_finished] settles a write.
    [Roll_back] requires restoring the runner's tentative changes. A failed
    write requires a new preparation from restored durable state.
    [Publish_commit] allows publishing the settled change.

    A covered acceptance requires durable origin evidence for every member.
    A matching terminal or pending Stale reply may be a duplicate. *)

(** {1 Observation and helpers} *)

val advance_cursor : Types.server_cursor -> int -> (Types.server_cursor, string) result

val expected_origin_cursor
  :  baseline:Types.server_cursor option
  -> ordinal:int option
  -> count:int option
  -> (Types.server_cursor, string) result

val checksum_payload : string -> string
