module Account_pure_lifecycle : sig
  (**
      Admit verified native accounts while previous runtime and worker owners
      retire. This process-local machine is pure. Application verifies native
      frames and interprets the returned instructions. *)

  type verification =
    { ticket : Journal_startup.Presentation.ticket
    ; user_id : string option
    }

  type claim
  type t

  type input_event =
    | Verified of { verification : verification; needs_retirement : bool }
    | Previous_retired
    | Invalidate
    | Stop
    | Resume

  type output_instruction = Revoke of claim | Retire_previous | Install of claim
  type config = unit
  type init_error = |

  include Stm_spec.S
    with type t := t
     and type input_event := input_event
     and type output_instruction := output_instruction
     and type config := config
     and type init_error := init_error

  (** Install [next] before interpreting effects in order. Recheck each claim
      with {!current} when executing it. Queue [Previous_retired] only after
      the old owners have retired. *)

  (**
      During retirement, verification revokes current authority without
      installing the new account. Further frames replace the pending claim
      without requesting retirement again. Only the latest signed-in claim
      can install on retirement. A verification with [user_id = None] revokes
      immediately.

      [Invalidate], [Stop] and [Resume] clear claims without canceling
      retirement. [Stop] also suppresses signed-in verifications until
      [Resume]. Duplicate retirement confirmations after cleanup are ignored.
      An exhausted claim serial forces revocation in place of installation. *)

  val waiting : t -> bool
  val verification : claim -> verification
  val current : t -> claim -> bool
  (** Claims are bound to a verification ticket and a process-local serial.
      Check against the latest state before granting or revoking authority.
      A repeated verification can supersede a queued claim for the same
      account. Claims do not survive process restart. *)

  module Test : Stm_spec.TEST
    with type t = t
     and type input_event = input_event
     and type output_instruction = output_instruction
     and type transition = transition
     and type config = config
     and type init_error = init_error
end

module For_testing : sig
  type detail_action =
    | Append
    | Attach_file
    | Open_block of string
    | Delete_block of string
    | Load_more of string
    | Retry
    | Submit of string
    | Task_intent of string

  val timeline_media_row
    :  routes:Journal_routes.t
    -> graph_generation:int
    -> Journal_graph_projection.timeline_entry
    -> Journal_view.Event.Handler.t
    -> Journal_view.View.t

  val detail_page
    :  routes:Journal_routes.t
    -> write_enabled:bool
    -> (detail_action -> unit)
    -> Journal_view.View.Body.t

  val favorites_page
    :  Journal_worker_coordination.Worker_api.favorites
    -> Journal_view.View.t

  val read_block_entropy : unit -> bytes

  val with_block_identity
    :  ?entropy:(unit -> bytes)
    -> creation_time:Journal_time.t
    -> f:(Logseq_db_types.Graph_types.Uuid.t -> 'a)
    -> unit
    -> ('a, string) result

  (** [defer_host_apply] receives the delivery callback for each successful
      host apply response. A test can hold it and invoke it once on the UI thread
      to control when the application observes the acknowledgement. *)
  val app_with_service
    :  ?on_client:
         (( Logseq_db_worker_lui.Logseq_db_worker_lui_service.request
            , Logseq_db_worker_lui.Logseq_db_worker_lui_service.response
            , Logseq_db_worker_lui.Logseq_db_worker_lui_service.push )
            Logseq_db_worker_lui.Journal_worker.client
          -> unit)
    -> ?defer_host_apply:((unit -> unit) -> unit)
    -> ?on_view_region:(string -> unit)
    -> ?on_platform_request:(bytes -> unit)
    -> ?calendar_sampler:Journal_calendar.Sampler.t
    -> ( Logseq_db_worker.Config.t
         , Logseq_db_worker_lui.Logseq_db_worker_lui_service.request
         , Logseq_db_worker_lui.Logseq_db_worker_lui_service.response
         , Logseq_db_worker_lui.Logseq_db_worker_lui_service.push )
         Logseq_db_worker_lui.Journal_worker.Service.t
    -> Journal_bridge.hooks
end

val native_hooks : Journal_bridge.hooks

type cleanup = Discard_staged_file of Journal_asset_import.staged

(** Reduce Journal root navigation, capture lifecycle, graph changes, and typed worker
    completions.

    Check persistence before installing [next], then execute effects in order.
    Recheck import ownership when executing staging cleanup. A stale picker
    reply can require cleanup even when it leaves state unchanged. *)
module Root_navigation : sig
  type t

  type input_event =
    | Select of Journal_routes.destination
    | Capture_opened
    | Capture_closed
    | Capture_discarded
    | Capture_reused
    | Capture_picker_requested of Journal_asset_import.source
    | Capture_asset_picked of Journal_asset_import.staged * int option
    | Capture_assets_picked of
        Journal_asset_import.staged list * int option * string option
    | Capture_attachment_edit of string
    | Capture_attachment_edit_closed of int option
    | Capture_attachment_edited of
        { request_id : int option
        ; token : string
        ; staged : Journal_asset_import.staged
        }
    | Capture_native_edit of Journal_view.Event.Payload.text_edit
    | Capture_task_intent of bool
    | Capture_edited of string
    | Capture_admitted of Journal_capture.t
    | Initial_feed_started of
        { request_generation : int64; local_day : int option }
    | Completed of Journal_graph_runtime.response
    | Graph_focused of { generation : int; graph_id : Logseq_db_types.Graph_types.Uuid.t }
    | Graph_replaced of
        { generation : int
        ; graph_id : Logseq_db_types.Graph_types.Uuid.t option
        }
    | Account_cleared

  type output_instruction =
    | Cleanup of cleanup
    | Record_feed_loaded of { days : int; entries : int }
  type config = Startup | Graph_generation of int
  type init_error = |

  include Stm_spec.S
    with type t := t
     and type input_event := input_event
     and type output_instruction := output_instruction
     and type config := config
     and type init_error := init_error

  (**
      A matching picker request may transfer staging ownership to the draft.
      An unowned stale reply returns cleanup only for paths the composer does
      not own. Closing Capture keeps its draft. A graph replacement retains
      drafts under named graphs and retires an anonymous draft. Account clearing
      also retires retained drafts. [Initial_feed_started] retires the previous
      presentation and records the first request when a local day is available.
      Startup telemetry is requested on the first accepted complete feed result.
      Partial results and stale or duplicate completions do not request telemetry. *)

  val next_graph
    :  current:Logseq_db_types.Graph_types.Uuid.t
    -> Logseq_db_types.Graph_types.Uuid.t list
    -> Logseq_db_types.Graph_types.Uuid.t option

  (** Remove the retained draft for an inactive [graph_id] and return the next
      state with the cleanup plan for its owned staged attachments in
      capture-draft then append-draft order. The active draft and other
      retained graphs are unchanged. Local copy removal guards the selected
      and resident graphs before calling this. *)
  val discard_retained_graph_draft
    :  t
    -> Logseq_db_types.Graph_types.Uuid.t
    -> t * cleanup Rrbvec.t

  val diagnostic_rows : t -> (string * string) list
  val destination : t -> Journal_routes.destination
  val capture_presented : t -> bool
  val capture : t -> Journal_capture.t option
  val favorites : t -> Journal_routes.Favorites.t
  val capture_edit_request : t -> Journal_asset_import.edit_request option

  (** Pure properties for navigation, graph draft ownership, picker lifecycle,
      and initial feed acceptance. [precond] selects the event scenarios modeled by
      [arb_input_event] and [postcond]. *)
  module Test : Stm_spec.TEST
    with type t = t
     and type input_event = input_event
     and type output_instruction = output_instruction
     and type config = config
     and type init_error = init_error
     and type transition = transition
end

(** Resolve a runtime waiting response using the owning chain's recovery
    status. Scheduled recovery stays waiting; paused and unscheduled waits
    become actionable same-identity failures. *)
val resolve_waiting_response
  :  recovery_status:
       Journal_graph_mutation_confirmation.Pure_insertion.recovery_status option
  -> Journal_graph_runtime.response
  -> Journal_graph_runtime.response

(** Apply the routes transition for a resolved child recovery response. *)
val apply_child_composer_response
  :  Journal_routes.t
  -> Journal_graph_runtime.response
  -> Journal_routes.t

(** Failed Capture waiting for automatic recovery without a live runtime chain.
    Paused chains are excluded. *)
val resumable_capture
  :  runtime:Journal_graph_runtime.t
  -> Journal_capture.t
  -> Journal_graph_projection.capture option

(** Failed retained child submissions eligible for automatic recovery without a
    live runtime chain. Paused chains are excluded. *)
val resumable_children
  :  runtime:Journal_graph_runtime.t
  -> Journal_routes.t
  -> ( Journal_graph_projection.create_child
     * Journal_graph_mutation_confirmation.Pure_insertion.t )
     Rrbvec.t

(** Production Capture Composer props for the current recovery state. *)
val capture_composer_props
  :  enabled:bool
  -> bots:(Journal_composer_view.bot_page Rrbvec.t, string) result option
  -> camera:bool option
  -> Root_navigation.t
  -> Journal_composer_view.props option

(** Production Append Composer props for the current recovery state. *)
val append_composer_props
  :  enabled:bool
  -> composer_error:string option
  -> camera:bool option
  -> Journal_routes.t
  -> Journal_composer_view.props option
