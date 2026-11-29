(** {1 TLDR}

    Plan canonical mutation readback and own pure insertion/capture chains.
    The readback reducer takes a request purpose or a Worker result and decides
    whether to read again, confirm the target, or report failure. The insertion
    chain reducer owns the ordering of writes and confirmations. The host
    installs each new state before interpreting its instructions and owns all
    I/O and persistence. *)

module Graph = Logseq_db_types.Graph_types
module Worker = Journal_worker_coordination.Worker_api

type purpose =
  | Updated of { block_id : string }
  | Update_conflict_refresh of { block_id : string }
  | Delete_conflict_refresh of { block_id : string }

type read

type confirmation =
  { purpose : purpose
  ; block_id : string
  ; value : Worker_pure_data.block_record
  ; revision : string
  ; page : Graph.page
  ; page_revision : string
  ; scope_revision : string
  ; children : Worker_pure_data.child_member Rrbvec.t
  }

type input_event =
  | Reset
  | Start of { purpose : purpose; stamp : int64 }
  | Stale_cursor of { read : read; stamp : int64 }
  | Read_failed of { read : read; message : string }
  | Summary of { read : read; stamp : int64; value : Worker.block_summary }

type output_instruction =
  | Read_summary of { source_epoch : int64; read : read }
  | Confirmed of confirmation
  | Absent of { purpose : purpose; block_id : string }
  | Retry_exhausted
  | Failed of string

include Stm_spec.S
  with type input_event := input_event
   and type output_instruction := output_instruction
   and type config = unit

(** {1 Minimal usage example}

    The caller supplies the [state] reference, [block_id], a fresh request
    [stamp] and the [interpret] function.
    {[
      let transition = step !state (Start { purpose = Updated { block_id }; stamp }) in
      state := transition.next;
      List.iter interpret transition.effects
    ]}
    For each [Read_summary], the interpreter schedules [worker_query read]
    with the indicated source epoch. A later serialized turn sends [Summary]
    or [Stale_cursor] with that exact [read] and a fresh candidate stamp.
    Other Worker read failures send [Read_failed] with the read and its message. *)

(** {1 Lifecycle and recovery}

    A scheduled read supersedes the previous read for the same target. A stamp
    belongs to that exact read and must stay unique across resets. A stale
    cursor or change in snapshot revisions can restart an awaiting chain at
    most twice. A terminal decision finishes the read and keeps its stamp for
    synchronous publication. [Read_failed] finishes the read and emits [Failed]
    with the Worker message. Replayed results for a finished read emit no
    instructions. [Reset] invalidates every issued read. *)

(** Whether the latest read still accepts a result. *)
val awaiting : t -> read -> bool

(** Whether the stamp is the latest for its target, including a finished read
    during synchronous publication. *)
val current : t -> read -> bool

(** {1 Observation and helpers} *)

val reference_fragment
  :  read
  -> target:Worker_pure_data.block_record
  -> final_children:Worker_pure_data.child_member list
  -> Worker_pure_data.block_record Rrbvec.t

val worker_query : read -> Worker.block_summary Worker.query

module Test : Stm_spec.TEST
  with type t = t
   and type input_event = input_event
   and type output_instruction = output_instruction
   and type config = config
   and type init_error = init_error
   and type transition = transition

(** {1 Insertion and capture chains} *)

(** Pure business ordering for one child insertion and its status sub-operations.
    The Worker coordinator remains the authority for admission and receipts.
    On progress, the host supplies the current [state], [index], [round] and
    [progress] and interprets the returned instructions in order.
    {[
      let transition =
        Pure_insertion.step !state (Mutation_progress (index, round, progress))
      in
      state := transition.next;
      List.iter interpret transition.effects
    ]}
    Queue interpreter callbacks for later serialized turns. *)
module Pure_insertion : sig
  type stage
  type t
  type recovery = private { mutation_id : string; round : int64; delay : float }

  type config =
    | Create_child of
        { command : Journal_graph_projection.create_child
        ; page : Graph.page
        ; resolved_status : Graph.Uuid.t option
        ; insert : Worker.mutation_command
        }
    | Capture of
        { command : Journal_graph_projection.capture
        ; resolved_status : Graph.Uuid.t option
        ; root : Worker_pure_data.append_node
        }

  type init_error = string

  type binding =
    { index : int
    ; round : int64
    ; intent : Worker.durable_intent
    ; presentation : Worker.presentation
    }

  type input_event =
    | Retarget_child of Journal_graph_projection.create_child * Graph.Uuid.t option
    | Retarget_capture of Journal_graph_projection.capture * Graph.Uuid.t option
    | Bind of binding
    | Rebind_ack of binding
    | Retry_requested
    | Mutation_progress of int * int64 * Worker.mutation_progress
    | Write_interrupted of int * int64 * string
    | Child_read_finished of int64 * Worker.block_summary
    | Read_failed of int64 * string
    | Parent_projection_ready of int64
    | Presentation_applied of int64 * Worker.presentation
    | Acknowledgement_finished of int * int64 * (unit, string) result
    | Recovery_elapsed of recovery

  type output_instruction =
    | Write of int * int64
    | Read_child of int64
    | Read_parent of int64 * Worker.block_summary
    | Present of int64
    | Acknowledge of int * int64 * Worker.durable_intent * Worker.presentation
    | Complete
    | Ignore
    | Wait of string
    | Schedule_recovery of recovery
    | Binding_refused of Worker.error
    | Retarget_refused of string

  (** Construction validates the exact admitted payload. The first stage is
      ready for binding at index zero and round one. *)
  include Stm_spec.S
    with type t := t
     and type config := config
     and type init_error := init_error
     and type input_event := input_event
     and type output_instruction := output_instruction

  (** {2 Capability details}

      The synchronous helpers call [step] and return its typed acceptance or
      refusal. A refusal leaves the input chain unchanged. *)

  val capture_command : Journal_graph_projection.capture -> Journal_graph_projection.create_child
  val stage_intent : Worker.session -> stage -> (Worker.durable_intent,Worker.error) result
  val bind : t -> index:int -> round:int64 -> intent:Worker.durable_intent
    -> presentation:Worker.presentation -> (t, Worker.error) result
  val rebind_ack : t -> index:int -> round:int64 -> intent:Worker.durable_intent
    -> presentation:Worker.presentation -> (t, Worker.error) result
  val retarget : t -> command:Journal_graph_projection.create_child
    -> resolved_status:Graph.Uuid.t option -> (t,string) result
  val retarget_capture : t -> command:Journal_graph_projection.capture
    -> resolved_status:Graph.Uuid.t option -> (t,string) result

  (** {2 Lifecycle and recovery}

      Old rounds and callbacks outside their owning phase are ignored. Unknown
      writes retain their durable intent and cannot be acknowledged. A known
      rejection must reach the presentation and acknowledgement barrier before
      settlement. Each delayed retry emits one [Schedule_recovery] instruction
      before [Wait]. The host returns that token via [Recovery_elapsed] after
      its timer. Tokens are process-local and replaced by a fresh retry round. *)

  (** {2 Observation and helpers} *)

  val command : t -> Journal_graph_projection.create_child
  val page : t -> Graph.page
  val failure : t -> Worker.error option
  val resolved_status : t -> Graph.Uuid.t option
  val canonical : t -> Worker.block_summary option
  val presentation : t -> Worker.presentation option
  val stage : t -> int -> stage
  val stage_id : stage -> Graph.Uuid.t
  val insert_rejected : t -> bool
  val status_mutation_id : domain:string -> mutation_id:string -> revision:int64
    -> block:Graph.Uuid.t -> Graph.Uuid.t option -> Graph.Uuid.t
  val matches_child : t -> Journal_graph_projection.create_child -> bool
  val matches_capture : t -> Journal_graph_projection.capture -> bool

  module Test : Stm_spec.TEST
    with type t = t
     and type config = config
     and type init_error = init_error
     and type input_event = input_event
     and type output_instruction = output_instruction
     and type transition = transition
end
