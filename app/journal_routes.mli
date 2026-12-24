(**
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
  | Open_code_detail of prepared_open * string * string option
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
  | Asset_committed of string
  | Asset_failed of { operation : string; message : string; definitive : bool }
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
  | Await_child_confirmation of { block_id : string; message : string }
  | Retain_child_chain of
      Journal_graph_projection.create_child * Journal_graph_mutation_confirmation.Pure_insertion.t
  | Commit_delete of string
      (** Remove the subtree from all owned routes, retire its root drafts, and
          emit cleanup instructions for their staged attachments. *)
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

(** The UI scheduler prepares each open and supplies the request generation.
    Install [next] before interpreting effects and queue completions for later
    serialized turns. *)

(** Allocate a fresh process-local native entry ID on the UI scheduler, before
    calling [step]. An open prepared against a changed stack or consumed entry
    leaves the current state unchanged. *)
val prepare_open : t -> block_id:string -> prepared_open

val favorite_block_id : Worker_pure_data.favorite_item -> string

val destination : t -> destination
val route : t -> route

(** Initial body progress becomes visible only while the same request remains
    pending after its grace period. Content completion has no minimum delay. *)
val loading_indicator : t -> bool
val loading_requests : t -> (string * int64) list
val detail_block_id : t -> string option
val detail_request_generation : t -> int64

(** Typed presentation path. Route entries and their changing detail states have
    separate ownership. Native path changes can only shorten the current path. *)
val path : t -> detail_route Lui_navigation.Path.t
val active_entry_id : t -> string option

(** Read-only rendering projection. Send events to the canonical owner with
    this [entry_id]. *)
val at_entry : t -> entry_id:string -> t option

(** A pending route keeps all initial non-asset content unpublished while
    bounded first-page discovery runs. Query/admit only the current owner;
    covered completions retain their own route identity. *)
val initial_load : t -> (Journal_ids.Text_input.session_id * string) option
val detail : t -> Journal_detail.t option

(** Full-screen code entries are self-contained snapshots pushed through the
    same typed path. They issue no graph requests, survive runtime replacement
    unchanged, and read as the [Detail] route so graph switching stays
    disabled while presented. *)
val code_detail : t -> (string * string option) option
val pending_attachments : t -> Journal_asset_import.staged list

(** Picker completion ownership survives navigation; stale generations are ignored. *)
val child_capture_at
  :  t
  -> entry_id:string
  -> request_generation:int64
  -> Journal_capture.t option

val child_saving_at : t -> entry_id:string -> request_generation:int64 -> bool

val child_attachment_imports
  :  t
  -> child:Journal_model.t
  -> parent:Journal_model.t
  -> (string * Journal_asset_import.staged list) option

(** Whether any live or retained Detail composer owns an asset import,
    including a failed or rejected one awaiting projection completion. *)
val has_asset_import : t -> bool

(** Whether a live or retained Detail asset-only submission is actively
    awaiting its inserted block confirmation. Scope this to Saving attempts for
    termination; failed/rejected imports do not retain the Worker lifecycle. *)
val has_pending_asset_import : t -> bool

module Favorites : sig
  (**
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

  (** Install [next] before running reads. Queue [loaded ticket result] for
      success or [Completed (ticket, Error failure)] for failure with the
      original ticket. *)

  (**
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

(** An accepted child save for this exact command whose matching composer still
    owns pending attachments in [Saving_child] mode. *)
val child_attachment_saving : t -> Journal_graph_projection.create_child -> bool
val child_projection_applied : t -> command:Journal_graph_projection.create_child
  -> child:Journal_model.t -> parent:Journal_model.t -> error:string option -> bool
val child_failure_applied : t -> command:Journal_graph_projection.create_child -> message:string -> bool

val child_chain : t -> command:Journal_graph_projection.create_child ->
  Journal_graph_mutation_confirmation.Pure_insertion.t option

(** Failed retained submissions only, deduplicated by original mutation and latest
    explicit status choice. The current editor text is not a submitted payload. *)
val pending_child_submissions : t -> (Journal_graph_projection.create_child * Journal_graph_mutation_confirmation.Pure_insertion.t) Rrbvec.t

module Test :
  Stm_spec.TEST
    with type t = t
     and type input_event = input_event
     and type output_instruction = output_instruction
     and type config = config
     and type init_error = init_error
     and type transition = transition
