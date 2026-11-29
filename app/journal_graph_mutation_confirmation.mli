(** {1 TLDR}

    Plan canonical mutation readback and own pure insertion/capture chains.
    Initialize a child or capture chain with its admitted write payload. Bind
    that payload to a Worker intent and presentation, then feed external
    completions to {!Pure_insertion.step}. The host installs the returned state
    and interprets the ordered instructions. The reducer owns the process-local
    chain and performs no I/O. The Worker owns admission and receipts.

    {1 Minimal usage example}

    For an admitted insertion, bind stage zero at round one to the Worker's
    intent and presentation. On progress the host supplies [state], [index],
    [round], [progress] and the instruction interpreter [interpret]:
    {[
      let transition =
        Pure_insertion.step !state (Mutation_progress (index, round, progress))
      in
      state := transition.next;
      List.iter interpret transition.effects
    ]}
    Queue interpreter callbacks for later serialized turns.

    {1 Capability details} *)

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

type planning = (Graph.Uuid.t, string) result

type step =
  | Continue of planning
  | Confirmed of confirmation
  | Absent of {purpose:purpose; block_id:string}
  | Failed of string

type ports =
  { now : unit -> int64
  ; plan_read : source_epoch:int64 -> read -> Worker.block_summary Worker.query -> Graph.Uuid.t
  }

type t

val create : unit -> t
val reset : t -> unit
val current : t -> read -> bool
val start : t -> ports:ports -> purpose -> planning
val retry_stale : t -> ports:ports -> read -> planning option

val receive_summary
  :  t
  -> ports:ports
  -> read
  -> lookup:Worker_pure_data.block_lookup
  -> page:Worker_pure_data.page_lookup option
  -> items:Worker_pure_data.child_member list
  -> next_cursor:Worker_pure_data.child_member Worker.continuation option
  -> scope_revision:string
  -> generation:string
  -> projection_revision:string
  -> step

val reference_fragment
  :  read
  -> target:Worker_pure_data.block_record
  -> final_children:Worker_pure_data.child_member list
  -> Worker_pure_data.block_record Rrbvec.t

val worker_query : read -> Worker.block_summary Worker.query

(** Pure business ordering for one child insertion and its status sub-operations.
    The Worker coordinator remains the authority for admission and receipts. *)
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
