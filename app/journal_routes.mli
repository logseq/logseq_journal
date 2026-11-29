(** {1 TLDR}

    Own the Journals and Favorites destination, native detail stack, staged
    detail loads, and process-local per-parent composers. [step] computes the
    next state and ordered graph requests or attachment cleanup without I/O.
    Requests and callbacks carry their original entry or request generation.
    Retained drafts can survive graph switches. The application owns restart
    storage and binds retained content to its account and graph. *)

type destination =
  | Journals
  | Favorites

type route =
  | Timeline
  | Detail_loading
  | Detail
  | Missing_detail
  | Failed_detail of string

type t
type detail_route = string
type prepared_open
type retained_drafts

type input_event =
  | Select_destination of destination
  | Open_detail of prepared_open * int64
  | Native_path_changed of detail_route Lui_navigation.Path.t
  | Back
  | Pop_to_root
  | Retry_detail of { entry_id : string option; request_generation : int64 }
  | Observe_loading_delay of { entry_id : string; request_generation : int64; elapsed : float }
  | Load_initial
  | Detail_loaded of int64 * Journal_graph_projection.detail
  | Detail_failed of
      { block_id : string option
      ; request_generation : int64
      ; stale_cursor : bool
      ; missing : bool
      ; message : string
      }
  | Observed_missing of { entry_id : string; request_generation : int64; block_id : string }
  | Observed_present of { entry_id : string; request_generation : int64; block_id : string }
  | Update_detail of { entry_id : string option; detail : Journal_detail.t }
  | Block_updated of Journal_model.t
  | Children_reconciled of Journal_graph_projection.detail
  | Update_child_capture of { entry_id : string; request_generation : int64; capture : Journal_capture.t }
  | Child_created of { child : Journal_model.t; parent : Journal_model.t }
  | Child_failed of { block_id : string; message : string }
  | Preview_child_created of
      { command : Journal_graph_projection.create_child
      ; child : Journal_model.t
      ; parent : Journal_model.t
      ; error : string option
      }
  | Preview_child_failed of { command : Journal_graph_projection.create_child; message : string }
  | Reject_child of { command : Journal_graph_projection.create_child; message : string }
  | Await_child_confirmation of string
  | Retain_child_chain of
      Journal_graph_projection.create_child * Journal_graph_mutation_confirmation.Pure_insertion.t
  | Commit_delete of string
  | Restore_drafts of retained_drafts
  | Background
  | Graph_unavailable
  | Runtime_replaced

type output_instruction =
  | Send_graph_request of Journal_graph_request.t
  | Discard_staged_attachment of Journal_asset_import.staged

type config = unit
type init_error = |

include Stm_spec.S
  with type t := t
   and type input_event := input_event
   and type output_instruction := output_instruction
   and type config := config
   and type init_error := init_error

(** {1 Minimal usage example}

    The UI scheduler owns [routes] and supplies the new [request_generation],
    target [block_id], and [interpret] for instructions:
    {[
      let target = prepare_open !routes ~block_id in
      let transition = step !routes (Open_detail (target, request_generation)) in
      routes := transition.next;
      List.iter interpret transition.effects
    ]}
    [interpret] enqueues completion events for later serialized turns.

    {1 Navigation and lifecycle} *)

(** Allocate a fresh process-local native entry ID on the UI scheduler, before
    calling [step]. An open prepared against a changed stack or consumed entry
    leaves the current state unchanged. *)
val prepare_open : t -> block_id:string -> prepared_open

val favorite_block_id : Worker_pure_data.favorite_item -> string

val create : unit -> t

val open_favorite
  :  t
  -> request_generation:int64
  -> Worker_pure_data.favorite_item
  -> t * Journal_graph_request.t option

val destination : t -> destination
val select_destination : t -> destination -> t
val route : t -> route

(** Initial body progress becomes visible only while the same request remains
    pending after its grace period. Content completion has no minimum delay. *)
val loading_indicator : t -> bool
val loading_requests : t -> (string * int64) list
val observe_loading_delay
  : t -> entry_id:string -> request_generation:int64 -> elapsed:float -> t
val open_detail : t -> block_id:string -> request_generation:int64 -> t
val detail_block_id : t -> string option
val detail_request_generation : t -> int64

(** Typed presentation path. Route entries and their changing detail states have
    separate ownership. Native path changes can only shorten the current path. *)
val path : t -> detail_route Lui_navigation.Path.t
val active_entry_id : t -> string option

(* Read-only rendering projection. Persist mutations on the canonical owner
    using [update_detail_at] / [retry_detail_at], rather than storing this view. *)
val at_entry : t -> entry_id:string -> t option
val update_detail_at : t -> entry_id:string -> Journal_detail.t -> t
val accept_path : t -> detail_route Lui_navigation.Path.t -> t
val pop_to_root : t -> t
val retry_detail : t -> request_generation:int64 -> t * Journal_graph_request.t option

val retry_detail_at
  :  t
  -> entry_id:string
  -> request_generation:int64
  -> t * Journal_graph_request.t option

val apply_detail_response
  :  t
  -> request_generation:int64
  -> Journal_graph_projection.detail
  -> t

val apply_missing_detail : t -> request_generation:int64 -> t

val apply_detail_failure
  :  ?block_id:string
  -> ?stale_cursor:bool
  -> t
  -> request_generation:int64
  -> missing:bool
  -> message:string
  -> t

(** A pending route keeps all initial non-asset content unpublished while
    bounded first-page discovery runs. Query/admit only the current owner;
    covered completions retain their own route identity. *)
val initial_load : t -> (Journal_ids.Text_input.session_id * string) option
val load_initial : t -> t * Journal_graph_request.t list

val detail : t -> Journal_detail.t option
val update_detail : t -> Journal_detail.t -> t
val apply_child_created : t -> child:Journal_model.t -> parent:Journal_model.t -> t
val pending_attachments : t -> Journal_asset_import.staged list

(** Picker completion ownership survives navigation; stale generations are ignored. *)
val child_capture_at
  :  t
  -> entry_id:string
  -> request_generation:int64
  -> Journal_capture.t option

val child_saving_at : t -> entry_id:string -> request_generation:int64 -> bool

(** Remove a committed subtree from all owned routes, retire its root drafts, and
    return their files to the application for cleanup. *)
val commit_delete : t -> block_id:string -> t * Journal_asset_import.staged list

val child_attachment_imports
  :  t
  -> child:Journal_model.t
  -> parent:Journal_model.t
  -> (string * Journal_asset_import.staged list) option

val apply_child_failure : t -> block_id:string -> message:string -> t
val back : t -> t
val background : t -> t
val runtime_replaced : t -> t
val graph_unavailable : t -> t

module Favorites : sig
  (** {1 TLDR}
      Own the graph-scoped Favorites query and its visible cache. The reducer
      issues typed read requests as effects. The application executes them
      and delivers their results as later events. *)

  type t
  type config = { graph_generation : int }
  type init_error = |
  type output_instruction = Journal_graph_request.favorites_request
  type page

  type query_error =
    | Stale_cursor
    | Read_failed of string

  type input_event =
    | Select of bool
    | Invalidate
    | Hide_target of string
    | Retry
    | Visible of
        { first_index : int
        ; last_exclusive : int
        }
    | Completed of output_instruction * (page, query_error) result

  include Stm_spec.S
    with type t := t
     and type config := config
     and type init_error := init_error
     and type input_event := input_event
     and type output_instruction := output_instruction

  (** {1 Minimal usage example}

      Given the caller's [graph_generation] and [run_read] function:
      {[
        let state = ref (Result.get_ok (initial { graph_generation })) in
        let dispatch event =
          let { next; effects } = step !state event in
          state := next;
          List.iter run_read effects
        in
        dispatch (Select true)
      ]}
      The runner queues a later serialized turn with [loaded ticket result]
      for success or [Completed (ticket, Error failure)] for failure. *)

  (** {1 Lifecycle and recovery}

      Each request ticket belongs to this graph generation and one in-flight
      query. A stale or duplicate completion leaves the state unchanged.
      Refresh keeps cached rows visible while it collects replacement pages.
      A stale cursor restarts from the first page while selected. Other
      failures keep the cache and wait for an explicit retry. *)

  val loaded
    :  output_instruction
    -> Journal_worker_coordination.Worker_api.favorites
    -> input_event

  (** Adapt an accepted Worker result to a reducer event, retaining the sealed
      continuation for the next query. *)

  (** {1 Observation and helpers} *)

  val revision : t -> int
  val items : t -> Worker_pure_data.favorite_item Rrbvec.t
  val loading : t -> bool
  val error : t -> string option
  val initialized : t -> bool
  val has_more : t -> bool

  module Test :
    Stm_spec.TEST
      with type t = t
       and type config = config
       and type init_error = init_error
       and type input_event = input_event
       and type output_instruction = output_instruction
       and type transition = transition
end

(** Content-only restart boundary. The application binds the graph/account and
    enforces its persistence limits; details reload before a composer is shown. *)
val recovery_captures : retained_drafts -> (string * Journal_capture.t) list
val recover_captures : (string * Journal_capture.t) list -> retained_drafts

val retained_attachments : retained_drafts -> Journal_asset_import.staged list
val retain_drafts : interrupted:bool -> t -> retained_drafts
val restore_drafts : t -> retained_drafts -> t

val has_child_request : t -> Journal_graph_projection.create_child -> bool
val child_projection_applied : t -> command:Journal_graph_projection.create_child
  -> child:Journal_model.t -> parent:Journal_model.t -> error:string option -> bool
val child_failure_applied : t -> command:Journal_graph_projection.create_child -> message:string -> bool

val child_chain : t -> command:Journal_graph_projection.create_child ->
  Journal_graph_mutation_confirmation.Pure_insertion.t option

(** Failed retained submissions only, deduplicated by original mutation and latest
    explicit status choice. The current editor text is not a submitted payload. *)
val pending_child_submissions : t -> (Journal_graph_projection.create_child * Journal_graph_mutation_confirmation.Pure_insertion.t) Rrbvec.t

(** {1 Property testing} *)

module Test :
  Stm_spec.TEST
    with type t = t
     and type input_event = input_event
     and type output_instruction = output_instruction
     and type config = config
     and type init_error = init_error
     and type transition = transition
