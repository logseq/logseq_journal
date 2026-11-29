val sync_phase_name
  :  Logseq_db_worker_lui.Logseq_db_worker_lui_service.sync_phase
  -> string

val graph_phase_name : Logseq_db_worker.graph_phase -> string

val diagnostic_phase_rows
  :  snapshot:Logseq_db_worker_lui.Logseq_db_worker_lui_service.snapshot option
  -> graph:Logseq_db_worker.graph_state
  -> (string * string) list

val diagnostic_rows
  :  Logseq_db_worker_lui.Logseq_db_worker_lui_service.diagnostics
  -> (string * string) list

module Admission_refresh = Journal_admission_refresh

val format_bytes : int -> string
val admission_rows : Admission_refresh.observation -> (string * string) list

(** Pure account admission while previous runtime/resource owners retire.
    Verified native frames are inputs; only a real retirement fact releases the
    latest pending identity. Auth/catalog remain Application-owned. *)
module Account_pure_lifecycle : sig
  type verification={ticket:Journal_startup.Presentation.ticket;user_id:string option}
  type claim
  type instruction=Revoke of claim|Retire_previous|Install of claim
  type t
  val initial:t
  val waiting:t -> bool
  val verification:claim -> verification
  (** Recheck on the actual queued interpretation turn, including None/ABA and stop. *)
  val current:t -> claim -> bool
  val invalidate:t -> t
  val stop:t -> t
  val resume:t -> t
  val observe:t -> needs_retirement:bool -> verification -> t * instruction list
  val retired:t -> t * instruction list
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

  val diagnostics_page : Journal_view.Event.Handler.t -> Journal_view.View.Body.t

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

  val app_with_service
    :  ?on_client:
         (( Logseq_db_worker_lui.Logseq_db_worker_lui_service.request
            , Logseq_db_worker_lui.Logseq_db_worker_lui_service.response
            , Logseq_db_worker_lui.Logseq_db_worker_lui_service.push )
            Logseq_db_worker_lui.Journal_worker.client
          -> unit)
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

    {1 TLDR}

    [initial] prepares the root model. [step] computes its next state and ordered
    instructions without doing I/O. The application applies staging cleanup
    through its ownership guard, installs the next state, then records feed
    telemetry. A stale picker reply may require cleanup even when state identity
    is unchanged. *)
module Root_navigation : sig
  type t

  type input_event =
    | Select of Journal_routes.destination
    | Capture_opened
    | Capture_closed
    | Capture_discarded
    | Capture_picker_requested of Journal_asset_import.source
    | Capture_asset_picked of Journal_asset_import.staged * int option
    | Capture_assets_picked of
        Journal_asset_import.staged list * int option * string option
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
    | Local_copy_deleted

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

  (** {1 Minimal usage example}

      The serialized caller supplies [state], [event], [discard] for guarded
      staging cleanup, and [record_feed] for startup telemetry:
      {[
        let transition = Root_navigation.step !state event in
        let telemetry =
          List.filter_map (function
            | Root_navigation.Cleanup cleanup -> discard cleanup; None
            | Record_feed_loaded { days; entries } -> Some (days, entries))
            transition.effects
        in
        state := transition.next;
        List.iter (fun (days, entries) -> record_feed ~days ~entries) telemetry
      ]}
      Use [initial Startup] when starting the application. *)

  (** {1 Lifecycle and recovery}

      A matching picker request may transfer staging ownership to the draft.
      An unowned stale reply returns cleanup only for paths the composer does
      not own. Closing Capture keeps its draft. A graph replacement retains
      drafts under named graphs and retires an anonymous draft. Account clearing
      also retires retained drafts. [Initial_feed_started] retires the previous
      presentation and records the first request when a local day is available.
      Startup telemetry is requested on the first accepted complete feed result.
      Partial results and stale or duplicate completions do not request telemetry. *)

  (** {1 Observation and helpers} *)

  val next_graph
    :  current:Logseq_db_types.Graph_types.Uuid.t
    -> Logseq_db_types.Graph_types.Uuid.t list
    -> Logseq_db_types.Graph_types.Uuid.t option

  val diagnostic_rows : t -> (string * string) list
  val destination : t -> Journal_routes.destination
  val capture_presented : t -> bool
  val capture : t -> Journal_capture.t option
  val favorites : t -> Journal_routes.Favorites.t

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
