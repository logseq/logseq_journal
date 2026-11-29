(** {1 TLDR}

    Plan canonical mutation readback and own pure insertion/capture chains.
    The readback reducer takes a request purpose or a Worker result and decides
    whether to read again, confirm the target, or report failure. The host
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
    or [Stale_cursor] with that exact [read] and a fresh candidate stamp. *)

(** {1 Lifecycle and recovery}

    A scheduled read supersedes the previous read for the same target. A stamp
    belongs to that exact read and must stay unique across resets. A stale
    cursor or change in snapshot revisions can restart an awaiting chain at
    most twice. A terminal decision finishes the read and keeps its stamp for
    synchronous publication. Replayed [Summary] and [Stale_cursor] events for
    a finished read emit no instructions. [Reset] invalidates every issued read. *)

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
    The Worker coordinator remains the authority for admission and receipts. *)
module Pure_insertion : sig
  type stage
  type t
  type action =
    | Write of int * int64
    | Read_child of int64
    | Read_parent of int64 * Worker.block_summary
    | Present of int64
    | Acknowledge of int * int64 * Worker.durable_intent * Worker.presentation
    | Complete
    | Ignore
    | Wait of string
  val start : command:Journal_graph_projection.create_child -> page:Graph.page
    -> resolved_status:Graph.Uuid.t option -> insert:Worker.mutation_command -> (t * action,string) result
  val start_capture : command:Journal_graph_projection.capture -> resolved_status:Graph.Uuid.t option
    -> root:Worker_pure_data.append_node -> (t * action,string) result
  val capture_command : Journal_graph_projection.capture -> Journal_graph_projection.create_child
  val stage_intent : Worker.session -> stage -> (Worker.durable_intent,Worker.error) result
  val command : t -> Journal_graph_projection.create_child
  val page : t -> Graph.page
  val failure : t -> Worker.error option
  val resolved_status : t -> Graph.Uuid.t option
  val canonical : t -> Worker.block_summary option
  val presentation : t -> Worker.presentation option
  val stage : t -> int -> stage
  val stage_id : stage -> Graph.Uuid.t
  val interrupted : t -> index:int -> round:int64 -> string -> t * action
  val read_failed : t -> round:int64 -> string -> t * action
  val insert_rejected : t -> bool
  val status_mutation_id : domain:string -> mutation_id:string -> revision:int64
    -> block:Graph.Uuid.t -> Graph.Uuid.t option -> Graph.Uuid.t
  val retarget : t -> command:Journal_graph_projection.create_child
    -> resolved_status:Graph.Uuid.t option -> (t,string) result
  val matches_child : t -> Journal_graph_projection.create_child -> bool
  val matches_capture : t -> Journal_graph_projection.capture -> bool
  val retarget_capture : t -> command:Journal_graph_projection.capture -> resolved_status:Graph.Uuid.t option -> (t,string) result
  val bind : t -> index:int -> round:int64 -> intent:Worker.durable_intent
    -> presentation:Worker.presentation -> (t, Worker.error) result
  val receive : t -> index:int -> round:int64 -> Worker.mutation_progress -> t * action
  val read_child : t -> round:int64 -> Worker.block_summary -> t * action
  val projection_ready : t -> round:int64 -> t * action
  type recovery = private {mutation_id:string;round:int64;delay:float}
  (** One scheduled continuation after immediate recovery is exhausted. No clock
      is read here; the host returns the exact token after its external timer. *)
  val take_recovery : t -> t * recovery option
  val resume_recovery : t -> recovery -> t * action
  val retry : t -> t * action
  val applied : t -> round:int64 -> Worker.presentation -> t * action
  val acknowledged : t -> index:int -> round:int64 -> (unit,string) result -> t * action
  val rebind_ack : t -> index:int -> round:int64 -> intent:Worker.durable_intent
    -> presentation:Worker.presentation -> (t, Worker.error) result
end
