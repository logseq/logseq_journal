(** {1 TLDR}

    Decide how an outbox request can proceed from a snapshot of durable
    transport evidence. The database holds the lock while capturing the
    evidence and interpreting the plan. The reducer issues instructions for a
    separate commit. Preparation leaves the durable state unchanged. *)

(** {1 Minimal usage example}

    With a captured [config] and a [Types.outbox_transition] [request]:
    {[
      let state = Result.get_ok (Machine.initial config) in
      match (Machine.step state request).effects with
      | [ Apply plan ] -> prepare_for_commit plan
      | [ Deny error ] -> Error error
      | _ -> assert false
    ]}
    The database revalidates the preparation's generation and sync revision
    before writing its plan. *)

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
  | Submission of
      { members : member list
      ; queued_dependency_owners : (Graph.Uuid.t * Graph.Uuid.t list) list
      }
  | Existing_batch of
      { id : Types.submission_batch_id
      ; members : member list
      ; terminal : (terminal option, string) result
      }

(** [Submission] captures the requested members that exist. For each member,
    [queued_dependency_owners] gives the earlier queued mutation owning each
    required local UUID with such an owner.
    [Existing_batch] captures members owned by the specified batch in outbox
    order. Its terminal observation is used for accept and reject events.
    [requires] and [introduces] are needed when partitioning a definitive
    rejection. *)

type config =
  { checkpoint : Types.server_cursor
  ; checkpoint_checksum : string
  ; maximum_wire_bytes : int
  ; target : target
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
  | Apply of plan
  | Deny of Types.outbox_transition_error

type state

module Machine :
  Stm_spec.S
  with type t = state
   and type input_event = Types.outbox_transition
   and type output_instruction = instruction
   and type config = config
   and type init_error = unit

module Test :
  Stm_spec.TEST
  with type t = Machine.t
   and type input_event = Machine.input_event
   and type output_instruction = Machine.output_instruction
   and type transition = Machine.transition
   and type config = Machine.config
   and type init_error = Machine.init_error

(** {1 Lifecycle and recovery}

    [Machine.step] leaves the captured state unchanged and returns exactly one
    instruction. [Duplicate] requests no durable write. A covered acceptance
    requires durable origin evidence for every member. A matching terminal or
    pending Stale reply may be a duplicate. Interpret any other plan only while
    its capture revision is current. *)

(** {1 Observation and helpers} *)

val advance_cursor : Types.server_cursor -> int -> (Types.server_cursor, string) result

val expected_origin_cursor
  :  baseline:Types.server_cursor option
  -> ordinal:int option
  -> count:int option
  -> (Types.server_cursor, string) result

val checksum_payload : string -> string
