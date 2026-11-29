(** {1 TLDR}

    Plan Favorites list, membership and target reads for one Graph Runtime.
    The runtime owns worker authority and correlation. The reducer owns the
    current epoch and dependency state and returns ordered instructions. *)

module Graph = Logseq_db_types.Graph_types
module Error = Logseq_db_worker.Error
module Worker = Journal_worker_coordination.Worker_api

type t
type read
type rejection =
  | Projection_rejection of string
  | Worker_rejection of
      { operation : string; request_id : Graph.Uuid.t; error : Error.t }

type notification =
  | Favorites_loaded of Journal_graph_request.favorites_request * Worker.favorites
  | Favorites_failed of Journal_graph_request.favorites_request * bool * string
  | Favorites_invalidated
  | Diagnostic of { operation : string; request_id : Graph.Uuid.t; error : Error.t }
  | Rejected of rejection

type input_event =
  | Reset
  | Load of Journal_graph_request.favorites_request
  | Abandoned of read
  | Changes of
      { blocks : Graph.Uuid.t list
      ; pages : Graph.Uuid.t list
      ; structures : Worker_pure_data.structure_interest list
      }
  | List_completed of read * Worker.favorites
  | Page_completed of read * Worker_pure_data.page_lookup
  | Block_completed of read * Worker_pure_data.block_lookup
  | Memberships_completed of
      read * Worker_pure_data.child_member list
      * Worker_pure_data.child_member Worker.continuation option
  | Read_failed of
      { read : read
      ; request_id : Graph.Uuid.t
      ; code : Error.code
      ; message : string
      ; error : Error.t
      }

type demand = Foreground | Background

type reference_snapshot =
  | Page_snapshot of Worker_pure_data.page_lookup
  | Block_snapshot of Worker_pure_data.block_lookup
  | Membership_rows of Worker_pure_data.child_member list

type output_instruction =
  | Read :
      { demand : demand
      ; maximum_items : int
      ; operation : read
      ; query : 'a Worker.query
      }
      -> output_instruction
  | Remember_page of Graph.page
  | Observe_reference of reference_snapshot
  | Respond of notification

type config = unit
type init_error = |
include Stm_spec.S
  with type t := t
   and type input_event := input_event
   and type output_instruction := output_instruction
   and type config := config
   and type init_error := init_error

(** {1 Minimal usage example}

    [request] is the caller's list request. [interpret] registers each
    requested query with the runtime and publishes its notifications.
    Queue worker completions for a later serialized turn.

    {[
      let state = ref (Result.get_ok (Journal_graph_favorites_plan.initial ())) in
      let apply event =
        let transition = Journal_graph_favorites_plan.step !state event in
        state := transition.next;
        List.iter interpret transition.effects
      in
      apply (Journal_graph_favorites_plan.Load request)
    ]}

    {1 Lifecycle and recovery}

    A [read] is a process-local correlation value. Retain it with the
    corresponding typed worker query and return it only for that read's
    completion. Reset or a successful first list page retires prior
    dependency and membership reads. A change during a pending target read
    causes a replacement before the held snapshot can be used. Pass
    [Abandoned read] when the runtime retires a request without a completion.
    Only the read currently holding that dependency or membership slot can
    release it. Later dependency changes can then schedule a new read.
    Forward [Observe_reference] with the completed request's original source
    epoch. Dirty or obsolete completions do not emit this instruction. *)

val current : t -> read -> bool
val accepts_list : read -> bool
val accepts_page : t -> read -> bool
val accepts_block : t -> read -> bool
val accepts_memberships : read -> bool

(** {1 Observation and helpers} *)

val is_page_target : t -> string -> bool
val operation_name : read -> string

module Test : Stm_spec.TEST
  with type t = t
   and type input_event = input_event
   and type output_instruction = output_instruction
   and type config = config
   and type init_error = init_error
   and type transition = transition
