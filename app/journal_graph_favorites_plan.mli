(**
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

(** Install [next] before interpreting effects. Retain each [read] with its
    Worker query and return it only with that query's completion on a later
    serialized turn. Reset or a successful first list page retires prior
    dependency and membership reads. A change during a pending read requires a
    replacement before its snapshot can be used. Use [Abandoned read] when
    retiring a request without a completion. Only the current read can release
    its slot. Forward [Observe_reference] with the original request's source
    epoch. Dirty or obsolete completions do not emit it. *)

val current : t -> read -> bool
val accepts_list : read -> bool
val accepts_page : t -> read -> bool
val accepts_block : t -> read -> bool
val accepts_memberships : read -> bool

val is_page_target : t -> string -> bool
val operation_name : read -> string

module Test : Stm_spec.TEST
  with type t = t
   and type input_event = input_event
   and type output_instruction = output_instruction
   and type config = config
   and type init_error = init_error
   and type transition = transition
