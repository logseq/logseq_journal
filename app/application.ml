module Detail_observation = Journal_detail.Pure_observation
module ID = Journal_ids
module Ui = Journal_view
module V = Ui.View
module Graph_service = Logseq_db_worker_lui.Logseq_db_worker_lui_service
module Diagnostic_log = Journal_diagnostic_log
module Worker = Logseq_db_worker_lui.Journal_worker
module Worker_session = Logseq_db_worker_lui.Journal_worker_session
module Journal_worker_ids = Journal_worker_ids

let initial_timeline ~today =
  match Journal_timeline_state.initial { today } with
  | Ok timeline -> timeline
  | Error _ -> .
;;

let advance_timeline timeline event = (Journal_timeline_state.step timeline event).next

let unlock_log_count = Atomic.make 0

let unlock_log format =
  Printf.ksprintf
    (fun fields ->
       if Sys.getenv_opt "JOURNAL_UNLOCK_DIAGNOSTICS" = Some "1"
       then (
         let count = Atomic.fetch_and_add unlock_log_count 1 in
         try
           if count < 256 then Printf.eprintf "[journal-unlock] source=ui %s\n%!" fields
           else if count = 256 then Printf.eprintf "[journal-unlock] source=ui limit=reached\n%!"
         with
         | _ -> ()))
    format
;;

let unlock_failure = function
  | None -> "none"
  | Some Graph_service.During_e2ee -> "e2ee"
  | Some During_catalog -> "catalog"
  | Some During_authentication -> "authentication"
  | Some During_local_restore -> "local-restore"
  | Some During_bootstrap -> "bootstrap"
;;


module Effect = struct
  type 'a t = unit -> 'a

  let ignore : unit t = fun () -> ()
  let of_thunk f = f
  let bind (t : 'a t) ~f : 'b t = fun () -> f (t ()) ()
  let many (ts : unit t list) : unit t = fun () -> List.iter (fun t -> t ()) ts
  let run (t : unit t) = t ()
end

module Unlock_presentation = Journal_unlock_presentation

let unlock_scope (snapshot : Graph_service.snapshot) : Unlock_presentation.scope =
  { account_generation = snapshot.startup.account_generation
  ; graph_generation = snapshot.startup.graph_generation
  ; selected_graph = snapshot.selected_graph
  }
;;


module Admission_refresh = Journal_admission_refresh

let initial_admission_refresh =
  match Admission_refresh.initial () with
  | Ok state -> state
  | Error _ -> .
;;

type pending_delete =
  { mutation_id:string
  ; block_id:string
  ; settled_intent:(Journal_worker_coordination.Worker_api.durable_intent * Journal_worker_coordination.Worker_api.presentation) option
  }

type pending_status =
  { mutation_id : string
  ; block_id : string
  ; expected_revision : string
  ; task_state : Journal_model.task_state
  ; settled_intent : (Journal_worker_coordination.Worker_api.durable_intent * Journal_worker_coordination.Worker_api.presentation) option
  }

type timeline_notice =
  | Delete_pending of string
  | Delete_changed of string
  | Delete_failed of string
  | Status_pending of string
  | Status_failed of string
  | Copy_failed of string
  | Import_failed of string

let operation_failure = function
  | Some (Delete_pending message) ->
    Some("Delete pending",message,"The deletion result has not been confirmed.")
  | Some (Delete_changed message) ->
    Some("Block changed after deletion",message,"Review the current block before making another choice.")
  | Some (Delete_failed message) ->
    Some
      ( "Delete failed"
      , message
      , "The block is kept. Review it before trying Delete again." )
  | Some (Status_pending message) ->
    Some ("Status change pending", message, "The status result has not been confirmed.")
  | Some (Status_failed message) ->
    Some
      ( "Status not changed"
      , message
      , "The block keeps its current status. Open its Status menu to try again." )
  | Some (Copy_failed message) ->
    Some ("Copy failed", message, "Select the same menu action to try again.")
  | Some (Import_failed message) ->
    Some
      ( "Attachment not added"
      , message
      , "Your journal entry and other attachments are kept." )
  | None -> None
;;

type feed_projection_context =
  { local_day : int
  ; projection_fingerprint : Journal_calendar.projection_fingerprint
  }

type feed_refresh_cause =
  | Calendar_refresh
  | Sync_refresh

type feed_refresh =
  { generation : int64
  ; context : feed_projection_context
  ; cause : feed_refresh_cause
  ; graph_generation : Graph_service.graph_id option
  }

module Timeline_filter = Journal_timeline_filter.Timeline_filter

let initialize_filters preferences =
  match Timeline_filter.initial preferences with
  | Ok state -> state
  | Error _ -> .
;;

let initial_filters = initialize_filters Timeline_filter.empty_preferences

type modal =
  | No_modal
  | Filters_sheet
  | Capture_sheet
  | Capture_bots_sheet of int
  | Append_sheet
  | Status_sheet of string
  | Diagnostics
  | Loading_logs of int64
  | Logs of Diagnostic_log.result
  | Error_info
  | Feature_demos
  | Cache_reset_confirmation of Logseq_db_types.Graph_types.Uuid.t

type worker_error_occurrence =
  { sequence : int64
  ; error : Logseq_db_worker.Error.t
  ; request_id : Logseq_db_types.Graph_types.Uuid.t option
  ; phase : string option
  ; graph_generation : int
  ; graph_id : Logseq_db_types.Graph_types.Uuid.t option
  ; operation : string
  ; occurred_at_label : string option
  ; active : bool
  ; recovery : string
  }

type graph_error =
  | Worker_graph_error of worker_error_occurrence
  | Transport_graph_error of string
  | Calendar_startup_failure of Journal_calendar.error

type capture_failure =
  | Worker_capture_failure of worker_error_occurrence
  | Local_capture_failure of string

type sync_failure =
  | Worker_sync_failure of worker_error_occurrence
  | Non_worker_sync_failure of string

type sync_error_notice =
  { sequence : int64
  ; failure : sync_failure
  }

module Graph_drafts = Map.Make (String)
module Reference_sources = Map.Make (String)
module Local_copies = Map.Make (String)

type graph_drafts =
  { capture_draft : Journal_capture.t option
  ; append_drafts : Journal_routes.retained_drafts
  }

type capture_import_batch =
  { batch_generation : int
  ; batch_target : string
  ; batch_items : Journal_asset_import.staged list
  }

type capture_import_in_flight =
  { batch : capture_import_batch
  ; direct_asset : Logseq_db_types.Asset_import.t option
  }

type composer_owner =
  | Timeline_composer
  | Detail_composer of string * int64

type detail_copy_phase =
  | Copying
  | Copied
  | Copy_failed_detail of string

type copy_format = Subtree | Block_reference | Code

type detail_copy_feedback =
  { copy_scope : string
  ; copy_owner : int * int64
  ; copy_format : copy_format
  ; copy_phase : detail_copy_phase
  }

module Task_catalog = struct
  type t =
    { items : Logseq_db_types.Graph_types.task_status_definition Rrbvec.t
    ; definitions : Logseq_db_types.Graph_types.task_status_definition Reference_sources.t
    ; default_status : Logseq_db_types.Graph_types.Uuid.t option
    ; complete : bool
    ; error : string option
    }

  let empty : t =
    { items = Rrbvec.empty
    ; definitions = Reference_sources.empty
    ; default_status = None
    ; complete = false
    ; error = None
    }
  ;;
end

type cleanup = Discard_staged_file of Journal_asset_import.staged
type cleanup_plan = cleanup Rrbvec.t

type filter_tag_page =
  | Tag_loading
  | Tag_failed of string
  | Tag_results of Logseq_db_types.Graph_types.tag_summary Journal_worker_coordination.Worker_api.slice

type filter_tag_picker =
  { sheet_epoch : int
  ; search_epoch : int
  ; prefix : string
  ; labels : (Timeline_filter.tag_id * string) list
  ; page : filter_tag_page
  }

type capture_bot_menu =
  { generation : int64
  ; choices : (Journal_composer_view.bot_page Rrbvec.t, string) result option
  }

type state =
  { resident_states : state Graph_drafts.t
  ; graph_preview : string option
  ; resident_replacement : string option
  ; graph_preview_revision : int
  ; favorites : Journal_routes.Favorites.t
  ; favorites_media_roots : string Rrbvec.t
  ; favorites_requests : Journal_graph_request.favorites_request list
  ; routes : Journal_routes.t
  ; filter_tag_picker : filter_tag_picker
  ; filters : Timeline_filter.t
  ; filter_error : string option
  ; filters_restored : bool
  ; timeline : Journal_timeline_state.t
  ; timeline_structure_revision : int
  ; next_request_generation : int64
  ; next_local_sequence : int64
  ; calendar : Journal_calendar.t option
  ; pending_delete : pending_delete option
  ; pending_status : pending_status option
  ; direct_capture : Journal_capture.t option
  ; capture_bot_menu : capture_bot_menu option
  ; draft_graph : Graph_service.graph_id option
  ; graph_drafts : graph_drafts Graph_drafts.t
  ; asset_offline : (int * Journal_asset_policy.offline * Journal_asset_policy.offline) option
  ; uploads : Journal_uploads.t
  ; asset_settings_open : bool
  ; task_catalog : Task_catalog.t
  ; task_status_page : int
  ; reference_sources : string Reference_sources.t
  ; import_completion : (string * string option) option
  ; capture_pick_request : int
  ; capture_picker_armed : bool
  ; capture_pick_owner : composer_owner option
  ; capture_pick_source : Journal_asset_import.source
  ; capture_edit_request : Journal_asset_import.edit_request option
  ; capture_edit_sequence : int
  ; capture_imports : capture_import_batch option
  ; failed_capture_imports : capture_import_batch list
  ; capture_error : capture_failure option
  ; capture_error_owner : composer_owner option
  ; timeline_notice : timeline_notice option
  ; pending_shares : int
  ; share_error : string option
  ; detail_copy_feedback : detail_copy_feedback option
  ; write_enabled : bool
  ; graph_ready : bool
  ; feed_loaded : bool
  ; presented_feed_context : feed_projection_context option
  ; feed_refresh : feed_refresh option
  ; graph_error : graph_error option
  ; sync_error : sync_error_notice option
  ; manager_attention : string option
  ; manager : Graph_service.snapshot option
  ; account_user_id : string option
  ; graph_picker_open : bool
  ; graph_catalog : Graph_service.graph Rrbvec.t
  ; local_copies : (Graph_service.local_copy_presence, string) result Local_copies.t
  ; local_copy_check : Graph_service.local_copy_request option
  ; local_copy_deleting : Graph_service.local_copy_request option
  ; local_copy_message : (string, string) result option
  ; graph_state : Logseq_db_worker.graph_state
  ; diagnostics : Graph_service.diagnostics option
  ; admission_refresh : Admission_refresh.t
  ; bootstrap_progress : Graph_service.bootstrap_progress option
  ; next_worker_error_sequence : int64
  ; worker_errors : worker_error_occurrence list
  ; next_sync_error_sequence : int64
  ; e2ee_password : Journal_capture.t
  ; unlock : Unlock_presentation.t
  ; modal : modal
  ; confirmation_sequence : int64
  ; environment : Journal_environment.snapshot
  ; startup_presentation : Journal_startup.Presentation.t
  }

let initial_favorites ~graph_generation =
  Journal_routes.Favorites.initial { graph_generation } |> Result.get_ok
;;

let favorites_event state event =
  let { Journal_routes.Favorites.next = favorites; effects = requests } =
    Journal_routes.Favorites.step state.favorites event
  in
  let favorites_media_roots =
    if
      Journal_routes.Favorites.revision favorites
      = Journal_routes.Favorites.revision state.favorites
    then state.favorites_media_roots
    else
      Journal_routes.Favorites.items favorites
      |> Rrbvec.map (fun (item : Worker_pure_data.favorite_item) ->
        match item.target with
        | Worker_pure_data.V2_favorite_page { uuid; _ } | Worker_pure_data.V2_favorite_block { uuid; _ } ->
          Logseq_db_types.Graph_types.Uuid.to_string uuid)

  in
  if favorites == state.favorites && requests = []
  then state
  else
    { state with
      favorites
    ; favorites_media_roots
    ; favorites_requests = state.favorites_requests @ requests
    }
;;

let with_cleanup (transition : discard:(Journal_asset_import.staged -> unit) -> state)
  : state * cleanup_plan
  =
  let cleanup = ref Rrbvec.empty in
  let state = transition ~discard:(fun staged ->
    cleanup := Rrbvec.push_back !cleanup (Discard_staged_file staged)) in
  state, !cleanup
;;

let run_cleanup_instruction ?(allow_discard = fun _ -> true) = function
  | Discard_staged_file staged when allow_discard staged ->
    Journal_asset_import.discard_staged_file staged
  | Discard_staged_file _ -> ()
;;

let run_cleanup ?allow_discard cleanup =
  Rrbvec.iter (run_cleanup_instruction ?allow_discard) cleanup
;;

let finish_cleanup ?allow_discard (state, cleanup) =
  run_cleanup ?allow_discard cleanup;
  state
;;

let cleanup_files items =
  List.to_seq items |> Seq.map (fun staged -> Discard_staged_file staged) |> Rrbvec.of_seq
;;

let cleanup_batches batches =
  List.to_seq batches
  |> Seq.flat_map (fun batch -> List.to_seq batch.batch_items)
  |> Seq.map (fun staged -> Discard_staged_file staged)
  |> Rrbvec.of_seq
;;

let cancel_filters state =
  if state.modal = Filters_sheet
  then { state with modal = No_modal; filters = (Timeline_filter.step state.filters Cancel).next }
  else state
;;

let route_state routes event =
  let transition = Journal_routes.step routes event in
  assert (transition.effects = []);
  transition.next
;;

let update_route_detail ?entry_id routes detail =
  route_state routes (Update_detail { entry_id; detail })
;;

let select_destination state destination =
  let state = cancel_filters state in
  if Journal_routes.destination state.routes = destination
  then (
    if destination = Journal_routes.Journals
       && Journal_routes.route state.routes = Timeline
       && state.modal = No_modal
       && state.graph_ready
    then
      let timeline = advance_timeline state.timeline Request_top in
      if timeline == state.timeline then state else { state with timeline }
    else state)
  else
    { state with
      routes = route_state state.routes (Select_destination destination)
    ; timeline = advance_timeline state.timeline Cancel_scroll
    }
    |> fun state ->
    favorites_event state (Select (destination = Journal_routes.Favorites))
;;

let feed_day_limit = 7
let startup_boot_time = Unix.gettimeofday ()
let startup_feed_load_time = ref None
let startup_timeline_presented = ref false

let log_startup_stage ~stage ?(extra = "") () =
  let now = Unix.gettimeofday () in
  let since_boot_ms = (now -. startup_boot_time) *. 1000. in
  let since_feed_ms =
    match !startup_feed_load_time with
    | None -> ""
    | Some started -> Printf.sprintf ",\"since_feed_start_ms\":%.2f" ((now -. started) *. 1000.)
  in
  (try
     Printf.eprintf
       "journal-startup: {\"stage\":%S,\"since_boot_ms\":%.2f%s%s}\n%!"
       stage since_boot_ms since_feed_ms extra
   with Sys_error _ -> ())
;;

let initial_feed_root_limit = 30
let feed_root_limit = 30
let sync_error_card_lifetime = 5.

let root_startup_state =
  let (Ok startup_presentation) = Journal_startup.Presentation.initial () in
  { resident_states = Graph_drafts.empty
  ; graph_preview = None
  ; resident_replacement = None
  ; graph_preview_revision = 0
  ; favorites = initial_favorites ~graph_generation:(-1)
  ; favorites_media_roots = Rrbvec.empty
  ; favorites_requests = []
  ; routes = Result.get_ok (Journal_routes.initial ())
  ; filter_tag_picker = { sheet_epoch = 0; search_epoch = 0; prefix = ""; labels = []; page = Tag_loading }
  ; filters = initial_filters
  ; filter_error = None
  ; filters_restored = false
  ; timeline = initial_timeline ~today:0
  ; timeline_structure_revision = 0
  ; next_request_generation = 1L
  ; next_local_sequence = 1L
  ; calendar = None
  ; pending_delete = None
  ; pending_status = None
  ; direct_capture = None
  ; capture_bot_menu = None
  ; draft_graph = None
  ; graph_drafts = Graph_drafts.empty
  ; asset_offline = None
  ; uploads = Journal_uploads.empty
  ; asset_settings_open = false
  ; task_catalog = Task_catalog.empty
  ; task_status_page = 0
  ; reference_sources = Reference_sources.empty
  ; import_completion = None
  ; capture_pick_request = 0
  ; capture_picker_armed = false
  ; capture_pick_owner = None
  ; capture_pick_source = Journal_asset_import.Files
  ; capture_edit_request = None
  ; capture_edit_sequence = 0
  ; capture_imports = None
  ; failed_capture_imports = []
  ; capture_error = None
  ; capture_error_owner = None
  ; timeline_notice = None
  ; pending_shares = 0
  ; share_error = None
  ; detail_copy_feedback = None
  ; write_enabled = false
  ; graph_ready = false
  ; feed_loaded = false
  ; presented_feed_context = None
  ; feed_refresh = None
  ; graph_error = None
  ; sync_error = None
  ; manager_attention = None
  ; manager = None
  ; account_user_id = None
  ; graph_picker_open = false
  ; graph_catalog = Rrbvec.empty
  ; local_copies = Local_copies.empty
  ; local_copy_check = None
  ; local_copy_deleting = None
  ; local_copy_message = None
  ; graph_state = { generation = -1; graph_id = None; phase = Graph_closed; error = None }
  ; diagnostics = None
  ; admission_refresh = initial_admission_refresh
  ; bootstrap_progress = None
  ; next_worker_error_sequence = 1L
  ; worker_errors = []
  ; next_sync_error_sequence = 1L
  ; e2ee_password =
      Journal_capture.initial { session_number = 9_000_000L; source = "" }
      |> Result.get_ok
  ; unlock = Result.get_ok (Unlock_presentation.initial ())
  ; modal = No_modal
  ; confirmation_sequence = 0L
  ; environment = Journal_environment.fallback
  ; startup_presentation
  }
;;

let step_startup_presentation presentation event =
  (Journal_startup.Presentation.step presentation event).next
;;

let sync_startup_presentation state =
  let startup_presentation = step_startup_presentation state.startup_presentation
    (Observe {manager=state.manager;graph=state.graph_state;graph_ready=state.graph_ready;
      feed_loaded=state.feed_loaded;password_pending=(Unlock_presentation.pending state.unlock);
      graph_error=Option.is_some state.graph_error}) in
  if startup_presentation == state.startup_presentation then state
  else {state with startup_presentation}
;;

let current_composer_owner state =
  match state.modal with
  | Append_sheet ->
    Option.map
      (fun entry ->
         Detail_composer (entry, Journal_routes.detail_request_generation state.routes))
      (Journal_routes.active_entry_id state.routes)
  | Capture_sheet -> Some Timeline_composer
  | _ -> None
;;

let composer_capture state = function
  | Timeline_composer -> state.direct_capture
  | Detail_composer (entry_id, request_generation) ->
    Journal_routes.child_capture_at state.routes ~entry_id ~request_generation
;;

let composer_saving state = function
  | Timeline_composer ->
    Option.fold
      ~none:false
      ~some:(fun capture -> Journal_capture.phase capture = Saving)
      state.direct_capture
  | Detail_composer (entry_id, request_generation) ->
    Journal_routes.child_saving_at state.routes ~entry_id ~request_generation
;;

let map_composer_capture state owner ~f =
  match owner with
  | Timeline_composer -> { state with direct_capture = Option.map f state.direct_capture }
  | Detail_composer (entry_id, request_generation) ->
    if composer_saving state owner then state else
    match composer_capture state owner with
    | None -> state
    | Some previous ->
      let capture = f previous in
      let routes = route_state state.routes (Update_child_capture { entry_id; request_generation; capture }) in
      if routes == state.routes then state else { state with routes }
;;

let composer_error state owner =
  if Option.value state.capture_error_owner ~default:Timeline_composer = owner
  then state.capture_error
  else None
;;

let set_composer_error state owner error =
  match error with
  | Some _ -> { state with capture_error = error; capture_error_owner = Some owner }
  | None when state.capture_error = None && state.capture_error_owner = None -> state
  | None when Option.value state.capture_error_owner ~default:Timeline_composer = owner ->
    { state with capture_error = None; capture_error_owner = None }
  | None -> state
;;

let finish_detail_route_update state ~was_editing routes =
  let completed_active =
    was_editing
    && Option.bind (Journal_routes.detail routes) Journal_detail.child_capture = None
  in
  let state =
    match state.capture_error_owner with
    | Some (Detail_composer _ as owner)
      when composer_capture state owner <> None
           && composer_capture { state with routes } owner = None ->
      set_composer_error state owner None
    | _ -> state
  in
  { state with
    routes
  ; modal =
      (if state.modal = Append_sheet && completed_active then No_modal else state.modal)
  }
;;

let discard_import_batches ~discard batches =
  List.iter
    (fun batch -> List.iter discard batch.batch_items)
    batches
;;

let retain_import_failure ~discard state batch =
  if batch.batch_generation <> state.graph_state.generation
  then (
    discard_import_batches ~discard [ batch ];
    state)
  else { state with failed_capture_imports = state.failed_capture_imports @ [ batch ] }
;;

let picker_owner state = Option.value state.capture_pick_owner ~default:Timeline_composer

(* Pending staged files remain owned by every retained draft and in-flight or
   failed import batch, not only by the active composer. Stale edit cleanup
   must never unlink bytes another draft still references. *)
let rec state_owns_staged_path (state : state) path =
  let owns staged = String.equal path (Journal_asset_import.staged_path staged) in
  let owns_capture capture =
    List.exists owns (Journal_capture.pending_attachments capture)
  in
  let owns_batch batch = List.exists owns batch.batch_items in
  let owns_draft draft =
    Option.fold ~none:false ~some:owns_capture draft.capture_draft
    || List.exists owns (Journal_routes.retained_attachments draft.append_drafts)
  in
  Option.fold ~none:false ~some:owns_capture state.direct_capture
  || List.exists owns (Journal_routes.pending_attachments state.routes)
  || List.exists owns_batch state.failed_capture_imports
  || Option.fold ~none:false ~some:owns_batch state.capture_imports
  || Graph_drafts.fold (fun _ draft found -> found || owns_draft draft) state.graph_drafts false
  || Graph_drafts.fold
       (fun _ resident found -> found || state_owns_staged_path resident path)
       state.resident_states false

let find_editable_pending capture token =
  List.find_opt
    (fun staged ->
       String.equal (Journal_asset_import.staged_token staged) token
       && Journal_asset_import.staged_editable_image staged)
    (Journal_capture.pending_attachments capture)
;;

(* Single owner for the command/host eligibility rule that is stronger than the
   pure reducer guard: live iOS Capture surface, write access, no delete/status
   or save in flight, unlocked editing phase, and an editable staged target. *)
let capture_edit_ready state capture =
  state.environment.platform = "ios"
  && state.modal = Capture_sheet
  && state.write_enabled
  && Option.is_none state.pending_delete
  && Option.is_none state.pending_status
  && not (composer_saving state Timeline_composer)
  && not (Journal_capture.retry_identity_locked capture)
  && Journal_capture.phase capture = Journal_capture.Editing
;;

let capture_edit_target state token =
  match state.direct_capture with
  | Some capture when capture_edit_ready state capture ->
    find_editable_pending capture token
  | Some _ | None -> None
;;

let active_capture_edit_request state =
  match state.capture_edit_request with
  | Some request ->
    (match capture_edit_target state request.token with
     | Some staged when String.equal (Journal_asset_import.staged_path staged) request.path ->
       Some request
     | Some _ | None -> None)
  | None -> None
;;

let feed_projection_context (calendar : Journal_calendar.t) =
  { local_day = Journal_calendar.local_day calendar
  ; projection_fingerprint = Journal_calendar.projection_fingerprint calendar
  }
;;

let equal_feed_projection_context left right =
  left.local_day = right.local_day
  && Journal_calendar.equal_projection_fingerprint
       left.projection_fingerprint
       right.projection_fingerprint
;;

let integrity_attention (occurrence : worker_error_occurrence) =
  match Logseq_db_worker.Error.code occurrence.error with
  | Corrupt_storage | Ambiguous_sync_state -> true
  | _ -> false
;;

let error_info_available state =
  List.exists (fun (e : worker_error_occurrence) -> e.active
    && e.graph_generation = state.graph_state.generation
    && e.graph_id = state.graph_state.graph_id) state.worker_errors
  || Option.is_some state.manager_attention
  || Option.is_some (operation_failure state.timeline_notice)
;;

let show_sync_error state failure =
  { state with
    sync_error = Some { sequence = state.next_sync_error_sequence; failure }
  ; next_sync_error_sequence = Int64.succ state.next_sync_error_sequence
  }
;;

let current_graph_generation state =
  Option.map
    (fun (manager : Graph_service.snapshot) -> manager.selected_graph)
    state.manager
  |> Option.join
;;

let local_deletion_active state =
  Option.fold
    ~none:false
    ~some:(fun snapshot -> Option.is_some snapshot.Graph_service.local_deletion)
    state.manager
;;

let track_capture_session state =
  match state.direct_capture with
  | None -> state
  | Some capture ->
    let next =
      ID.Text_input.Session_id.to_int64 (Journal_capture.session_id capture) |> Int64.succ
    in
    if Int64.compare next state.next_local_sequence <= 0
    then state
    else { state with next_local_sequence = next }
;;

let clear_graph_surface ~discard ?(discard_capture = true) state =
  discard_import_batches ~discard state.failed_capture_imports;
  if discard_capture
  then
    List.iter
      discard
      (Journal_routes.pending_attachments state.routes);
  (match state.direct_capture with
   | Some capture when discard_capture ->
     List.iter
       discard
       (Journal_capture.pending_attachments capture)
   | None | Some _ -> ());
  { state with
    capture_picker_armed = false
  ; capture_pick_owner = None
  ; capture_edit_request = None
  ; capture_pick_request =
      (state.capture_pick_request
       +
       if Option.is_some state.direct_capture || Option.is_some state.draft_graph
       then 1
       else 0)
  ; favorites =
      initial_favorites ~graph_generation:state.graph_state.generation
  ; favorites_media_roots = Rrbvec.empty
  ; favorites_requests = []
  ; routes = Result.get_ok (Journal_routes.initial ())
  ; filter_tag_picker = { sheet_epoch = 0; search_epoch = 0; prefix = ""; labels = []; page = Tag_loading }
  ; filters = initial_filters
  ; filter_error = None
  ; filters_restored = false
  ; timeline = initial_timeline ~today:0
  ; feed_loaded = false
  ; task_catalog = Task_catalog.empty
  ; task_status_page = 0
  ; reference_sources = Reference_sources.empty
  ; direct_capture = None
  ; capture_bot_menu = None
  ; pending_delete = None
  ; pending_status = None
  ; capture_error = None
  ; capture_error_owner = None
  ; failed_capture_imports = []
  ; timeline_notice = None
  ; write_enabled = false
  ; graph_ready = false
  ; feed_refresh = None
  ; presented_feed_context = None
  ; admission_refresh = initial_admission_refresh
  ; next_request_generation = Int64.succ state.next_request_generation
  ; next_local_sequence = Int64.succ state.next_local_sequence
  ; modal = No_modal
  }
;;

let rec clear_account_drafts ~discard state =
  Graph_drafts.iter (fun _ saved->ignore(clear_account_drafts ~discard saved)) state.resident_states;
  Graph_drafts.iter
    (fun _ draft ->
       Option.iter
         (fun capture ->
            List.iter
              discard
              (Journal_capture.pending_attachments capture))
         draft.capture_draft;
       List.iter
         discard
         (Journal_routes.retained_attachments draft.append_drafts))
    state.graph_drafts;
  { (clear_graph_surface ~discard state) with
    draft_graph = None
  ; graph_drafts = Graph_drafts.empty
  ; resident_states = Graph_drafts.empty
  ; worker_errors = []
  ; manager_attention = None
  ; sync_error = None
  }
;;

let capture_has_draft capture =
  Journal_capture.source capture <> ""
  || Option.is_some (Journal_capture.bot_page capture)
  || Option.is_some (Journal_capture.shared_draft capture)
  || Journal_capture.pending_attachments capture <> []
  || Journal_capture.retry_identity_locked capture
;;

let interrupted_capture capture =
  match Journal_capture.phase capture with
  | Saving ->
    let message = "Graph closed. Your original save is retained." in
    (Journal_capture.step capture (Fail message)).next
  | Editing | Failed _ -> capture
;;

let interrupted_graph_draft state =
  { capture_draft = Option.map interrupted_capture state.direct_capture
  ; append_drafts = Journal_routes.retain_drafts ~interrupted:true state.routes
  }
;;

let retire_resident_graph_drafts state graph_id keep_key =
  let resident_states, latest =
    Graph_drafts.fold (fun key saved (kept, latest) ->
      if key <> keep_key && saved.draft_graph = Some graph_id then
        kept,
        (match latest with
         | Some previous when previous.graph_state.generation >= saved.graph_state.generation ->
           latest
         | _ -> Some saved)
      else Graph_drafts.add key saved kept, latest)
      state.resident_states (Graph_drafts.empty, None) in
  match latest with
  | None -> state
  | Some saved ->
    let graph_key = Logseq_db_types.Graph_types.Uuid.to_string graph_id in
    { state with
      resident_states
    ; graph_drafts =
        Graph_drafts.add graph_key (interrupted_graph_draft saved) state.graph_drafts
    }
;;

let switch_draft_graph ~discard state graph_id =
  let graph_drafts =
    match state.draft_graph with
    | None -> state.graph_drafts
    | Some id ->
      let capture_draft =
        Option.map
          (fun capture ->
             match Journal_capture.phase capture with
             | Saving ->
               let message = "Save was interrupted. Your original attempt is retained." in
               (Journal_capture.step capture (Fail message)).next
             | Editing | Failed _ -> capture)
          state.direct_capture
      in
      Graph_drafts.add
        (Logseq_db_types.Graph_types.Uuid.to_string id)
        { capture_draft
        ; append_drafts = Journal_routes.retain_drafts ~interrupted:true state.routes
        }
        state.graph_drafts
  in
  let state =
    clear_graph_surface ~discard ~discard_capture:(Option.is_none state.draft_graph) state
  in
  let retained =
    Option.bind graph_id (fun id ->
      Graph_drafts.find_opt (Logseq_db_types.Graph_types.Uuid.to_string id) graph_drafts)
  in
  let graph_drafts =
    match graph_id with
    | None -> graph_drafts
    | Some id ->
      Graph_drafts.remove (Logseq_db_types.Graph_types.Uuid.to_string id) graph_drafts
  in
  let direct_capture, routes =
    match retained with
    | None -> None, state.routes
    | Some retained ->
      ( Option.map
          (fun capture ->
             (Journal_capture.step capture (Rebind state.next_local_sequence)).next)
          retained.capture_draft
      , route_state state.routes (Restore_drafts retained.append_drafts) )
  in
  { state with draft_graph = graph_id; graph_drafts; direct_capture; routes }
  |> track_capture_session
;;

let local_deletion_available state =
  match state.manager with
  | Some snapshot ->
    snapshot.local_deletion = None
    && snapshot.selected_graph <> None
    && (Journal_startup.derive ~snapshot ~graph:state.graph_state).phase = Ready
    && snapshot.startup.failure = None
  | None -> false
;;

let apply_manager_state ~discard state (manager_state : Graph_service.state) =
  let snapshot = manager_state.snapshot in
  let graph_catalog = match state.manager with
    | Some previous when previous.catalog == snapshot.catalog -> state.graph_catalog
    | _ -> Rrbvec.of_list snapshot.catalog in
  let owner_changed = match state.manager with
    | Some previous ->
      previous.startup.account_generation <> snapshot.startup.account_generation
      || previous.startup.graph_generation <> snapshot.startup.graph_generation
    | None -> true in
  let state =
    if owner_changed && Option.is_some state.manager
    then {state with worker_errors=[]; sync_error=None; manager_attention=None}
    else state
  in
  let state =
    match state.manager with
    | Some previous
      when previous.startup.account_generation <> snapshot.startup.account_generation ->
      { (clear_account_drafts ~discard state) with
        local_copies = Local_copies.empty; local_copy_check = None
      ; local_copy_deleting = None; local_copy_message = None }
    | None | Some _ -> state
  in
  let state =
    if owner_changed then (
      let forget graph_id copies = Option.fold ~none:copies
        ~some:(fun id -> Local_copies.remove (Logseq_db_types.Graph_types.Uuid.to_string id) copies) graph_id in
      let copies = forget (Option.bind state.manager (fun manager -> manager.selected_graph)) state.local_copies in
      { state with local_copies = forget snapshot.selected_graph copies })
    else state
  in
  let previous_attention_message = state.manager_attention in
  let previous_attention = Option.bind state.manager (fun manager -> manager.last_error_attention) in
  let previous_sync_error =
    Option.bind state.manager (fun manager -> manager.last_error)
  in
  let graph_context_changed =
    match state.manager with
    | None -> Option.is_some snapshot.selected_graph
    | Some previous ->
      not
        (Option.equal
           Logseq_db_types.Graph_types.Uuid.equal
           previous.selected_graph
           snapshot.selected_graph)
  in
  let state =
    if graph_context_changed
    then switch_draft_graph ~discard state snapshot.selected_graph
    else state
  in
  let was_awaiting_password =
    match state.manager with
    | Some { startup = { awaiting_e2ee_password = true; _ }; _ } -> true
    | None | Some _ -> false
  in
  let is_awaiting_password = snapshot.startup.awaiting_e2ee_password in
  let e2ee_password, next_local_sequence =
    if is_awaiting_password = was_awaiting_password
       && not (owner_changed || graph_context_changed)
    then state.e2ee_password, state.next_local_sequence
    else
      ( Journal_capture.initial { session_number = state.next_local_sequence; source = "" }
        |> Result.get_ok
      , Int64.succ state.next_local_sequence )
  in
  let modal =
    match state.modal, snapshot.selected_graph with
    | ( Filters_sheet
      | Status_sheet _
      | Capture_sheet
      | Capture_bots_sheet _
      | Append_sheet
      | Feature_demos )
      , _
      when graph_context_changed ->
      No_modal
    | Cache_reset_confirmation _, _ when not owner_changed -> state.modal
    | ( ( No_modal
        | Filters_sheet
        | Capture_sheet
        | Capture_bots_sheet _
        | Append_sheet
        | Status_sheet _
        | Diagnostics
        | Loading_logs _
        | Logs _
        | Feature_demos
        | Error_info )
      , _ ) -> state.modal
    | Cache_reset_confirmation _, (None | Some _) -> No_modal
  in
  let state =
    { state with
      manager = Some snapshot
    ; graph_catalog
    ; graph_picker_open = state.graph_picker_open && not owner_changed
    ; diagnostics = Some manager_state.diagnostics
    ; e2ee_password
    ; unlock =
        (Unlock_presentation.step state.unlock
           (Manager_updated (unlock_scope snapshot, snapshot.unlock))).next
    ; next_local_sequence
    ; modal
    ; manager_attention =
        (let retained = if owner_changed || graph_context_changed then None else state.manager_attention in
         match snapshot.last_error, snapshot.last_error_attention, snapshot.sync_phase with
         | Some _, Some Graph_service.Transient_connection, _ -> retained
         | Some message, (None | Some Requires_attention), _ -> Some message
         | None, _, Current -> None
         | None, _, _ -> retained)
    ; graph_ready = state.graph_ready && not graph_context_changed
    ; graph_error = state.graph_error
    }
  in
  match snapshot.last_error with
  | Some _ when snapshot.last_error_attention = Some Graph_service.Transient_connection -> state
  | Some message when previous_sync_error <> Some message || previous_attention <> snapshot.last_error_attention ->
    show_sync_error state (Non_worker_sync_failure message)
  | None when snapshot.sync_phase = Graph_service.Current ->
    (match state.sync_error with
     | Some { failure = Non_worker_sync_failure message; _ } when Some message = previous_sync_error || Some message = previous_attention_message ->
       { state with sync_error = None }
     | _ -> state)
  | None | Some _ -> state
;;

let worker_request generation = function
  | Journal_timeline_state.Feed { cursor = None } ->
    Journal_graph_request.Load_feed
      { cursor = None; root_limit = initial_feed_root_limit; day_limit = feed_day_limit
      ; request_generation = generation }
  | Journal_timeline_state.Feed { cursor = Some _ as cursor } ->
    Journal_graph_request.Load_feed
      { cursor; root_limit = feed_root_limit; day_limit = feed_day_limit
      ; request_generation = generation }
  | Day { day; page_id; after } ->
    Journal_graph_request.Load_day_blocks
      { day; page_id; after; limit = feed_root_limit; request_generation = generation }
;;

let block_in_timeline timeline block_id =
  Journal_timeline_state.find_block timeline ~block_id
;;

let open_detail_state state detail request_generation =
  let routes =
    route_state state.routes (Detail_loaded (request_generation, detail))
  in
  if routes == state.routes then state else
    let accepted=Lui_navigation.Path.entries(Journal_routes.path routes) |> List.to_seq
      |> Seq.find_map(fun (entry:Journal_routes.detail_route Lui_navigation.entry)->
        let before=Option.bind(Journal_routes.at_entry state.routes ~entry_id:entry.id)Journal_routes.detail in
        let after=Option.bind(Journal_routes.at_entry routes ~entry_id:entry.id)Journal_routes.detail in
        if Option.equal(==)before after then None
        else Option.map Journal_detail.root after) in
    let timeline=match accepted with
      | Some root when Journal_model.id root<>Journal_model.page_id root
          && Journal_model.journal_day_opt root<>None->advance_timeline state.timeline (Replace_block root)
      | _->state.timeline in
    {state with routes;timeline}
;;

let capture_failure_message = function
  | Worker_capture_failure occurrence -> Logseq_db_worker.Error.message occurrence.error
  | Local_capture_failure message -> message
;;

let commit_deleted ~discard state block_id =
  let { Journal_routes.next = routes; effects } =
    Journal_routes.step state.routes (Commit_delete block_id)
  in
  List.iter
    (function
      | Journal_routes.Discard_staged_attachment file -> discard file
      | Send_graph_request _ -> assert false)
    effects;
  favorites_event
    { state with
      routes
    ; timeline = advance_timeline state.timeline (Remove_block { block_id })
    }
    (Hide_target block_id)
;;

let terminal_graph_state state graph_error =
  { state with
    routes = route_state state.routes Graph_unavailable
  ; write_enabled = false
  ; graph_ready = false
  ; feed_loaded = true
  ; feed_refresh = None
  ; pending_delete = None
  ; pending_status = None
  ; timeline_notice = None
  ; graph_error = Some graph_error
  }
;;

let newest_first_worker_errors state = state.worker_errors

let latest_worker_error state =
  match state.worker_errors with
  | occurrence :: _ -> occurrence
  | [] -> invalid_arg "worker error ledger is empty"
;;

let graph_error_message = function
  | Worker_graph_error occurrence -> Logseq_db_worker.Error.message occurrence.error
  | Transport_graph_error message -> message
  | Calendar_startup_failure error -> Journal_calendar.error_message error
;;

let sync_failure_message = function
  | Worker_sync_failure occurrence -> Logseq_db_worker.Error.message occurrence.error
  | Non_worker_sync_failure message -> message
;;

let record_worker_error state ~operation ?request_id ?phase
    ?(recovery = "Reopen Journal if the problem persists.") error =
  let occurrence =
    { sequence = state.next_worker_error_sequence
    ; error
    ; request_id
    ; phase
    ; graph_generation = state.graph_state.generation
    ; graph_id = state.graph_state.graph_id
    ; operation
    ; occurred_at_label =
        Option.map
          (fun calendar ->
             Printf.sprintf
               "%04d-%02d-%02d %02d:%02d"
               (Journal_calendar.local_day calendar / 10_000)
               (Journal_calendar.local_day calendar / 100 mod 100)
               (Journal_calendar.local_day calendar mod 100)
               (Journal_calendar.local_minute_of_day calendar / 60)
               (Journal_calendar.local_minute_of_day calendar mod 60))
          state.calendar
    ; active = true
    ; recovery
    }
  in
  { state with
    next_worker_error_sequence = Int64.succ state.next_worker_error_sequence
  ; worker_errors = (let all = occurrence :: state.worker_errors in
         let critical, other = List.partition (fun e -> e.active && integrity_attention e) all in
         (critical @ other |> List.to_seq |> Seq.take 32 |> List.of_seq)
         |> List.sort (fun (a : worker_error_occurrence) b -> Int64.compare b.sequence a.sequence))
  }
;;

let record_runtime_worker_failure
      state
      (worker_failure : Journal_graph_runtime.worker_failure)
  =
  record_worker_error
    state
    ~operation:worker_failure.operation
    ~request_id:worker_failure.request_id
    worker_failure.error
;;

let failure_source_message = function
  | Journal_graph_runtime.Worker_failure worker_failure ->
    Logseq_db_worker.Error.message worker_failure.error
  | Projection_failure message -> message
;;

let record_failure_source state = function
  | Journal_graph_runtime.Worker_failure worker_failure ->
    record_runtime_worker_failure state worker_failure
  | Projection_failure source ->
    let diagnostic = Logseq_db_types.Failure_diagnostic.of_source
        ~operation:"projectGraph" ~reason:"invalidContent" source in
    let error = Logseq_db_worker.Error.create ~code:Unsupported_semantics
        ~message:(Logseq_db_types.Failure_diagnostic.message diagnostic) ~details:[]
      |> Result.get_ok in
    record_worker_error state ~operation:"projectGraph" ~phase:"presentation" error
;;

let resolve_worker_errors state =
  { state with
    worker_errors =
      List.map (fun occurrence ->
        if integrity_attention occurrence then occurrence else { occurrence with active = false }) state.worker_errors
  }
;;

let service_error ~operation message =
  let origin =
    Logseq_db_worker.Error.create_cause_or_fallback
      ~component:Logseq_db_worker.Error.Worker_service
      ~operation
      ~code:(Some "serviceFailure")
      ~message
      ~fallback_message:"Worker service reported a display-unsafe failure."
  in
  Logseq_db_worker.Error.create_with_origin
    ~code:Logseq_db_worker.Error.Closed_session
    ~message:"The Logseq DB worker service is unavailable."
    ~details:[]
    ~origin
  |> Result.get_ok
;;

let report_ui_error ?(code = Logseq_db_worker.Error.Invalid_request) ?(message = "The operation could not finish. Reopen Journal if the problem persists.")
    ?recovery state ~operation ~phase =
  let latest = List.find_opt (fun (e:worker_error_occurrence) ->
    e.active && e.operation=operation && e.phase=Some phase
    && e.graph_generation=state.graph_state.generation) state.worker_errors in
  if Option.fold ~none:false ~some:(fun e ->
       Logseq_db_worker.Error.code e.error = code
       && String.equal (Logseq_db_worker.Error.message e.error) message) latest
  then state
  else record_worker_error state ~operation ~phase ?recovery
      (Logseq_db_worker.Error.create ~code ~message ~details:[] |> Result.get_ok)
;;

let report_decode_error state ~operation source =
  let diagnostic = Logseq_db_types.Failure_diagnostic.of_source
      ~operation ~reason:"parseFailed" source in
  report_ui_error state ~operation ~phase:"native"
    ~message:(Logseq_db_types.Failure_diagnostic.message diagnostic)
;;

let report_view_decode_error state source =
  match Logseq_db_types.Failure_diagnostic.decode source with
  | Some diagnostic -> report_decode_error state
      ~operation:(Logseq_db_types.Failure_diagnostic.operation diagnostic) source
  | None -> report_decode_error state ~operation:"decodeExtensionEvent"
      "Native event shape is invalid"
;;

let report_unknown_outcome state ~operation ~message =
  let module D=Logseq_db_types.Failure_diagnostic in
  let module E=Logseq_db_worker.Error in
  match D.decode message with
  | None -> report_ui_error state ~operation ~phase:"confirmation" ~message
      ~recovery:"The original submission and attachments are retained."
  | Some detail ->
    let summary="The save could not be confirmed. " ^ D.message detail in
    let origin=E.create_cause_or_fallback ~component:Storage
      ~operation:(D.operation detail) ~code:(Some(D.source_class detail))
      ~message:(D.message detail) ~fallback_message:"The local mutation outcome is unknown." in
    let error=E.create_with_origin ~code:Storage_busy ~message:summary
      ~details:[E.{name=D.detail_name;value=Detail_string(D.encode detail)}] ~origin
      |> Result.get_ok in
    record_worker_error state ~operation ~phase:"confirmation"
      ~recovery:"The original submission and attachments are retained." error
;;

let graph_lifecycle_owns_publication error =
  let trace = Logseq_db_worker.Error.trace error in
  not (String.equal trace.origin.operation "terminalStorageFailure")
;;

let fail_feed_transport state message =
  if state.feed_loaded
  then
    show_sync_error { state with feed_refresh = None } (Non_worker_sync_failure message)
  else terminal_graph_state state (Transport_graph_error message)
;;

let presentation_for_day _state day =
  Journal_calendar.present_journal_day day |> Result.to_option
;;

let report_app_feed ?request_generation ?feed ?complete ?row_revision ~stage ~reason before after =
  try
    let uuid value = match Logseq_db_types.Graph_types.Uuid.of_string value with
      | Ok u -> `String (Logseq_db_types.Graph_types.Uuid.to_string u)
      | Error _ -> `String "invalid" in
    let roots timeline = Journal_timeline_state.fold_slots
      (fun (count, sample) -> function
        | Journal_timeline_state.Top_level e ->
          count + 1, (if count < 16 then uuid (Journal_model.id e.block) :: sample else sample)
        | _ -> count, sample) (0, []) timeline in
    let count, sample = roots after.timeline in
    let incoming = Option.fold ~none:[] ~some:(fun (f : Journal_graph_projection.feed) ->
      List.concat_map (fun (d : Journal_graph_projection.day_feed) ->
        List.map (fun (e : Journal_graph_projection.timeline_entry) -> e.block) d.entries) f.days) feed in
    let pending = match Journal_timeline_state.pending_request before.timeline with
      | None -> `Null
      | Some (g, _) -> `String (Int64.to_string g) in
    let fields =
      [ "stage", `String stage; "reason", `String reason
      ; "graph", Option.fold ~none:`Null ~some:(fun u -> `String (Logseq_db_types.Graph_types.Uuid.to_string u)) after.graph_state.graph_id
      ; "selectedGraph", Option.fold ~none:`Null ~some:(fun u -> `String (Logseq_db_types.Graph_types.Uuid.to_string u)) (current_graph_generation after)
      ; "graphGeneration", Option.fold ~none:`Null ~some:(fun (m : Graph_service.snapshot) -> `Int m.startup.graph_generation) after.manager
      ; "accountGeneration", Option.fold ~none:`Null ~some:(fun (m : Graph_service.snapshot) -> `Int m.startup.account_generation) after.manager
      ; "workerGraphGeneration", `Int after.graph_state.generation
      ; "requestGeneration", Option.fold ~none:`Null ~some:(fun g -> `String (Int64.to_string g)) request_generation
      ; "pendingGeneration", pending
      ; "refreshGeneration", Option.fold ~none:`Null ~some:(fun (r : feed_refresh) -> `String (Int64.to_string r.generation)) before.feed_refresh
      ; "refreshGraph", Option.fold ~none:`Null
          ~some:(fun u -> `String (Logseq_db_types.Graph_types.Uuid.to_string u))
          (Option.bind before.feed_refresh (fun (r : feed_refresh) -> r.graph_generation))
      ; "refreshGraphMatches", Option.fold ~none:`Null
          ~some:(fun (r : feed_refresh) -> `Bool (r.graph_generation = current_graph_generation before)) before.feed_refresh
      ; "refreshContextMatches", (match before.feed_refresh, before.calendar with
          | Some r, Some c -> `Bool (equal_feed_projection_context r.context (feed_projection_context c))
          | _ -> `Null)
      ; "graphReady", `Bool before.graph_ready
      ; "calendarAvailable", `Bool (Option.is_some before.calendar)
      ; "day", Option.fold ~none:`Null ~some:(fun c -> `Int (Journal_calendar.local_day c)) after.calendar
      ; "slotCount", `Int (Journal_timeline_state.retained_slot_count after.timeline)
      ; "rootCount", `Int count; "roots", `List (List.rev sample)
      ; "incomingRootCount", `Int (List.length incoming)
      ; "incomingRoots", `List (List.take 16 incoming |> List.map (fun b -> uuid (Journal_model.id b)))
      ; "timelineChanged", `Bool (before.timeline != after.timeline)
      ; "truncated", `Bool (count > 16 || List.length incoming > 16)
      ] @ Option.fold ~none:[] ~some:(fun v -> ["complete", `Bool v]) complete
        @ Option.fold ~none:[] ~some:(fun v -> ["rowRevision", `Int v]) row_revision in
    let text = Yojson.Safe.to_string (`Assoc fields) in
    if String.length text <= 8192 then (output_string stderr ("journal-timeline: " ^ text ^ "\n"); flush stderr)
  with _ -> ()
;;

let report_app_response before after (response : Journal_graph_runtime.response) =
  try
    match response.payload with
    | Feed_refresh_started {request_generation} ->
      let reason = match before.calendar, before.feed_refresh with
        | _, Some r when r.generation > request_generation -> "discard-older-refresh"
        | Some _, _ when before.graph_ready -> "accept-refresh"
        | _ -> "discard-not-ready" in
      report_app_feed ~request_generation ~stage:"app-feed-start" ~reason before after
    | Feed_loaded {request_generation; feed; complete} ->
      let reason =
        if before.timeline != after.timeline then "accept-feed"
        else match before.feed_refresh with
        | Some r when r.generation = request_generation -> "discard-refresh-context"
        | _ -> (match Journal_timeline_state.pending_request before.timeline with
          | Some (g, Feed _) when g <> request_generation -> "discard-request-generation"
          | Some (_, Day _) -> "discard-pending-day"
          | None -> "discard-no-pending"
          | Some (_, Feed _) -> "no-timeline-change") in
      report_app_feed ~request_generation ~feed ~complete ~stage:"app-feed-result" ~reason before after
    | _ -> ()
  with _ -> ()
;;

let back_state state =
  let detail_root = Option.map Journal_detail.root (Journal_routes.detail state.routes) in
  let routes = route_state state.routes Back in
  let timeline =
    match detail_root, Journal_routes.route routes with
    | Some root, Journal_routes.Timeline when Journal_model.journal_day_opt root <> None
      -> advance_timeline state.timeline (Replace_block root)
    | _ -> state.timeline
  in
  { state with routes; timeline }
;;

let coordinated_error_message = Journal_worker_coordination_host.error_message
;;
let automatic_retry_message = "Save not confirmed. Retrying automatically."
let paused_retry_message = "Save not confirmed. Automatic retries stopped. Choose Retry."
let unscheduled_retry_message = "Save not confirmed. Automatic retries are not scheduled. Choose Retry."
let resuming_retry_message = "Save not confirmed. Resuming the original attempt."
let confirmation_feedback_message status =
  match status with
  | Some (Journal_graph_mutation_confirmation.Pure_insertion.Scheduled _) ->
    automatic_retry_message
  | Some (Journal_graph_mutation_confirmation.Pure_insertion.Paused _) ->
    paused_retry_message
  | Some Journal_graph_mutation_confirmation.Pure_insertion.Idle | None ->
    unscheduled_retry_message
;;
let resolve_waiting_response ~recovery_status (response : Journal_graph_runtime.response) =
  match response.payload, recovery_status with
  | Child_waiting _,
    (Some (Journal_graph_mutation_confirmation.Pure_insertion.Scheduled _)) ->
    response
  | Child_waiting { command; _ }, status ->
    { Journal_graph_runtime.payload =
        Child_failed
          { mutation_id = command.mutation_id
          ; block_id = command.block_id
          ; failure = Projection_failure (confirmation_feedback_message status)
          }
    }
  | Capture_waiting _,
    (Some (Journal_graph_mutation_confirmation.Pure_insertion.Scheduled _)) ->
    response
  | Capture_waiting { command; _ }, status ->
    { Journal_graph_runtime.payload =
        Mutation_failed
          { kind = Capture_mutation
          ; mutation_id = command.mutation_id
          ; block_id = command.block_id
          ; failure = Projection_failure (confirmation_feedback_message status)
          }
    }
  | _ -> response
;;
let asset_operation (import : Logseq_db_types.Asset_import.t) =
  Logseq_db_types.Graph_types.Uuid.to_string import.operation
;;

let asset_preflight_error capture =
  if Journal_capture.asset_only capture then
    match Journal_capture.pending_attachments capture with
    | [ staged ] ->
      (match Journal_asset_import.staged_preflight staged with
       | Error message -> Some message
       | Ok () -> None)
    | [] | _ :: _ :: _ -> None
  else None
;;

let fail_asset_operation state ~definitive operation message =
  let direct_capture, direct_changed =
    match state.direct_capture with
    | None -> None, false
    | Some capture ->
      let next =
        (Journal_capture.step capture
           (Asset_failed { operation; message; definitive })).next
      in
      Some next, not (next == capture)
  in
  let routes =
    route_state state.routes (Asset_failed { operation; message; definitive })
  in
  { state with
    direct_capture
  ; routes
  ; capture_error =
      (if direct_changed
       then Some (Local_capture_failure message)
       else state.capture_error)
  ; capture_error_owner =
      (if direct_changed
       then Some Timeline_composer
       else state.capture_error_owner)
  }
;;

let finish_timeline_asset_capture state =
  match state.direct_capture with
  | None -> state
  | Some capture ->
    (match Journal_capture.asset_import capture with
     | None -> state
     | Some _ ->
       let next_capture = Journal_capture.finish_submission capture in
       let clear_error =
         Option.value state.capture_error_owner ~default:Timeline_composer
         = Timeline_composer
       in
       { state with
         direct_capture = next_capture
       ; capture_error = (if clear_error then None else state.capture_error)
       ; capture_error_owner =
           (if clear_error then None else state.capture_error_owner)
       ; modal =
           (if
              next_capture = None
              && (match state.modal with
                  | Capture_sheet | Capture_bots_sheet _ -> true
                  | _ -> false)
            then No_modal
            else state.modal)
       })
;;

let apply_child_composer_response routes (response : Journal_graph_runtime.response) =
  match response.payload with
  | Child_waiting { command; _ } ->
    route_state routes
      (Await_child_confirmation
         { block_id = command.block_id; message = automatic_retry_message })
  | Child_failed { block_id; failure; _ } ->
    route_state routes (Child_failed { block_id; message = failure_source_message failure })
  | _ -> routes
;;
let automatic_recovery_allowed chain =
  match Journal_graph_mutation_confirmation.Pure_insertion.recovery_status chain with
  | Journal_graph_mutation_confirmation.Pure_insertion.Paused _ -> false
  | Journal_graph_mutation_confirmation.Pure_insertion.Idle
  | Journal_graph_mutation_confirmation.Pure_insertion.Scheduled _ -> true
;;
let resumable_capture ~runtime capture =
  match
    Journal_capture.phase capture,
    Journal_capture.pending_command capture,
    Journal_capture.retained_chain capture
  with
  | Failed _, Some command, Some chain
    when automatic_recovery_allowed chain
         && Journal_graph_runtime.capture_chain runtime ~command = None ->
    Some command
  | Editing, _, _ | Saving, _, _ | Failed _, _, _ -> None
;;
let resumable_children ~runtime routes =
  let module Mutations = Set.Make (String) in
  let active =
    Rrbvec.fold_left
      (fun names ((command : Journal_graph_projection.create_child), _) ->
         Mutations.add command.mutation_id names)
      Mutations.empty
      (Journal_graph_runtime.retained_child_chains runtime)
  in
  Journal_routes.pending_child_submissions routes
  |> Rrbvec.filter (fun ((command : Journal_graph_projection.create_child), chain) ->
       automatic_recovery_allowed chain
       && not (Mutations.mem command.mutation_id active))
;;
let report_coordination_error state ~operation ~phase ?recovery error =
  let error=Journal_worker_coordination_host.diagnostic_error error in
  let latest=List.find_opt(fun (entry:worker_error_occurrence)->
    entry.active && entry.operation=operation && entry.phase=Some phase
    && entry.graph_generation=state.graph_state.generation)state.worker_errors in
  if Option.exists(fun entry->entry.error=error)latest then state
  else record_worker_error state ~operation ~phase ?recovery error
;;
let owns_capture state command =
  Option.bind state.direct_capture Journal_capture.pending_command=Some command
;;
let rec apply_worker_response ?(settling=false) ~discard ~record_feed_loaded state
    (response : Journal_graph_runtime.response) =
  match response.payload with
  | Capture_projection_ready{command;result;failure;_} ->
    if not(owns_capture state command) then state else
    let timeline=match result with
      | Block_captured{timeline_entry_update=Some entry;_}->
        advance_timeline state.timeline (Prepend_timeline_entry entry)
      | _->state.timeline in
    let state=Option.fold ~none:state ~some:(report_coordination_error state
      ~operation:"appendJournal" ~phase:"presentation") failure in
    let message=Option.map coordinated_error_message failure in
    let direct_capture =
      Option.map (fun capture -> (Journal_capture.step capture Lock_for_retry).next) state.direct_capture
    in
    {state with timeline;direct_capture;
      capture_error=Option.map(fun message->Local_capture_failure message)message;
      capture_error_owner=Option.map(fun _->Timeline_composer)message}
  | Capture_not_admitted{command;message}->
    if not(owns_capture state command) then state else
    let direct_capture =
      Option.map
        (fun capture -> (Journal_capture.step capture Release_rejected_attempt).next)
        state.direct_capture
    in
    {state with direct_capture;
      capture_error=Some(Local_capture_failure message);capture_error_owner=Some Timeline_composer}
  | Capture_waiting{command;message}->
    if not(owns_capture state command) then state else
    let state=report_unknown_outcome state ~operation:"appendJournal" ~message in
    let direct_capture =
      Option.map
        (fun capture -> (Journal_capture.step capture Await_confirmation).next)
        state.direct_capture
    in
    {state with direct_capture;
      capture_error=Some(Local_capture_failure automatic_retry_message);
      capture_error_owner=Some Timeline_composer}
  | Capture_projection_settled{command;result;failure;insert_rejected;_}->
    if not(owns_capture state command) then state else
    (match failure with
     | Some error when not insert_rejected->
       let state=apply_worker_response ~settling:true ~discard ~record_feed_loaded state {payload=result}in
       report_coordination_error state ~operation:"captureTaskStatus" ~phase:"mutation"
         ~recovery:"The stored entry is retained." error
     | Some error->let message=coordinated_error_message error in
       let state=report_coordination_error state ~operation:"appendJournal" ~phase:"mutation" error in
       {state with direct_capture=Option.map(fun capture->
         (Journal_capture.step capture Release_rejected_attempt).next)state.direct_capture;
         capture_error=Some(Local_capture_failure message);capture_error_owner=Some Timeline_composer}
     | None->apply_worker_response ~settling:true ~discard ~record_feed_loaded state {payload=result})
  | Child_projection_ready {command;result;failure;_} ->
    if not(Journal_routes.has_child_request state.routes command) then state
    else (let state=Option.fold ~none:state ~some:(report_coordination_error state
      ~operation:"insertChild" ~phase:"presentation") failure in
      match result with
      | Child_created{child;parent;_}->
        {state with routes=route_state state.routes (Preview_child_created
          { command; child; parent; error = Option.map coordinated_error_message failure })}
      | Child_failed{failure;_}->
        {state with routes=route_state state.routes (Preview_child_failed
          { command; message = failure_source_message failure })}
      | _->state)
  | Child_not_admitted{command;message}->
    {state with routes=route_state state.routes (Reject_child { command; message })}
  | Child_waiting{command;message}->
    if Journal_routes.has_child_request state.routes command then
      let state=report_unknown_outcome state ~operation:"insertChild" ~message in
      {state with routes=apply_child_composer_response state.routes response}
    else state
  | Child_projection_settled{command;result;failure;insert_rejected;_}->
    if not(Journal_routes.has_child_request state.routes command) then state
    else (match failure with
      | Some failure when insert_rejected ->
        let state=report_coordination_error state ~operation:"insertChild" ~phase:"mutation" failure in
        {state with routes=route_state state.routes (Reject_child
          { command; message = coordinated_error_message failure })}
      | Some failure ->
        let state=apply_worker_response ~settling:true ~discard ~record_feed_loaded state {payload=result}in
        report_coordination_error state ~operation:"childTaskStatus" ~phase:"mutation"
          ~recovery:"The stored child and attachments are retained." failure
      | None->apply_worker_response ~settling:true ~discard ~record_feed_loaded state {payload=result})
  | Mutation_settled(intent,presentation,payload)->
    let next=apply_worker_response ~settling:true ~discard ~record_feed_loaded state {payload} in
    (match state.pending_status with
     | Some pending when pending.mutation_id=Logseq_db_types.Graph_types.Uuid.to_string
         (Journal_worker_coordination.Worker_api.durable_intent_id intent)->
       {next with pending_status=Some{pending with settled_intent=Some(intent,presentation)}}
     | _->(match state.pending_delete with
       | Some pending when pending.mutation_id=Logseq_db_types.Graph_types.Uuid.to_string
           (Journal_worker_coordination.Worker_api.durable_intent_id intent)->
         {next with pending_delete=Some{pending with settled_intent=Some(intent,presentation)}}
       | _->next))
  | Mutation_waiting{mutation_id;block_id;message}->
    (match state.pending_status with
     | Some pending when pending.mutation_id=mutation_id && pending.block_id=block_id ->
       let state=report_unknown_outcome state ~operation:"setTaskStatus" ~message in
       let message=Option.fold ~none:message
         ~some:(fun detail->"The change could not be confirmed. " ^ Logseq_db_types.Failure_diagnostic.message detail)
         (Logseq_db_types.Failure_diagnostic.decode message) in
       {state with timeline_notice=Some(Status_pending message)}
     | _->(match state.pending_delete with
       | Some pending when pending.mutation_id=mutation_id && pending.block_id=block_id ->
         let state=report_unknown_outcome state ~operation:"deleteSubtree" ~message in
         let message=Option.fold ~none:message
           ~some:(fun detail->"The change could not be confirmed. " ^ Logseq_db_types.Failure_diagnostic.message detail)
           (Logseq_db_types.Failure_diagnostic.decode message) in
         {state with timeline_notice=Some(Delete_pending message)}
       | _->state))
  | Projection_changes windows ->
    let state =
      match state.direct_capture with
      | Some capture ->
        (match Journal_capture.asset_import capture with
         | Some import
           when List.exists
                  (fun (window : Worker_pure_data.change_window) ->
                     List.exists
                       (Logseq_db_types.Graph_types.Uuid.equal import.asset)
                       window.block_uuids)
                  windows ->
           finish_timeline_asset_capture state
         | Some _ | None -> state)
      | None -> state
    in
    let pending_detail = Journal_routes.has_asset_import state.routes in
    if not pending_detail
    then state
    else (
      let was_editing =
        Option.bind (Journal_routes.detail state.routes) Journal_detail.child_capture <> None
      in
      let routes =
        List.fold_left
          (fun routes (window : Worker_pure_data.change_window) ->
             List.fold_left
               (fun routes block ->
                  route_state routes
                    (Asset_committed
                       (Logseq_db_types.Graph_types.Uuid.to_string block)))
               routes
               window.block_uuids)
          state.routes
          windows
      in
      finish_detail_route_update state ~was_editing routes)
  | Projection_resync | Creator_names_changed _ -> state
  | Task_statuses_changed { items; default_status; complete; error } ->
    if
      Seq.equal ( = ) (Rrbvec.to_seq state.task_catalog.items) (Rrbvec.to_seq items)
      && state.task_catalog.default_status = default_status
      && state.task_catalog.complete = complete
      && state.task_catalog.error = error
    then state
    else (
      let names =
        Rrbvec.fold_left
          (fun names (d : Logseq_db_types.Graph_types.task_status_definition) ->
             Reference_sources.add
               (Logseq_db_types.Graph_types.Uuid.to_string d.uuid)
               d
               names)
          Reference_sources.empty
          items
      in
      { state with
        task_catalog =
          { items; definitions = names; default_status; complete; error }
      })
  | Reference_sources_changed updates ->
    let reference_sources =
      List.fold_left
        (fun sources (id, source) ->
           match source with
           | _ when Reference_sources.find_opt id sources = source -> sources
           | None -> Reference_sources.remove id sources
           | Some source -> Reference_sources.add id source sources)
        state.reference_sources
        updates
    in
    if reference_sources == state.reference_sources
    then state
    else { state with reference_sources }
  | Favorites_loaded (request, result) ->
    favorites_event state (Journal_routes.Favorites.loaded request result)
  | Favorites_failed (request, stale, message) ->
    let failure =
      if stale
      then Journal_routes.Favorites.Stale_cursor
      else Journal_routes.Favorites.Read_failed message
    in
    let next = favorites_event state (Completed (request, Error failure)) in
    if next == state || stale then next
    else report_ui_error next ~operation:"listFavorites" ~phase:"read"
  | Favorites_invalidated -> favorites_event state Invalidate
  | Journal_graph_runtime.Graph_ready ->
    let state = resolve_worker_errors state in
    { state with write_enabled = true; graph_ready = true; graph_error = None }
  | Admission_inspected _ | Admission_unavailable _ -> state
  | Feed_refresh_started { request_generation } ->
    (match state.calendar, state.feed_refresh with
     | _, Some refresh when Int64.compare refresh.generation request_generation > 0 ->
       state
     | Some calendar, _ when state.graph_ready ->
       { state with
         timeline =
           advance_timeline state.timeline
             (Begin_request { generation = request_generation; request = Feed { cursor = None } })
       ; feed_refresh =
           Some
             { generation = request_generation
             ; context = feed_projection_context calendar
             ; cause = Sync_refresh
             ; graph_generation = current_graph_generation state
             }
       ; next_request_generation =
           Int64.max state.next_request_generation (Int64.succ request_generation)
       }
     | None, _ | Some _, _ -> state)
  | Feed_loaded { request_generation; feed; complete } ->
    (match state.feed_refresh with
     | Some refresh when Int64.equal refresh.generation request_generation ->
       let current_context = Option.map feed_projection_context state.calendar in
       let current_graph_generation = current_graph_generation state in
       if
         Option.equal equal_feed_projection_context current_context (Some refresh.context)
         && current_graph_generation = refresh.graph_generation
       then (
         let today = refresh.context.local_day in
         let timeline =
           advance_timeline state.timeline (Set_today { today })
           |> fun timeline ->
           advance_timeline timeline
             (Begin_request { generation = request_generation; request = Feed { cursor = None } })
         in
         let timeline =
           match refresh.cause with
           | Calendar_refresh ->
             advance_timeline timeline (Apply_feed { generation = request_generation; feed })
           | Sync_refresh ->
             advance_timeline timeline (Refresh_feed { generation = request_generation; complete; feed })
         in
         let timeline =
           if complete
           then timeline
           else
             advance_timeline timeline
               (Begin_request { generation = request_generation; request = Feed { cursor = None } })
         in
         let next_feed_loaded = state.feed_loaded || complete in
         if not state.feed_loaded && next_feed_loaded then record_feed_loaded feed;
         { state with
           timeline
         ; feed_loaded = next_feed_loaded
         ; presented_feed_context = Some refresh.context
         ; feed_refresh = (if complete then None else state.feed_refresh)
         })
       else state
     | None | Some _ ->
       let accepted_initial_feed =
         match Journal_timeline_state.pending_request state.timeline with
         | Some (expected_generation, Feed { cursor = None }) ->
           Int64.equal expected_generation request_generation
         | Some (_, Feed { cursor = Some _ }) | Some (_, Day _) | None -> false
       in
       let timeline =
         advance_timeline state.timeline (Apply_feed { generation = request_generation; feed })
       in
       let timeline =
         if complete || not accepted_initial_feed
         then timeline
         else
           advance_timeline timeline
             (Begin_request { generation = request_generation; request = Feed { cursor = None } })
       in
       let next_feed_loaded = state.feed_loaded || (accepted_initial_feed && complete) in
       if not state.feed_loaded && next_feed_loaded then record_feed_loaded feed;
       { state with
         timeline
       ; feed_loaded = next_feed_loaded
       ; presented_feed_context =
           (if accepted_initial_feed
            then Option.map feed_projection_context state.calendar
            else state.presented_feed_context)
       })
  | Day_blocks_failed { day; request_generation; stale_cursor; failure } ->
    (match Journal_timeline_state.pending_request state.timeline with
     | Some (generation, Day request)
       when Int64.equal generation request_generation && request.day = day ->
       let state = if stale_cursor then state else record_failure_source state failure in
       { state with
         timeline =
           advance_timeline state.timeline
             (Fail_day_request
                { generation = request_generation
                ; day
                ; stale_cursor
                ; message = failure_source_message failure
                })
       }
     | _ -> state)
  | Detail_loaded { request_generation; detail } ->
    let was_editing =
      Option.bind (Journal_routes.detail state.routes) Journal_detail.child_capture <> None
    in
    let next = open_detail_state state detail request_generation in
    if next == state
    then state
    else
      finish_detail_route_update { state with timeline = next.timeline }
        ~was_editing next.routes
  | Detail_failed { request_generation; block_id; missing; stale_cursor; failure } ->
    let routes =
      route_state state.routes (Detail_failed
        { block_id = Some block_id; stale_cursor; request_generation; missing
        ; message = failure_source_message failure
        })
    in
    if routes == state.routes then state
    else
      let state = if stale_cursor then state else record_failure_source state failure in
      { state with routes }
  | Feed_failed { request_generation; failure } ->
    let accept_failure state =
      let state =
        { state with
          timeline =
            advance_timeline state.timeline (Fail_feed_request { generation = request_generation })
        ; feed_refresh =
            (match state.feed_refresh with
             | Some refresh when refresh.generation = request_generation -> None
             | refresh -> refresh)
        }
      in
      let state = record_failure_source state failure in
      let message = failure_source_message failure in
      match failure, state.feed_loaded with
      | Journal_graph_runtime.Worker_failure _, true ->
        show_sync_error state (Worker_sync_failure (latest_worker_error state))
      | Projection_failure _, true ->
        show_sync_error state (Non_worker_sync_failure message)
      | Journal_graph_runtime.Worker_failure _, false ->
        terminal_graph_state state (Worker_graph_error (latest_worker_error state))
      | Projection_failure _, false ->
        terminal_graph_state state (Transport_graph_error message)
    in
    (match state.feed_refresh with
     | Some refresh when Int64.equal refresh.generation request_generation ->
       accept_failure state
     | None | Some _ ->
       (match Journal_timeline_state.pending_request state.timeline with
        | Some (generation, Feed _) when Int64.equal generation request_generation ->
          accept_failure state
        | Some _
        | None -> state))
  | Block_captured { block; timeline_entry_update } ->
    let completed_capture =
      Option.bind state.direct_capture (fun capture ->
        if Journal_capture.completed_by capture block then Some capture else None)
    in
    let completed = Option.is_some completed_capture in
    let retained=Option.bind completed_capture Journal_capture.finish_submission in
    { state with
      direct_capture = (if completed then retained else state.direct_capture)
    ; modal =
        (if
           completed && retained = None
           && (match state.modal with
               | Capture_sheet | Capture_bots_sheet _ -> true
               | _ -> false)
         then No_modal
         else state.modal)
    ; capture_error =
        (if
           completed
           && Option.value state.capture_error_owner ~default:Timeline_composer
              = Timeline_composer
         then None
         else state.capture_error)
    ; capture_error_owner =
        (if
           completed
           && Option.value state.capture_error_owner ~default:Timeline_composer
              = Timeline_composer
         then None
         else state.capture_error_owner)
    ; capture_imports =
        (match
           Option.bind completed_capture (fun capture ->
             Journal_capture.attachment_imports capture)
         with
         | Some (batch_target, batch_items) ->
           Some
             { batch_generation = state.graph_state.generation
             ; batch_target
             ; batch_items
             }
         | None -> state.capture_imports)
    ; timeline =
        Option.fold
          ~none:state.timeline
          ~some:(fun entry -> advance_timeline state.timeline (Prepend_timeline_entry entry))
          timeline_entry_update
    }
  | Block_updated { block; timeline_entry_update } ->
    let was_editing =
      Option.bind (Journal_routes.detail state.routes) Journal_detail.child_capture <> None
    in
    let pending_status, timeline_notice =
      match state.pending_status with
      | Some pending when settling && String.equal pending.block_id (Journal_model.id block) ->
        ( None
        , if Journal_model.task_state block = pending.task_state
          then None
          else
            Some (Status_failed "The stored status did not match the requested status.") )
      | None | Some _ -> state.pending_status, state.timeline_notice
    in
    let routes =
      route_state state.routes (Block_updated block)
    in
    finish_detail_route_update
      { state with
        pending_status
      ; timeline_notice
      ; timeline =
          Option.fold
            ~none:
              (if Journal_model.journal_day_opt block = None
               then state.timeline
               else advance_timeline state.timeline (Replace_block block))
            ~some:(fun entry -> advance_timeline state.timeline (Replace_timeline_entry entry))
            timeline_entry_update
      }
      ~was_editing routes
  | Block_removed { block_id } -> commit_deleted ~discard state block_id
  | Block_observed_missing { block_id } ->
    favorites_event
      { state with timeline = advance_timeline state.timeline (Remove_block { block_id }) }
      Invalidate
  | Page_tree_reconciled { page; value } ->
    { state with
      timeline =
        advance_timeline state.timeline (Replace_timeline_entry_page { page; value })
    }
  | Projection_unavailable operation ->
    let operation, message = match operation with
      | `Detail_calendar -> "reconcileDetailCalendar",
          "The host calendar is unavailable, so this detail refresh could not finish."
      | `Detail_time -> "reconcileDetail",
          "The entry time could not be converted to a valid local date and time."
      | `Detail -> "reconcileDetail",
          "Some entry data is unsupported or invalid, so the detail view could not be rebuilt." in
    report_ui_error state ~operation ~phase:"presentation" ~message
      ~code:Logseq_db_worker.Error.Unsupported_semantics
      ~recovery:"Reopen this page. If it persists, reopen Journal."
  | Children_reconciled detail ->
    let was_editing =
      Option.bind (Journal_routes.detail state.routes) Journal_detail.child_capture
      <> None
    in
    let routes =
      route_state state.routes (Children_reconciled detail)
    in
    finish_detail_route_update state ~was_editing routes
  | Update_conflict {block=latest;timeline_entry_update} ->
    let routes =
      route_state state.routes (Block_updated latest)
    in
    let state = { state with routes;
      timeline=Option.fold ~none:state.timeline
        ~some:(fun entry -> advance_timeline state.timeline (Replace_timeline_entry entry))
        timeline_entry_update } in
    (match state.pending_status with
     | Some pending when String.equal pending.block_id (Journal_model.id latest) ->
       { state with
         timeline = advance_timeline state.timeline (Replace_block latest)
       ; pending_status = None
       ; timeline_notice = Some (Status_failed "Status changed elsewhere. Try again.")
       }
     | None | Some _ -> state)
  | Child_failed { failure; _ } ->
    let state = record_failure_source state failure in
    { state with routes = apply_child_composer_response state.routes response }
  | Child_created { child; parent; timeline_entry_update } ->
    let imports = Journal_routes.child_attachment_imports state.routes ~child ~parent in
    let was_editing =
      Option.bind (Journal_routes.detail state.routes) Journal_detail.child_capture
      <> None
    in
    let routes = route_state state.routes (Child_created { child; parent }) in
    let state = finish_detail_route_update state ~was_editing routes in
    { state with
      capture_imports =
        (match imports with
         | None -> state.capture_imports
         | Some (batch_target, batch_items) ->
           Some
             { batch_generation = state.graph_state.generation
             ; batch_target
             ; batch_items
             })
    ; timeline =
        Option.fold
          ~none:state.timeline
          ~some:(fun entry -> advance_timeline state.timeline (Replace_timeline_entry entry))
          timeline_entry_update
    }
  | Block_found _ -> state
  | Subtree_deleted { block_id; parent; timeline_entry_update; _ } ->
    (match state.pending_delete with
     | Some pending when String.equal pending.block_id block_id ->
       let state = commit_deleted ~discard state block_id in
       { state with
         timeline =
           Option.fold
             ~none:
               (Option.fold
                  ~none:state.timeline
                  ~some:(fun block -> advance_timeline state.timeline (Replace_block block))
                  parent)
             ~some:(fun entry -> advance_timeline state.timeline (Replace_timeline_entry entry))
             timeline_entry_update
       ; pending_delete = None
       ; timeline_notice = None
       }
     | None | Some _ -> state)
  | Delete_conflict {block=latest;timeline_entry_update}
  | Delete_reappeared {block=latest;timeline_entry_update} ->
    (match state.pending_delete with
     | None -> state
     | Some pending when pending.block_id<>Journal_model.id latest->state
     | Some _ ->
       let state =
         { state with
           routes =
             route_state state.routes (Block_updated latest)
         }
       in
       { state with
         timeline =
           (if Journal_model.journal_day_opt latest = None
            then state.timeline
            else Option.fold
              ~none:(advance_timeline state.timeline (Replace_block latest))
              ~some:(fun entry -> advance_timeline state.timeline (Replace_timeline_entry entry))
              timeline_entry_update)
       ; pending_delete = None
       ; timeline_notice =
           Some(match response.payload with
             | Delete_reappeared _->Delete_changed "The deletion was committed, but the block is present again."
             | _->Delete_failed "The block changed elsewhere. Delete was not applied.")
       })
  | Open_failed worker_failure ->
    let state = record_runtime_worker_failure state worker_failure in
    terminal_graph_state state (Worker_graph_error (latest_worker_error state))
  | Mutation_failed { kind; mutation_id; block_id; failure } ->
    let state = record_failure_source state failure in
    let message = failure_source_message failure in
    (match kind with
     | Capture_mutation ->
       (match state.direct_capture with
        | None -> state
        | Some capture ->
          let failed =
            (Journal_capture.step capture (Fail_attempt { mutation_id; block_id; message })).next
          in
          if failed == capture
          then state
          else
            { state with
              direct_capture = Some failed
            ; capture_error =
                Some
                  (match failure with
                   | Worker_failure _ ->
                     Worker_capture_failure (latest_worker_error state)
                   | Projection_failure message -> Local_capture_failure message)
            ; capture_error_owner = Some Timeline_composer
            })
     | Status_mutation ->
       (match state.pending_status with
        | Some pending
          when pending.mutation_id = mutation_id && pending.block_id = block_id ->
          { state with
            pending_status = None
          ; timeline_notice = Some (Status_failed message)
          }
        | _ -> state)
     | Delete_subtree_mutation ->
       (match state.pending_delete with
        | Some pending
          when pending.mutation_id = mutation_id && pending.block_id = block_id ->
          { state with
            pending_delete = None
          ; timeline_notice = Some (Delete_failed message)
          }
        | _ -> state))
  | Diagnostic failure -> record_runtime_worker_failure state failure
  | Rejected failure ->
    let state = record_failure_source state failure in
    show_sync_error
      state
      (match failure with
       | Worker_failure _ -> Worker_sync_failure (latest_worker_error state)
       | Projection_failure message -> Non_worker_sync_failure message)
;;

let application_error_rows errors =
  List.concat_map
    (fun (occurrence : worker_error_occurrence) ->
       [ "Operation", occurrence.operation
       ; "Status", (if occurrence.active then "Active" else "Resolved")
       ; "Stage", Option.value occurrence.phase ~default:"graph operation"
       ; "Reason", Logseq_db_worker.Error.message occurrence.error
       ; "Code", Logseq_db_worker.Error.code_string (Logseq_db_worker.Error.code occurrence.error)
       ; "Scope", Printf.sprintf "graph generation=%d" occurrence.graph_generation
       ; "Recovery", occurrence.recovery
       ] @
       let trace=Logseq_db_worker.Error.trace occurrence.error in
       let rows prefix (cause:Logseq_db_worker.Error.cause)=
         [prefix ^ " component",Logseq_db_worker.Error.component_string cause.component;
          prefix ^ " operation",cause.operation;
          prefix ^ " code",Option.value cause.code ~default:"unknown"]
         @ (if String.equal cause.message (Logseq_db_worker.Error.message occurrence.error)
            then [] else [prefix ^ " reason",cause.message]) in
       List.concat(List.mapi(fun i cause->rows ("Context " ^ string_of_int(i+1)) cause)trace.contexts)
       @ rows "Origin" trace.origin)
    errors
;;

module Root_navigation_machine = struct
  type t = state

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
    | Capture_native_edit of Ui.Event.Payload.text_edit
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
  type transition = { next : t; effects : output_instruction list }

  let replace_graph ~discard state generation graph_id =
    let retired_manager_scope =
      match state.manager with
      | Some manager ->
        manager.startup.graph_generation = state.graph_state.generation
        && manager.selected_graph = state.graph_state.graph_id
      | None -> true
    in
    let manager_attention =
      if retired_manager_scope then None else state.manager_attention
    in
    let sync_error =
      match state.sync_error, manager_attention with
      | Some ({ failure = Non_worker_sync_failure message; _ } as notice), Some retained
        when String.equal message retained -> Some notice
      | _ -> None
    in
    let state = switch_draft_graph ~discard state graph_id in
    { state with
      favorites = initial_favorites ~graph_generation:generation
    ; favorites_media_roots = Rrbvec.empty
    ; capture_edit_request = None
    ; favorites_requests = []
    ; pending_delete = None
    ; pending_status = None
    ; timeline = initial_timeline ~today:0
    ; task_catalog = Task_catalog.empty
    ; task_status_page = 0
    ; reference_sources = Reference_sources.empty
    ; graph_state = { state.graph_state with generation }
    ; filters = initial_filters
  ; filter_error = None
    ; filters_restored = false
    ; graph_ready = false
    ; feed_loaded = false
    ; capture_error = None
    ; capture_error_owner = None
    ; timeline_notice = None
    ; worker_errors = List.map (fun occurrence -> {occurrence with active=false}) state.worker_errors
    ; manager_attention
    ; sync_error
    }
  ;;

  let next_graph ~current order =
    match order with
    | [] | [_] -> None
    | first::_ ->
      let rec find = function
        | []->None | [id] when id=current->Some first
        | id::next::_ when id=current->Some next | _::rest->find rest in
      find order
  ;;

  let discard_retained_graph_draft state graph_id =
    with_cleanup (fun ~discard ->
      let key = Logseq_db_types.Graph_types.Uuid.to_string graph_id in
      Option.iter
        (fun draft ->
           Option.iter
             (fun capture ->
                List.iter discard (Journal_capture.pending_attachments capture))
             draft.capture_draft;
           List.iter discard (Journal_routes.retained_attachments draft.append_drafts))
        (Graph_drafts.find_opt key state.graph_drafts);
      { state with graph_drafts = Graph_drafts.remove key state.graph_drafts })
  ;;

  let diagnostic_rows state = application_error_rows state.worker_errors

  let initial : config -> (t, init_error) result = function
    | Startup -> Ok root_startup_state
    | Graph_generation generation ->
      Ok (replace_graph ~discard:(fun _ -> assert false) root_startup_state generation None)
  ;;

  let settle_timeline_asset_capture state =
    match state.direct_capture with
    | Some capture ->
      (match Journal_capture.asset_import capture with
       | Some import ->
         let asset_id = Logseq_db_types.Graph_types.Uuid.to_string import.asset in
         (match block_in_timeline state.timeline asset_id with
          | None -> state
          | Some _ -> finish_timeline_asset_capture state)
       | None -> state)
    | None -> state
  ;;

  let step_transition ~discard ~record_feed_loaded state event =
    let discard_unless_owned state staged =
      if not (state_owns_staged_path state (Journal_asset_import.staged_path staged)) then
        discard staged
    in
    let state =
      match event with
      | Select destination -> select_destination state destination
      | Capture_opened ->
        let state = cancel_filters state in
        let state =
          match state.direct_capture with
          | Some _ -> state
          | None ->
            { state with
              direct_capture =
                Some
                  (Journal_capture.initial { session_number = state.next_local_sequence; source = "" }
                   |> Result.get_ok)
            ; next_local_sequence = Int64.succ state.next_local_sequence
            }
        in
        if state.modal = Capture_sheet
        then state
        else { state with modal = Capture_sheet }
      | Capture_closed ->
        if state.modal = No_modal && Option.is_none state.capture_edit_request
        then state
        else
          { state with
            modal = No_modal
          ; capture_bot_menu = None
          ; capture_edit_request = None
          }
      | Capture_discarded ->
        (match state.direct_capture with
         | Some capture when Journal_capture.phase capture = Journal_capture.Editing ->
           List.iter
             discard
             (Journal_capture.pending_attachments capture);
           { state with
             modal = No_modal
           ; direct_capture = None
           ; capture_edit_request = None
           ; capture_error = None
           ; capture_picker_armed = false
           ; capture_pick_request = state.capture_pick_request + 1
           }
         | None | Some _ -> state)
      | Capture_reused ->
        (match state.direct_capture with
         | Some capture when Journal_capture.can_reuse_interrupted capture ->
           let capture =
             (Journal_capture.step capture Journal_capture.Reuse_interrupted).next
           in
           set_composer_error
             { state with direct_capture = Some capture; capture_edit_request = None }
             Timeline_composer
             None
         | None | Some _ -> state)
      | Capture_picker_requested source ->
        { state with
          capture_picker_armed = true
        ; capture_pick_owner = current_composer_owner state
        ; capture_pick_source = source
        ; capture_pick_request = state.capture_pick_request + 1
        }
      | Capture_attachment_edit token ->
        (match state.direct_capture with
         | Some capture
           when state.modal = Capture_sheet
                && not (composer_saving state Timeline_composer)
                && not (Journal_capture.retry_identity_locked capture)
                && Journal_capture.phase capture = Editing ->
           (match find_editable_pending capture token with
            | Some staged ->
              let id = state.capture_edit_sequence + 1 in
              { state with
                capture_edit_sequence = id
              ; capture_edit_request =
                  Some
                    { Journal_asset_import.id
                    ; token
                    ; path = Journal_asset_import.staged_path staged
                    ; title = Journal_asset_import.staged_title staged
                    ; source_identity =
                        Journal_asset_import.staged_source_identity staged
                    }
              }
            | None -> state)
         | Some _ | None -> state)
      | Capture_attachment_edit_closed request_id ->
        (match state.capture_edit_request, request_id with
         | Some request, Some id when request.id = id ->
           { state with capture_edit_request = None }
         | _ -> state)
      | Capture_attachment_edited { request_id; token; staged } ->
        let clear_request =
          match state.capture_edit_request with
          | Some _ -> { state with capture_edit_request = None }
          | None -> state
        in
        (match state.capture_edit_request, state.direct_capture with
         | Some request, Some capture
           when request_id = Some request.id
                && String.equal request.token token
                && state.modal = Capture_sheet
                && not (composer_saving state Timeline_composer)
                && not (Journal_capture.retry_identity_locked capture)
                && Journal_capture.phase capture = Editing
                && Journal_asset_import.staged_editable_image staged ->
           (match
              List.find_opt
                (fun owned ->
                   String.equal
                     (Journal_asset_import.staged_token owned)
                     token)
                (Journal_capture.pending_attachments capture)
            with
            | Some previous
              when String.equal
                     (Journal_asset_import.staged_path previous)
                     request.path ->
              let next =
                (Journal_capture.step capture
                   (Replace_attachment { token; staged })).next
              in
              if next == capture then (
                discard_unless_owned state staged;
                clear_request)
              else (
                let replaced = { clear_request with direct_capture = Some next } in
                discard_unless_owned replaced previous;
                replaced)
            | Some _ | None ->
              discard_unless_owned state staged;
              clear_request)
         | Some request, _ when request_id = Some request.id ->
           discard_unless_owned state staged;
           clear_request
         | _ ->
           discard_unless_owned state staged;
           state)
      | (Capture_asset_picked (_, _) as event)
      | (Capture_assets_picked (_, _, _) as event) ->
        let items, request_id, error =
          match event with
          | Capture_asset_picked (staged, request_id) -> [ staged ], request_id, None
          | Capture_assets_picked (items, request_id, error) -> items, request_id, error
          | _ -> assert false
        in
        let owner = picker_owner state in
        let owned =
          Option.fold
            ~none:[]
            ~some:Journal_capture.pending_attachments
            (composer_capture state owner)
        in
        let discard_from owned item =
          if
            not
              (List.exists
                 (fun pick ->
                    String.equal
                      (Journal_asset_import.staged_path pick)
                      (Journal_asset_import.staged_path item))
                 owned)
          then discard item
        in
        (match composer_capture state owner with
         | Some capture
           when request_id = Some state.capture_pick_request
                && (not (composer_saving state owner))
                && (state.capture_picker_armed
                    ||
                    match event with
                    | Capture_asset_picked _ -> true
                    | _ -> false) ->
           let capture, rejected =
             List.fold_left
               (fun (capture, rejected) staged ->
                  let next = (Journal_capture.step capture (Add_attachment staged)).next in
                  if next == capture
                  then (
                    discard_from (Journal_capture.pending_attachments capture) staged;
                    capture, rejected || not (Journal_capture.can_attach capture))
                  else next, rejected)
               (capture, false)
               items
           in
           let error =
             match error with
             | Some _ -> error
             | None when rejected ->
               Some "Some selections could not be added to this draft."
             | None -> None
           in
           let state = map_composer_capture state owner ~f:(fun _ -> capture) in
           let state =
             set_composer_error
               state
               owner
               (Option.map (fun message -> Local_capture_failure message) error)
           in
           let state = match error with
             | None -> state
             | Some _ -> report_ui_error state ~operation:"selectAttachment" ~phase:"native" in
           { state with
             capture_picker_armed =
               (match event with
                | Capture_assets_picked _ -> false
                | _ -> state.capture_picker_armed)
           }
         | None | Some _ ->
           List.iter (discard_from owned) items;
           state)
      | Capture_native_edit edit ->
        (match state.direct_capture with
         | None -> state
         | Some capture ->
           let next = (Journal_capture.step capture (Native_edit edit)).next in
           if next == capture then state else { state with direct_capture = Some next })
      | Capture_task_intent selected ->
        (match state.direct_capture with
         | None -> state
         | Some capture ->
           let next =
             if Journal_capture.task_state capture <> Journal_model.No_status = selected
             then capture
             else if selected
             then (
               match state.task_catalog.default_status with
               | Some uuid ->
                 let status = Journal_model.Status (Logseq_db_types.Graph_types.Uuid.to_string uuid) in
                 (Journal_capture.step capture (Set_task_state status)).next
               | None -> capture)
             else (Journal_capture.step capture (Set_task_state Journal_model.No_status)).next
           in
           if
             selected
             && state.task_catalog.default_status = None
             && Journal_capture.task_state capture = No_status
           then { state with modal = Status_sheet "capture-draft" }
           else if next == capture
           then state
           else { state with direct_capture = Some next })
      | Capture_edited source ->
        let state = set_composer_error state Timeline_composer None in
        let capture, next_local_sequence =
          match state.direct_capture with
          | None ->
            ( Journal_capture.initial { session_number = state.next_local_sequence; source }
              |> Result.get_ok
            , Int64.succ state.next_local_sequence )
          | Some capture ->
            (Journal_capture.step capture (Replace_source source)).next, state.next_local_sequence
        in
        if
          (match state.direct_capture with
           | Some previous -> previous == capture
           | None -> false)
          && composer_error state Timeline_composer = None
        then state
        else { state with direct_capture = Some capture; next_local_sequence }
      | Capture_admitted capture ->
        let state = set_composer_error state Timeline_composer None in
        (match state.direct_capture with
         | Some previous when previous == capture -> state
         | _ -> { state with direct_capture = Some capture })
      | Initial_feed_started { request_generation; local_day } ->
        let state =
          { state with
            graph_ready = false
          ; feed_loaded = false
          ; presented_feed_context = None
          ; feed_refresh = None
          ; graph_error = None
          }
        in
        (match local_day with
         | None -> state
         | Some today ->
           { state with
             timeline =
               advance_timeline (initial_timeline ~today)
                 (Begin_request { generation = request_generation; request = Feed { cursor = None } })
           ; next_request_generation = Int64.succ request_generation
           })
      | Completed response -> apply_worker_response ~discard ~record_feed_loaded state response
      | Graph_focused { generation; graph_id } ->
        let key id generation=Logseq_db_types.Graph_types.Uuid.to_string id ^ ":" ^ string_of_int generation in
        let graph_key=Logseq_db_types.Graph_types.Uuid.to_string graph_id in
        let states=match state.graph_state.graph_id with
          | None -> state.resident_states
          | Some id -> Graph_drafts.add (key id state.graph_state.generation)
              {state with resident_states=Graph_drafts.empty;graph_drafts=Graph_drafts.empty;graph_preview=None} state.resident_states in
        let target_key=key graph_id generation in
        let state=retire_resident_graph_drafts {state with resident_states=states} graph_id target_key in
        let resident_states,retained=match Graph_drafts.find_opt target_key state.resident_states with
          | Some retained->Graph_drafts.remove target_key state.resident_states,retained
          | None ->
            let fresh=replace_graph ~discard {root_startup_state with graph_drafts=state.graph_drafts} generation (Some graph_id) in
            state.resident_states,{fresh with graph_state={fresh.graph_state with graph_id=Some graph_id}} in
        let graph_drafts=Graph_drafts.remove graph_key state.graph_drafts in
        {retained with startup_presentation=state.startup_presentation;resident_states;graph_drafts;calendar=state.calendar;environment=state.environment;
          capture_edit_request=None;
          manager=state.manager;account_user_id=state.account_user_id;
          graph_catalog=state.graph_catalog;local_copies=state.local_copies;
          local_copy_check=state.local_copy_check;local_copy_deleting=state.local_copy_deleting;
          local_copy_message=state.local_copy_message;graph_picker_open=state.graph_picker_open;
          resident_replacement=state.resident_replacement;graph_preview=None;graph_preview_revision=state.graph_preview_revision+1}
      | Graph_replaced { generation; graph_id } ->
        let state = replace_graph ~discard state generation graph_id in
        { state with graph_state = { state.graph_state with graph_id } }
      | Account_cleared ->
        { (clear_account_drafts ~discard state) with
          account_user_id=None;resident_states=Graph_drafts.empty;graph_preview=None }
    in
    track_capture_session state
  ;;

  let step state event =
    let reversed = ref [] in
    let emit instruction = reversed := instruction :: !reversed in
    let discard staged = emit (Cleanup (Discard_staged_file staged)) in
    let record_feed_loaded (feed : Journal_graph_projection.feed) =
      let entries = List.fold_left
        (fun count (day : Journal_graph_projection.day_feed) -> count + List.length day.entries)
        0 feed.days in
      emit (Record_feed_loaded { days = List.length feed.days; entries })
    in
    let next = step_transition ~discard ~record_feed_loaded state event |> settle_timeline_asset_capture in
    { next; effects = List.rev !reversed }
  ;;

  let destination state = Journal_routes.destination state.routes
  let capture_presented state = state.modal = Capture_sheet
  let capture state = state.direct_capture
  let favorites state = state.favorites
  let capture_edit_request state = state.capture_edit_request

  let show_input_event = function
    | Select Journals -> "Select Journals"
    | Select Favorites -> "Select Favorites"
    | Capture_opened -> "Capture_opened"
    | Capture_closed -> "Capture_closed"
    | Capture_discarded -> "Capture_discarded"
    | Capture_reused -> "Capture_reused"
    | Capture_picker_requested _ -> "Capture_picker_requested"
    | Capture_asset_picked _ -> "Capture_asset_picked"
    | Capture_assets_picked _ -> "Capture_assets_picked"
    | Capture_attachment_edit _ -> "Capture_attachment_edit"
    | Capture_attachment_edit_closed _ -> "Capture_attachment_edit_closed"
    | Capture_attachment_edited _ -> "Capture_attachment_edited"
    | Capture_native_edit _ -> "Capture_native_edit"
    | Capture_task_intent _ -> "Capture_task_intent"
    | Capture_edited _ -> "Capture_edited"
    | Capture_admitted _ -> "Capture_admitted"
    | Initial_feed_started _ -> "Initial_feed_started"
    | Completed { payload = Feed_loaded _ } -> "Completed Feed_loaded"
    | Completed _ -> "Completed"
    | Graph_focused _ -> "Graph_focused"
    | Graph_replaced _ -> "Graph_replaced"
    | Account_cleared -> "Account_cleared"

  let show state =
    let destination = match destination state with Journals -> "Journals" | Favorites -> "Favorites" in
    let capture =
      match Option.map Journal_capture.phase state.direct_capture with
      | None -> "none"
      | Some Editing -> "editing"
      | Some Saving -> "saving"
      | Some (Failed _) -> "failed"
    in
    Printf.sprintf "%s (graph generation %d, capture %s, picker armed %b)"
      destination state.graph_state.generation capture state.capture_picker_armed
end

module Root_navigation = struct
  include Root_navigation_machine

  module Test : Stm_spec.TEST
    with type t = t
     and type input_event = input_event
     and type output_instruction = output_instruction
     and type config = config
     and type init_error = init_error
     and type transition = transition = struct
    include Root_navigation_machine

    let attachments capture =
      Option.fold ~none:[] ~some:Journal_capture.pending_attachments capture
    ;;

    let owned_by_picker state = attachments (composer_capture state (picker_owner state))

    let same_path left right =
      String.equal (Journal_asset_import.staged_path left) (Journal_asset_import.staged_path right)
    ;;

    let same_identity left right =
      same_path left right
      || String.equal (Journal_asset_import.staged_token left) (Journal_asset_import.staged_token right)
      || Option.exists
           (fun source -> Journal_asset_import.staged_source_identity right = Some source)
           (Journal_asset_import.staged_source_identity left)
    ;;

    let rec fresh_batch owned = function
      | [] -> true
      | item :: rest ->
        not (List.exists (same_identity item) owned) && fresh_batch (item :: owned) rest
    ;;

    let pending_initial_feed state =
      match Journal_timeline_state.pending_request state.timeline with
      | Some (generation, Feed { cursor = None }) -> Some generation
      | _ -> None
    ;;

    let precond state = function
      | Select _ | Capture_opened | Capture_closed | Graph_replaced _
      | Account_cleared -> true
      | Capture_discarded -> Option.is_some state.direct_capture
      | Capture_reused -> Option.exists Journal_capture.can_reuse_interrupted state.direct_capture
      | Capture_picker_requested _ ->
        current_composer_owner state = Some Timeline_composer
        && Option.exists Journal_capture.can_attach state.direct_capture
      | Capture_assets_picked (_, id, _) when id <> Some state.capture_pick_request -> true
      | Capture_assets_picked (items, _, _) ->
        let owner = picker_owner state in
        state.capture_picker_armed
        && not (composer_saving state owner)
        && Option.exists
             (fun capture ->
               Journal_capture.phase capture = Editing
               && (Journal_capture.can_attach capture
                   || List.length (Journal_capture.pending_attachments capture)
                      = Journal_capture.attachment_limit))
             (composer_capture state owner)
        && fresh_batch (owned_by_picker state) items
      | Initial_feed_started _ -> true
      | Completed { payload = Feed_loaded _ } ->
        state.feed_refresh = None
        && (Journal_timeline_state.pending_request state.timeline = None
            || Option.is_some (pending_initial_feed state))
      | Capture_asset_picked _ | Capture_native_edit _ | Capture_task_intent _
      | Capture_edited _ | Capture_admitted _ | Completed _ | Graph_focused _
      | Capture_attachment_edit _ | Capture_attachment_edit_closed _
      | Capture_attachment_edited _ -> false
    ;;

    let cleanup items = List.map (fun item -> Cleanup (Discard_staged_file item)) items

    let cleanup_ends_with items effects =
      List.take (List.length items) (List.rev effects) = List.rev (cleanup items)
    ;;

    let saved_draft state graph_id =
      Graph_drafts.find_opt (Logseq_db_types.Graph_types.Uuid.to_string graph_id) state.graph_drafts
    ;;

    let saved_capture state graph_id =
      Option.bind (saved_draft state graph_id) (fun draft -> draft.capture_draft)
    ;;

    let postcond state event { next; effects } =
      match event with
      | Select selected ->
        destination next = selected && next.direct_capture == state.direct_capture && effects = []
      | Capture_opened ->
        capture_presented next && effects = []
        && (match state.direct_capture, next.direct_capture with
            | Some before, Some after -> before == after
            | None, Some after ->
              Journal_capture.source after = ""
              && Journal_capture.phase after = Editing
              && ID.Text_input.Session_id.to_int64 (Journal_capture.session_id after)
                 = state.next_local_sequence
            | _, None -> false)
      | Capture_closed ->
        next.modal = No_modal && next.direct_capture == state.direct_capture && effects = []
      | Capture_discarded ->
        (match state.direct_capture with
         | Some capture when Journal_capture.phase capture = Editing ->
           next.direct_capture = None && next.modal = No_modal
           && not next.capture_picker_armed
           && next.capture_pick_request <> state.capture_pick_request
           && effects = cleanup (Journal_capture.pending_attachments capture)
         | _ -> next == state && effects = [])
      | Capture_reused ->
        (match state.direct_capture with
         | Some before when Journal_capture.can_reuse_interrupted before ->
           (match next.direct_capture with
            | Some after ->
              effects = []
              && next.modal = state.modal
              && Journal_capture.source after = Journal_capture.source before
              && Journal_capture.phase after = Journal_capture.Editing
              && not (Journal_capture.retry_identity_locked after)
              && Journal_capture.pending_command after = None
            | None -> false)
         | _ -> next == state && effects = [])
      | Capture_picker_requested source ->
        next.capture_picker_armed && next.capture_pick_source = source
        && next.capture_pick_owner = Some Timeline_composer
        && next.capture_pick_request = state.capture_pick_request + 1
        && next.direct_capture == state.direct_capture && effects = []
      | Capture_assets_picked (items, id, _) when id <> Some state.capture_pick_request ->
        let owned = owned_by_picker state in
        next == state && effects = cleanup (List.filter (fun item ->
          not (List.exists (same_path item) owned)) items)
      | Capture_assets_picked (items, _, _) ->
        let owned = owned_by_picker state in
        let room = Journal_capture.attachment_limit - List.length owned in
        not next.capture_picker_armed && picker_owner next = picker_owner state
        && owned_by_picker next = owned @ List.take room items
        && effects = cleanup (List.drop room items)
      | Graph_replaced { generation; graph_id } ->
        let restored =
          if graph_id = state.draft_graph && Option.is_some graph_id then state.direct_capture
          else Option.bind graph_id (saved_capture state)
        in
        next.graph_state.generation = generation && next.graph_state.graph_id = graph_id
        && next.draft_graph = graph_id && next.modal = No_modal
        && Option.map Journal_capture.source next.direct_capture
           = Option.map Journal_capture.source restored
        && attachments next.direct_capture = attachments restored
        && (match state.draft_graph with
            | None -> cleanup_ends_with (attachments state.direct_capture) effects
            | Some id ->
              let previous_items = attachments state.direct_capture in
              (Some id = graph_id || attachments (saved_capture next id) = previous_items)
              && effects = cleanup (List.concat_map (fun batch -> batch.batch_items)
                 state.failed_capture_imports))
      | Account_cleared ->
        next.direct_capture = None && next.draft_graph = None
        && Graph_drafts.is_empty next.graph_drafts && Graph_drafts.is_empty next.resident_states
        && next.account_user_id = None
        && cleanup_ends_with (attachments state.direct_capture) effects
      | Initial_feed_started { request_generation; local_day } ->
        not next.feed_loaded && next.feed_refresh = None && effects = []
        && next.presented_feed_context = None
        && (match local_day with
            | None -> next.timeline == state.timeline
            | Some day ->
              Journal_timeline_state.today next.timeline = day
              && pending_initial_feed next = Some request_generation
              && next.next_request_generation = Int64.succ request_generation)
      | Completed { payload = Feed_loaded { request_generation; feed; complete } } ->
        let matches = pending_initial_feed state = Some request_generation in
        let reports_first_feed = matches && complete && not state.feed_loaded in
        let expected =
          if reports_first_feed then
            [ Record_feed_loaded
                { days = List.length feed.days
                ; entries = List.length (List.concat_map
                    (fun (day : Journal_graph_projection.day_feed) -> day.entries) feed.days)
                } ]
          else []
        in
        effects = expected
        && next.feed_loaded = (state.feed_loaded || (matches && complete))
        && (if matches then
              pending_initial_feed next = (if complete then None else Some request_generation)
            else next.timeline == state.timeline
                 && next.presented_feed_context = state.presented_feed_context)
      | Capture_asset_picked _ | Capture_native_edit _ | Capture_task_intent _
      | Capture_edited _ | Capture_admitted _ | Completed _ | Graph_focused _ -> false
      | Capture_attachment_edit _ | Capture_attachment_edit_closed _
      | Capture_attachment_edited _ -> false
    ;;

    let staged_fixtures = lazy (
      List.init (Journal_capture.attachment_limit + 2) (fun index ->
        let identity offset = Printf.sprintf "71000000-0000-4000-a000-%012d" (4 * index + offset) in
        let payload =
          Printf.sprintf
            {|{"action":"picked","selection":{"operation":"%s","asset":"%s","localMutation":"%s","metadataMutation":"%s","path":"/pure-fixture/root-navigation/%d.png","title":"fixture","type":"png"}}|}
            (identity 0) (identity 1) (identity 2) (identity 3) index
        in
        match Journal_asset_import.decode_event payload with
        | Ok (Picked (staged, _)) -> staged
        | _ -> assert false))
    ;;

    let graph_fixtures = lazy (
      List.map
        (fun text -> Some (Result.get_ok (Logseq_db_types.Graph_types.Uuid.of_string text)))
        ["71000000-0000-4000-b000-000000000001"; "71000000-0000-4000-b000-000000000002"])
    ;;

    let arb_input_event state =
      let generation = state.graph_state.generation in
      let generation = if generation = max_int then generation else generation + 1 in
      let replacements =
        List.map (fun graph_id -> Graph_replaced { generation; graph_id })
          (None :: Lazy.force graph_fixtures)
      in
      let fixtures = Lazy.force staged_fixtures in
      let owned = owned_by_picker state in
      let fresh = List.filter (fun item -> not (List.exists (same_identity item) owned)) fixtures in
      let active_batches =
        List.map (fun limit ->
          Capture_assets_picked (List.take limit fresh, Some state.capture_pick_request, None))
          [1; 3]
      in
      let stale_batches =
        Capture_assets_picked (List.take 2 fixtures, None, None)
        :: (if state.capture_pick_request > 1
           then [Capture_assets_picked
                   (List.take 2 owned @ List.take 2 fresh,
                    Some (state.capture_pick_request - 1), None)]
           else [])
      in
      let feed_events =
        let feed : Journal_graph_projection.feed =
          { days = []; slot_count = 0; continuation = None; prioritized_day = None }
        in
        let completed request_generation complete =
          Completed { payload = Feed_loaded { request_generation; feed; complete } }
        in
        match pending_initial_feed state with
        | Some generation ->
          [ completed generation false; completed generation true
          ; completed (Int64.pred generation) true ]
        | None ->
          [ Initial_feed_started
              { request_generation = state.next_request_generation; local_day = Some 20260809 }
          ; completed state.next_request_generation true
          ]
      in
      let reuse =
        if Option.exists Journal_capture.can_reuse_interrupted state.direct_capture
        then [ Capture_reused ]
        else []
      in
      [ Select Journals; Select Favorites; Capture_opened; Capture_closed; Capture_discarded
      ; Capture_picker_requested Files; Account_cleared
      ] @ reuse @ replacements @ active_batches @ stale_batches @ feed_events
      |> List.filter (precond state)
      |> QCheck.oneof_list ~print:show_input_event
    ;;
  end
end

let initial_state =
  match Root_navigation.initial Startup with
  | Ok state -> state
  | Error _ -> .
;;

module Account_pure_lifecycle = struct
  module Machine = struct
    type verification =
      { ticket : Journal_startup.Presentation.ticket
      ; user_id : string option
      }

    type claim = { serial : int64; verification : verification }

    type input_event =
      | Verified of { verification : verification; needs_retirement : bool }
      | Previous_retired
      | Invalidate
      | Stop
      | Resume

    type output_instruction = Revoke of claim | Retire_previous | Install of claim

    type t =
      { serial : int64
      ; latest : claim option
      ; waiting : bool
      ; stopping : bool
      }

    type transition = { next : t; effects : output_instruction list }
    type config = unit
    type init_error = |

    let initial () : (t, init_error) result =
      Ok { serial = 0L; latest = None; waiting = false; stopping = false }
    ;;

    let verification (claim : claim) = claim.verification
    let waiting state = state.waiting

    let current state (claim : claim) =
      state.latest = Some claim && (not state.stopping || claim.verification.user_id = None)
    ;;

    let step state = function
      | Invalidate -> { next = { state with latest = None }; effects = [] }
      | Stop -> { next = { state with latest = None; stopping = true }; effects = [] }
      | Resume -> { next = { state with latest = None; stopping = false }; effects = [] }
      | Previous_retired when state.waiting ->
        let effects =
          match state.latest with
          | Some ({ verification = { user_id = Some _; _ }; _ } as claim)
            when not state.stopping -> [ Install claim ]
          | _ -> []
        in
        { next = { state with waiting = false }; effects }
      | Previous_retired -> { next = state; effects = [] }
      | Verified { verification = { user_id = Some _; _ }; _ } when state.stopping ->
        { next = state; effects = [] }
      | Verified { verification; needs_retirement } ->
        let serial, verification =
          if state.serial = Int64.max_int
          then state.serial, { verification with user_id = None }
          else Int64.succ state.serial, verification
        in
        let claim = { serial; verification } in
        let waiting = state.waiting || needs_retirement in
        let effects =
          if Option.is_some verification.user_id && not waiting
          then [ Install claim ]
          else if needs_retirement && not state.waiting
          then [ Revoke claim; Retire_previous ]
          else [ Revoke claim ]
        in
        { next = { state with serial; latest = Some claim; waiting }; effects }
    ;;

    let show_input_event = function
      | Verified { verification; needs_retirement } ->
        Printf.sprintf "Verified (signed_in=%b, needs_retirement=%b)"
          (Option.is_some verification.user_id) needs_retirement
      | Previous_retired -> "Previous_retired"
      | Invalidate -> "Invalidate"
      | Stop -> "Stop"
      | Resume -> "Resume"
    ;;

    let show state =
      Printf.sprintf "Account_lifecycle (serial=%Ld, has_claim=%b, waiting=%b, stopping=%b)"
        state.serial (Option.is_some state.latest) state.waiting state.stopping
    ;;
  end

  include Machine

  module Test : Stm_spec.TEST
    with type t = t
     and type input_event = input_event
     and type output_instruction = output_instruction
     and type transition = transition
     and type config = config
     and type init_error = init_error = struct
    include Machine

    let precond state = function
      | Stop -> not state.stopping
      | Resume -> state.stopping
      | Previous_retired | Invalidate | Verified _ -> true
    ;;

    let postcond state event { next; effects } =
      let clears_claim ~stopping =
        next.serial = state.serial
        && next.latest = None
        && next.waiting = state.waiting
        && next.stopping = stopping
        && effects = []
      in
      match event with
      | Invalidate -> clears_claim ~stopping:state.stopping
      | Stop -> clears_claim ~stopping:true
      | Resume -> clears_claim ~stopping:false
      | Previous_retired ->
        next.serial = state.serial
        && next.latest = state.latest
        && next.stopping = state.stopping
        && not next.waiting
        && (match state.latest with
            | Some claim when state.waiting && not state.stopping
                              && Option.is_some claim.verification.user_id ->
              effects = [ Install claim ]
            | _ -> effects = [])
      | Verified { verification; needs_retirement } ->
        if state.stopping && Option.is_some verification.user_id
        then next = state && effects = []
        else
          let saturated = state.serial = Int64.max_int in
          let was_signed_in = Option.is_some verification.user_id in
          let deferred = state.waiting || needs_retirement in
          next.stopping = state.stopping
          && next.waiting = deferred
          && (if saturated then next.serial = state.serial
              else Int64.sub next.serial state.serial = 1L)
          && (match next.latest with
              | None -> false
              | Some claim ->
                claim.serial = next.serial
                && claim.verification.ticket = verification.ticket
                && (if saturated then claim.verification.user_id = None
                    else claim.verification.user_id = verification.user_id)
                && (match effects with
                    | [ Install installed ] ->
                      installed = claim && was_signed_in && not saturated && not deferred
                    | [ Revoke revoked ] ->
                      revoked = claim && (not was_signed_in || saturated || deferred)
                      && (not needs_retirement || state.waiting)
                    | [ Revoke revoked; Retire_previous ] ->
                      revoked = claim && needs_retirement && not state.waiting
                    | _ -> false))
    ;;

    let arb_input_event state =
      let open QCheck.Gen in
      let ticket =
        Journal_startup.Presentation.(initial () |> Result.get_ok |> account_ticket)
      in
      let synthetic =
        List.map (fun user_id -> { ticket; user_id }) [ None; Some "A"; Some "B" ]
      in
      let verifications =
        match state.latest with
        | Some claim -> claim.verification :: synthetic
        | None -> synthetic
      in
      let verified =
        map2
          (fun verification needs_retirement -> Verified { verification; needs_retirement })
          (oneof_list verifications)
          bool
      in
      QCheck.make ~print:show_input_event
        (oneof_weighted
           [ 5, verified
           ; (if state.waiting then 4 else 1), return Previous_retired
           ; 1, return Invalidate
           ; 1, return (if state.stopping then Resume else Stop)
           ])
    ;;
  end
end

let application_theme () = Ui.Theme.create ~mode:System ()

let secondary_text value =
  V.text ~style:(Ui.Style.Text_style.create ~foreground:Secondary ()) value
;;

let run_root_instruction ~allow_discard = function
  | Root_navigation.Cleanup cleanup ->
    run_cleanup_instruction ~allow_discard cleanup
  | Record_feed_loaded { days; entries } ->
    log_startup_stage ~stage:"app.feed_loaded"
      ~extra:(Printf.sprintf ",\"days\":%d,\"entries\":%d" days entries) ()
;;

let step_root_with_effects ~allow_discard state event =
  let { Root_navigation.next; effects } = Root_navigation.step state event in
  let after_install =
    List.map
      (fun instruction ->
        Effect.of_thunk (fun () -> run_root_instruction ~allow_discard instruction))
      effects
  in
  next, after_install
;;

let defer_root_cleanup ~allow_discard (next, cleanup) =
  next, Effect.of_thunk (fun () ->
    Rrbvec.iter
      (fun instruction -> run_root_instruction ~allow_discard (Cleanup instruction))
      cleanup)
;;

let step_root state event =
  let { Root_navigation.next; effects } = Root_navigation.step state event in
  assert (effects = []);
  next
;;

let step_root_delivery ~allow_discard ~on_error state (delivery : Journal_graph_transport.delivery) =
  let next, reversed =
    List.fold_left (fun (state, reversed) response ->
      let next, after_install = step_root_with_effects ~allow_discard state (Completed response) in
      next, List.rev_append after_install reversed) (state, []) delivery.responses
  in
  let next = Option.fold ~none:next ~some:(on_error next) delivery.error in
  next, Effect.many (List.rev reversed)
;;

let manager_state_transition state (manager : Graph_service.state) =
  let was_pending = Unlock_presentation.pending state.unlock in
  let state, cleanup =
    with_cleanup (fun ~discard -> apply_manager_state ~discard state manager)
  in
  let snapshot = manager.snapshot in
  if Unlock_presentation.pending state.unlock <> was_pending then
    unlock_log
      "phase=state pending=%b challenge_advertised=%b failure=%s account_generation=%d \
       graph_generation=%d"
      (Unlock_presentation.pending state.unlock) snapshot.startup.awaiting_e2ee_password
      (unlock_failure snapshot.startup.failure)
      snapshot.startup.account_generation snapshot.startup.graph_generation;
  state, cleanup
;;

let import_failure_transition ?allow_discard state batch =
  finish_cleanup ?allow_discard (with_cleanup (fun ~discard -> retain_import_failure ~discard state batch))
;;

type command =
  | Remove_resident of string
  | Move_resident of int * int
  | Replace_resident of string
  | Cancel_resident_replacement
  | Graph_swipe_prepare
  | Graph_swipe_commit
  | Graph_swipe_cancel
  | Open_settings
  | Open_feature_demos
  | Close_feature_demos
  | Capture_submit
  | Select_journals
  | Select_favorites
  | Favorites_retry
  | Refresh_catalog
  | Startup_retry
  | Begin_online_recovery
  | Open_capture
  | Close_composer
  | Capture_reuse_draft
  | Pick_capture_bot of Journal_composer_view.bot_page option
  | Reload_capture_bots
  | Open_capture_bots
  | Close_capture_bots
  | Capture_bots_page of int
  | Capture_task_on
  | Capture_task_off
  | Open_append
  | Close_status
  | Open_filters
  | Edit_filters of Timeline_filter.edit
  | Edit_filter_tag_text of string
  | Pick_filter_tag of Logseq_db_types.Graph_types.tag_summary
  | More_filter_tags
  | Retry_filter_tags
  | Close_filters of int
  | Reset_filter_error of int
  | Submit_filters of int * Timeline_filter.command
  | Open_diagnostics
  | Load_logs of Diagnostic_log.query
  | Back_to_diagnostics
  | Close_diagnostics
  | Open_error_info
  | Dismiss_operation_error
  | Close_error_info
  | Switch_graph
  | Close_graph_picker
  | Graph_picker_visible of int64 * int64
  | Request_graph_local_cache_reset of string
  | Sign_out
  | Submit_e2ee_password of Graph_service.Unlock.unlock_challenge * ID.Text_input.session_id
  | Request_local_cache_reset
  | Detail_retry
  | Detail_retry_child of int64
  | Detail_reuse_draft of int64
  | Asset_settings of string
  | Retry_attachment_upload of int * Logseq_db_types.Graph_types.Uuid.t
  | Import_asset of string
  | Select_graph of string
  | Capture_attach of Journal_asset_import.source
  | Capture_edit_attachment of string
  | Capture_asset of Journal_asset_import.event
  | Timeline_retry of string
  | Timeline_jump_down
  | Detail_open of string
  | Detail_open_code of string
  | Detail_visible_range of int64 * int64
  | Detail_bottom_changed of bool
  | Detail_jump_bottom
  | Detail_more of string
  | Detail_toggle_bot_reply of string
  | Detail_task_intent of string
  | Detail_submit of int64
  | Timeline_status of string
  | Status_catalog_retry
  | Status_catalog_page of int
  | Status_sheet_select of string
  | Timeline_delete of string
  | Detail_delete of string
  | Copy_block of copy_format * string
  | Copy_code
  | Favorite_copy of copy_format * string
  | Timeline_open_block of string
  | Timeline_open_code of string
  | Favorite_open_block of string
  | Media of string * Journal_media_view.event
  | Media_range of string * int64 * int64
  | Detail_action of string * command
  | Native_payload of Ui.Event.Payload.t

type dispatch =
  { send : command -> unit
  ; native : Ui.Event.Handler.t
  }

let bind_action dispatch action =
  Ui.Event.Handler.create ~name:"journal-action" (fun _payload -> dispatch.send action)
;;

module Presentation = Journal_page_layout


let dismiss_toolbar ~test_id ~command dispatch body =
  Presentation.dismiss_toolbar ~test_id ~on_close:(bind_action dispatch command) body
;;

let task_status_name state =
  Journal_status_view.status_name
    ~lookup:(fun id -> Reference_sources.find_opt id state.task_catalog.definitions)
;;

let status_sheet_options state =
  Journal_status_view.options ~catalog:state.task_catalog.items ~page:state.task_status_page
;;

let status_sheet_page ~state:snapshot ~tokens ~current ~id dispatch =
  Journal_status_view.view
    { catalog = snapshot.task_catalog.items
    ; page = snapshot.task_status_page
    ; error = snapshot.task_catalog.error
    ; complete = snapshot.task_catalog.complete
    ; lookup_status = (fun uuid -> Reference_sources.find_opt uuid snapshot.task_catalog.definitions)
    ; current; id; tokens
    }
    ~on_action:(function
      | Select tag -> dispatch.send (Status_sheet_select tag)
      | Page page -> dispatch.send (Status_catalog_page page)
      | Retry -> dispatch.send Status_catalog_retry
      | Close -> dispatch.send Close_status)
;;

let live_region_text value =
  V.text value
  |> V.semantics ~properties:(Ui.Semantics.create ~label:value ~live_region:true ())
;;

let operation_feedback ~scope ~state dispatch body =
  let failure =
    if state.graph_ready then operation_failure state.timeline_notice else None
  in
  let summary, actions =
    match failure with
    | None -> "", V.empty ()
    | Some (summary, _, _) ->
      let action title icon command =
        V.buttons_action
          ~label:title
          ~icon
          ~text:title
          ~on_press:(bind_action dispatch command)
          ()
      in
      ( summary
      , V.buttons
          ~actions:
            ([ action "Details" "exclamationmark.circle" Open_error_info ]
             @ (match state.timeline_notice with Some(Status_pending _|Delete_pending _)->[]
               | _->[action "Dismiss" "xmark" Dismiss_operation_error]))
          ()
        |> V.with_test_id (Ui.Test_id.string (scope ^ "-operation-actions")) )
  in
  let label =
    V.label
      ~title:(live_region_text summary)
      ~icon:(V.symbol ~name:"exclamationmark.circle" ())
      ()
  in
  let padded view = V.padding ~insets:(Ui.Layout.Edge_insets.all 16.) view in
  Journal_header.feedback
    ~key:(Ui.Key.string (scope ^ "-feedback"))
    ~top:false
    ~visible:(summary <> "")
    ~compact:(padded (V.row ~spacing:16. [ label; V.spacer (); actions ]))
    ~expanded:(padded (V.column ~alignment:Leading ~spacing:8. [ label; actions ]))
    body
;;

let graph_unavailable_view ~message ~on_details ~on_diagnostics ~on_choose_graph =
  let action id title symbol handler =
    V.buttons
      ~actions:
        [ V.buttons_action ~label:title ~icon:symbol ~text:title ~on_press:handler () ]
      ()
    |> V.with_test_id (Ui.Test_id.string id)
  in
  Presentation.unavailable
    ~title:"Unable to open journal"
    ~symbol:"questionmark.folder"
    ~message
    ~actions:
      (V.column
         (Option.to_list
            (Option.map
               (action "graph-failure-choose" "Choose a graph" "folder")
               on_choose_graph)
          @ Option.to_list
              (Option.map
                 (action "graph-failure-details" "Error details" "exclamationmark.circle")
                 on_details)
          @ [ action
                "graph-failure-diagnostics"
                "Diagnostics"
                "stethoscope"
                on_diagnostics
            ]))
  |> V.with_test_id (Ui.Test_id.string "logseq-graph-open-failed")
;;

let prefix_action dispatch action =
  Ui.Event.Handler.create ~name:"journal-row-action" (function
    | Ui.Event.Payload.Text value -> dispatch.send (action value)
    | _ -> ())
;;

let media_presentation_scope state ~detail =
  if detail
  then
    Printf.sprintf
      "%d:detail:%Ld"
      state.graph_state.generation
      (Journal_routes.detail_request_generation state.routes)
  else
    Printf.sprintf
      "%d:%s"
      state.graph_state.generation
      (match Journal_routes.destination state.routes with
       | Journals -> "journals"
       | Favorites -> "favorites")
;;

let media_presentation_scopes state =
  media_presentation_scope state ~detail:false
  :: List.filter_map
       (fun (entry : Journal_routes.detail_route Lui_navigation.entry) ->
          Option.map
            (fun routes -> media_presentation_scope { state with routes } ~detail:true)
            (Journal_routes.at_entry state.routes ~entry_id:entry.id))
       (Lui_navigation.Path.entries (Journal_routes.path state.routes))
;;

let media_detail_roots state =
  List.filter_map
    (fun (entry : Journal_routes.detail_route Lui_navigation.entry) ->
       Option.map
         (fun routes ->
            ( media_presentation_scope { state with routes } ~detail:true
            , Option.fold
                ~none:[]
                ~some:(fun detail ->
                  List.map
                    (function
                      | Journal_detail.Block { block; _ } -> Some (Journal_model.id block)
                      | More _ -> None)
                    (Journal_detail.rows detail))
                (Journal_routes.detail routes) ))
         (Journal_routes.at_entry state.routes ~entry_id:entry.id))
    (Lui_navigation.Path.entries (Journal_routes.path state.routes))
;;

let row_media_label
      ~store
      ?(on_region = fun _ -> ())
      state
      dispatch
      ~title
      ~root
      ~image_children
      child
  =
  let scope = media_presentation_scope state ~detail:false in
  Journal_media_view.row
    ~store
    ~on_region
    ~scope
    ~title
    ~root
    ~image_children
    ~on_event:(fun event -> dispatch.send (Media (scope, event)))
    child
;;

module Favorites_list = struct
  module Keys = Set.Make (String)

  let view
        ~keys
        ~block_keys
        ~actions_enabled
        ~on_visible_range
        ~on_open
        ~on_copy
        ~on_copy_reference
        ~children
    =
    let block_keys = Keys.of_list block_keys in
    let footer, children =
      match List.rev children with
      | footer :: rest -> footer, List.rev rest
      | [] -> invalid_arg "Favorites_list: missing footer"
    in
    let rows =
      List.map2
        (fun key label ->
           let menu = if Keys.mem key block_keys then
             [Lui_elements.context_menu
               [Lui_elements.context_menu_item ~text:"Copy" ~icon:(`app "doc-on-doc")
                  ~disabled:(not actions_enabled)
                  ~on_press:(fun _ -> Ui.Event.Handler.Private.invoke on_copy
                    (Ui.Event.Payload.Text key)) ()
               ; Lui_elements.context_menu_item ~text:"Copy reference" ~icon:(`app "link")
                  ~disabled:(not actions_enabled)
                  ~on_press:(fun _ -> Ui.Event.Handler.Private.invoke on_copy_reference
                    (Ui.Event.Payload.Text key)) ()]]
             else [] in
           Lui_elements.list_section_item ~key ~separator:`hidden
             ~accessibility_identifier:("favorite-open:" ^ key)
             ~disabled:(not actions_enabled)
             ~on_press:(fun _ -> Ui.Event.Handler.Private.invoke on_open
               (Ui.Event.Payload.Text key))
             (Ui.mount label :: menu))
        keys children
    in
    V.of_lui (Lui_elements.list ~key:"favorites-native-list" ~style:`plain ~grow:1.
      ~accessibility_identifier:"favorites-native-list" ~track_visible_range:true
      ~on_visible_range:(function
        | Lui_elements.Range {first; last} ->
          Ui.Event.Handler.Private.invoke on_visible_range
            (Ui.Event.Payload.Visible_range {first_index=Int64.of_int first;
              last_exclusive=Int64.of_int last})
        | Edges _ -> ())
      [Lui_elements.list_section ~key:"favorites" ~separator:`hidden
        ~footer:(Ui.mount footer) rows])
    |> V.Body.static
  ;;
end

let render_source state =
  Journal_model.render_references ~lookup:(fun id ->
    Reference_sources.find_opt id state.reference_sources)
;;

let render_title state reference_style =
  Journal_model.Title.render ~reference_style
    ~lookup:(fun id -> Reference_sources.find_opt id state.reference_sources)
;;

let timeline_account_id user_id =
  Logseq_db_types.Graph_types.Uuid.of_string user_id
  |> Result.to_option
  |> Option.map Logseq_db_types.Graph_types.Uuid.to_string
;;

let favorites_view
      ~render_title
      ~state
      ~actions_enabled
      ~on_visible_range
      ~on_retry:_
      ~on_open_favorite
      ~on_copy
      ~on_copy_reference
  =
  let module F = Journal_routes.Favorites in
  let rows = F.items state |> Rrbvec.to_list in
  let busy = V.loading ~message:"Loading favorites" () in
  let content =
    if rows = []
    then
      (match F.error state with
       | Some message ->
         Presentation.unavailable
           ~title:"Unable to load favorites"
           ~symbol:"exclamationmark.triangle"
           ~message
           ~actions:(V.empty ())
       | None when (not (F.initialized state)) || F.loading state ->
         busy |> V.frame ~max_width:Fill ~max_height:Fill
       | None ->
         Presentation.unavailable
           ~title:"No favorites yet"
           ~symbol:"star"
           ~message:"Favorite pages and blocks appear here."
           ~actions:(V.empty ()))
      |> V.Body.static
    else (
      let keys, children =
        List.split
          (List.map
             (fun value ->
                let favorite = Journal_graph_projection.favorite value in
                let key = favorite.membership_id in
                let text = Journal_model.Title.plain (render_title favorite.title) in
                let icon, title = match favorite.target with
                  | Page _ ->
                    V.symbol ~name:"doc.text" (),
                    V.of_lui (Lui_elements.text ~grow:1. ~text_alignment:`start
                      ~style_class:"single-line" ~value:text [])
                  | Block _ ->
                    let icon =
                      V.stack [ Journal_symbols.create ~size:6. Dot ]
                      |> V.frame ~width:18. ~height:18.
                    in
                    let plain : Journal_model.Title.run =
                      { text; styles = []; url = None; reference = None }
                    in
                    icon, Journal_header.bounded_text ~max_lines:1 ~child:false [ plain ]
                in
                key, V.label ~title ~icon ())
             rows)
      in
      let footer =
        match F.error state with
        | Some message ->
          V.column [ live_region_text message ]
          |> V.with_test_id (Ui.Test_id.string "favorites-retry")
        | None when F.loading state -> busy
        | None -> V.empty ()
      in
      Favorites_list.view
        ~actions_enabled
        ~keys
        ~block_keys:
          (List.filter_map
             (fun value ->
                let favorite = Journal_graph_projection.favorite value in
                match favorite.target with
                | Page _ -> None
                | Block _ -> Some favorite.membership_id)
             rows)
        ~on_copy
        ~on_copy_reference
        ~on_open:on_open_favorite
        ~on_visible_range
        ~children:(children @ [ footer ]))
  in
  content
;;

module Detail_outline = struct
  let scope routes =
    Printf.sprintf
      "detail-session:%s:%Ld:"
      (Option.value (Journal_routes.active_entry_id routes) ~default:"root")
      (Journal_routes.detail_request_generation routes)
  ;;
end

type composer_assets =
  { request : Journal_asset_import.request
  ; completion : (string * string option) option
  ; on_attach : Journal_asset_import.source -> unit
  ; on_event : string -> unit
  ; on_remove : string -> unit
  ; on_edit : string -> unit
  }

let composer_view
      ~render ~props ~on_edit ~on_toggle ~on_save ~on_retry
      ~on_reuse ~on_close ~assets
  =
  render props ~on_action:(function
    | Journal_composer_view.Edit edit ->
      Ui.Event.Handler.Private.invoke on_edit.native (Ui.Event.Payload.Text_edit edit)
    | Toggle_task selected ->
      Ui.Event.Handler.Private.invoke on_toggle (Ui.Event.Payload.Bool selected)
    | Save -> Ui.Event.Handler.Private.invoke on_save Ui.Event.Payload.Unit
    | Retry -> Ui.Event.Handler.Private.invoke on_retry Ui.Event.Payload.Unit
    | Reuse_draft -> Ui.Event.Handler.Private.invoke on_reuse Ui.Event.Payload.Unit
    | Close -> Option.iter (fun handler ->
        Ui.Event.Handler.Private.invoke handler Ui.Event.Payload.Unit) on_close
    | Select_bot page -> on_edit.send (Pick_capture_bot page)
    | Reload_bots -> on_edit.send Reload_capture_bots
    | Open_bots -> on_edit.send Open_capture_bots
    | Bot_page page -> on_edit.send (Capture_bots_page page)
    | Close_bots -> on_edit.send Close_capture_bots
    | Attach source -> Option.iter (fun assets -> assets.on_attach source) assets
    | Remove_attachment token -> Option.iter (fun assets -> assets.on_remove token) assets
    | Edit_attachment token -> Option.iter (fun assets -> assets.on_edit token) assets)
;;

let recovered_draft_message =
  "Save interrupted. Cannot retry safely. Check graph; copy or reuse as new draft."
;;

let presentation_assets = Option.map (fun camera -> { Journal_composer_view.camera })

let capture_composer_props ~enabled ~bots ~camera (state : Root_navigation.t) =
  Option.map
    (fun capture ->
       let retry = Journal_capture.can_retry capture in
       let reuse_draft = Journal_capture.can_reuse_interrupted capture in
       let asset_rejected = Journal_capture.asset_rejected capture in
       let error =
         if reuse_draft && not asset_rejected
         then Some recovered_draft_message
         else
           match Option.map capture_failure_message (composer_error state Timeline_composer) with
           | Some message -> Some message
           | None ->
             (match Journal_capture.phase capture with
              | Failed message -> Some message
              | Editing | Saving -> None)
       in
       ({ Journal_composer_view.kind = Capture
        ; capture
        ; saving = Journal_capture.phase capture = Journal_capture.Saving
        ; enabled
        ; error
        ; assets = presentation_assets camera
        ; bots
        ; retry
        ; reuse_draft
        ; image_editing = String.equal state.environment.platform "ios"
        } : Journal_composer_view.props))
    state.direct_capture
;;

let append_composer_props ~enabled ~composer_error ~camera
    (routes : Journal_routes.t) =
  Option.bind (Journal_routes.detail routes) (fun detail ->
    Option.map
      (fun capture ->
         let retry = Journal_detail.can_retry detail in
         let reuse_draft = Journal_detail.can_reuse_child_draft detail in
         let asset_rejected =
           Option.exists Journal_capture.asset_rejected
             (Journal_detail.child_capture detail)
         in
         let error =
           if reuse_draft && not asset_rejected
           then Some recovered_draft_message
           else
             match Journal_detail.mode detail with
             | Failed message -> Some message
             | _ when Journal_detail.child_error detail <> None ->
               Journal_detail.child_error detail
             | _ -> composer_error
         in
         ({ Journal_composer_view.kind = Append
          ; capture
          ; saving = Journal_detail.mode detail = Journal_detail.Saving_child
          ; enabled
          ; error
          ; assets = presentation_assets camera
          ; bots = None
          ; retry
          ; reuse_draft
          ; image_editing = false
          } : Journal_composer_view.props))
      (Journal_detail.child_capture detail))
;;

let composer_content =
  composer_view ~render:Journal_composer_view.content ~on_close:None
;;

let composer_page ~on_close =
  composer_view ~render:Journal_composer_view.page ~on_close:(Some on_close)
;;

let filters_page state dispatch filter_draft =
  let open Timeline_filter in
  let actions = ref [] in
  let button ?(selected = false) id label action : Yojson.Safe.t =
    actions := (id, action) :: !actions;
    `Assoc [ "id", `String id; "label", `String label; "selected", `Bool selected ]
  in
  let choice id label selected action = button ~selected id label (Edit_filters action) in
  let time = draft_time filter_draft in
  let custom_time = match time with
    | Custom _ -> time
    | Preset Past_14_days -> Custom { count_text = "14"; unit_ = Days }
    | Preset Past_3_months -> Custom { count_text = "7"; unit_ = Days }
  in
  let range = match validate_draft_time time, state.calendar with
    | Ok time, Some calendar ->
      (try Some (Journal_filter_date.resolve_days time ~today:(Journal_calendar.local_day calendar))
       with Invalid_argument _ -> None)
    | _ -> None
  in
  let statuses =
    Rrbvec.to_seq state.task_catalog.items
    |> Seq.map (fun (status : Logseq_db_types.Graph_types.task_status_definition) -> status.uuid, status.title)
    |> List.of_seq
  in
  let selected_statuses = draft_statuses filter_draft in
  let statuses = statuses @ List.filter_map (fun id ->
    if List.mem_assoc id statuses then None else Some (id, "Unavailable status · " ^ Uuid.to_string id)) selected_statuses in
  let options = List.map (fun (id, title) ->
    choice ("status-" ^ Uuid.to_string id) title (List.mem id selected_statuses) (Toggle_status id)) statuses in
  let times = List.map (fun (id, label, control, selected) -> choice id label selected (Set_time control))
    [ "fortnight", "14 days", Preset Past_14_days, time = Preset Past_14_days
    ; "quarter", "3 months", Preset Past_3_months, time = Preset Past_3_months
    ; "custom", "Custom", custom_time, (match time with Custom _ -> true | _ -> false) ] in
  let custom = match time with
    | Custom { count_text; unit_ } ->
      let units = List.map (fun (id, label, unit_choice) ->
        choice id label (unit_choice = unit_) (Set_time (Custom { count_text; unit_ = unit_choice })))
        [ "days", "days", Days; "weeks", "weeks", Weeks ] in
      `Assoc [ "count", `String count_text; "units", `List units ]
    | Preset _ -> `Null
  in
  let selected_tags = draft_tags filter_draft in
  let picker = state.filter_tag_picker in
  let selected = List.map (fun id ->
    let title = List.assoc_opt id picker.labels
      |> Option.value ~default:("Unavailable tag · " ^ Uuid.to_string id) in
    choice ("selected-tag-" ^ Uuid.to_string id) ("#" ^ title) true (Toggle_tag id)) selected_tags in
  let results, tag_message = match picker.page with
    | Tag_loading -> [], Some "Searching tags…"
    | Tag_failed message -> [ button "retry-tags" "Retry tag search" Retry_filter_tags ], Some message
    | Tag_results { items; next } ->
      let rows = List.filter_map (fun (tag : Logseq_db_types.Graph_types.tag_summary) ->
        if List.mem tag.uuid selected_tags then None
        else Some (button ("pick-tag-" ^ Uuid.to_string tag.uuid) tag.title (Pick_filter_tag tag))) items in
      rows @ (if Option.is_some next then [ button "more-tags" "Next tags" More_filter_tags ] else []),
      (if rows = [] && Option.is_none next then Some "No matching tags" else None)
  in
  let date_range = match range with
    | Some (Some (first, last)) -> `List [ `Int first; `Int last ]
    | Some None | None -> `Null
  in
  let enabled = state.filters_restored && Option.is_some range in
  let payload = Yojson.Safe.to_string (`Assoc
    [ "mode", `String "filter-overlay"; "enabled", `Bool enabled
    ; "sheetEpoch", `Int picker.sheet_epoch
    ; "filterNames", `List (List.map (fun name -> `String name) (entry state.filters).names)
    ; "choices", `Assoc [ "tags", `List selected; "statuses", `List options
                        ; "times", `List times; "results", `List results ]
    ; "filterError", Option.fold ~none:`Null ~some:(fun text -> `String text) state.filter_error
    ; "custom", custom; "dateRange", date_range; "text", `String picker.prefix
    ; "message", Option.fold ~none:`Null ~some:(fun text -> `String text) tag_message ]) in
  let on_event event =
    let raw = event.Journal_lui_native.payload in
    if event.event_id = picker.sheet_epoch then match raw with
    | "cancel" -> dispatch.send (Close_filters event.event_id)
    | "name" -> dispatch.send (Reset_filter_error event.event_id)
    | "reset" -> dispatch.send (Edit_filters Reset)
    | "apply" when enabled -> dispatch.send (Submit_filters (event.event_id, Apply))
    | _ when enabled && String.starts_with ~prefix:"save:" raw ->
      dispatch.send (Submit_filters (event.event_id, Save_as (String.sub raw 5 (String.length raw - 5))))
    | _ when String.starts_with ~prefix:"delete:" raw ->
      dispatch.send (Submit_filters (event.event_id, Delete (String.sub raw 7 (String.length raw - 7))))
    | _ when String.starts_with ~prefix:"search:" raw ->
      dispatch.send (Edit_filter_tag_text (String.sub raw 7 (String.length raw - 7)))
    | _ when String.starts_with ~prefix:"count:" raw ->
      (match time with
       | Custom { unit_; _ } ->
         let count_text = String.sub raw 6 (String.length raw - 6) in
         dispatch.send (Edit_filters (Set_time (Custom { count_text; unit_ })))
       | Preset _ -> ())
    | _ -> Option.iter dispatch.send (List.assoc_opt raw !actions)
  in
  payload, on_event
;;

let timeline_empty_state ~filters ~active_name ~interactive ~capture_enabled
      ~on_clear ~on_capture =
  let open Timeline_filter in
  let applied = applied filters in
  let action ~enabled ~id ~title on_press =
    V.button ~style:Prominent ~enabled ~on_press ~child:(V.text title) ()
    |> V.with_test_id (Ui.Test_id.string id)
  in
  let title, symbol, description, action =
    if active_count applied > 0 || Option.is_some active_name then (
      let count label plural items =
        match List.length items with
        | 0 -> None
        | 1 -> Some ("1 " ^ label)
        | n -> Some (Printf.sprintf "%d %s" n plural)
      in
      let time = match time applied with
        | Preset_time Past_14_days -> "Past 14 days"
        | Preset_time Past_3_months -> "Past 3 months"
        | Custom_time (n, unit_) ->
          Printf.sprintf "Past %d %s" n
            (match unit_, n with Days, 1 -> "day" | Days, _ -> "days"
             | Weeks, 1 -> "week" | Weeks, _ -> "weeks")
      in
      let summary = List.filter_map Fun.id
        [ active_name; count "tag" "tags" (tags applied)
        ; count "status" "statuses" (statuses applied); Some time ] in
      "No entries match your filters", "slider.horizontal.3",
      String.concat " · " summary,
      action ~enabled:interactive ~id:"journal-empty-clear-filters"
        ~title:"Clear filters" on_clear)
    else
      "No recent journal entries", "book", "Write an entry to start your journal.",
      action ~enabled:(interactive && capture_enabled) ~id:"journal-empty-write"
        ~title:"Write an entry" on_capture
  in
  let centered_action =
    V.of_lui (Lui_elements.row ~main:`center [ Ui.mount action ])
  in
  V.content_unavailable
    ~label:(V.label ~title:(V.text title) ~icon:(V.symbol ~name:symbol ()) ())
    ~description:(V.text description) ~actions:centered_action ()
;;

let timeline_page
      ~status_name
      ~account_user_id
      ~header_signal
      ~timeline_store
      ~on_region
      ~render_source
      ~render_title
      ~render_row_media
      ~platform
      ~graph_generation
      ~on_scroll_completed
      ~destination
      ~favorites
      ~on_select_destination
      ~on_favorites_visible_range
      ~on_favorites_retry
      ~timeline_state
      ~current_day
      ~loading
      ~graph_error
      ~sync_error
      ~sync_phase
      ~day_presentation
      ~capture_enabled
      ~on_capture_event
      ~capture_expanded
      ~on_scroll_down
      ~on_visible_range
      ~on_retry_day
      ~on_open_block
      ~on_open_code
      ~on_open_favorite
      ~delete_enabled
      ~actions_enabled
      ~interaction_enabled
      ~on_status
      ~on_delete
      ~on_copy
      ~on_copy_reference
      ~on_copy_favorite
      ~on_copy_favorite_reference
      ~error_info_available
      ~on_error_info
      ~account_menu_available
      ~filters
      ~cache_reset_available
      ~on_account_action
  =
  let filter_count = Timeline_filter.active_count (Timeline_filter.applied filters) in
  let { Timeline_filter.names = filter_names; active_name } = Timeline_filter.entry filters in
  let clear_filters = Submit_filters (graph_generation, Clear) in
  let timeline () =
    on_region "timeline";
    match graph_error with
    | Some message ->
      graph_unavailable_view
        ~message
        ~on_details:(if error_info_available then Some on_error_info else None)
        ~on_diagnostics:(bind_action on_account_action Open_diagnostics)
        ~on_choose_graph:None
      |> V.Body.static
    | None when loading ->
      V.empty ()
      |> V.with_test_id (Ui.Test_id.string "journal-timeline")
      |> V.Body.static
    | None ->
      let empty_state =
        timeline_empty_state ~filters ~active_name ~interactive:interaction_enabled
          ~capture_enabled
          ~on_clear:(bind_action on_account_action clear_filters)
          ~on_capture:(bind_action on_capture_event Open_capture)
      in
      Journal_timeline.view
        ~status_name
        ?account_user_id
        ?current_day
        ?store:timeline_store
        ?on_sync:(if interaction_enabled then Some (bind_action on_account_action Begin_online_recovery) else None)
        ~empty_state
        ~on_region
        ~render_source
        ~render_title:(render_title Journal_model.Title.Bracketed)
        ~render_media:render_row_media
        ~state:timeline_state
        ~day_presentation
        ~delete_enabled
        ~actions_enabled:(actions_enabled && interaction_enabled)
        ~on_status
        ~on_delete
        ~on_copy
        ~on_copy_reference
        ~on_visible_range
        ~on_retry_day
        ~on_scroll_completed
        ~on_open_block
        ~on_open_code
        ()
  in
  let favorites_selected = destination = Journal_routes.Favorites in
  let content =
    if favorites_selected
    then (
      on_region "favorites";
      favorites_view
        ~render_title:(render_title Journal_model.Title.Expanded)
        ~state:favorites
        ~actions_enabled:interaction_enabled
        ~on_visible_range:on_favorites_visible_range
        ~on_retry:on_favorites_retry
        ~on_open_favorite
        ~on_copy:on_copy_favorite
        ~on_copy_reference:on_copy_favorite_reference)
    else timeline ()
  in
  let filter_control =
    if favorites_selected then None else
    let payload = Yojson.Safe.to_string (`Assoc
      [ "filterNames", `List (List.map (fun name -> `String name) filter_names)
      ; "filterActiveName", Option.fold ~none:`Null ~some:(fun name -> `String name) active_name
      ; "mode", `String "filter-trigger"; "level", `Int filter_count
      ; "filterOwner", `Int graph_generation; "enabled", `Bool interaction_enabled ]) in
    Some (V.of_lui (Journal_lui_native.mount ~key:"journal-filters" ~payload ~children:[]
      ~on_event:(fun event ->
        let owner = event.Journal_lui_native.event_id in
        let raw = event.payload in
        if owner = graph_generation then
          match raw with
          | "open" -> on_account_action.send Open_filters
          | "clear" -> on_account_action.send clear_filters
          | _ when String.starts_with ~prefix:"select:" raw ->
            on_account_action.send (Submit_filters (owner, Select (String.sub raw 7 (String.length raw - 7))))
          | _ -> ())
      Journal_lui_native.chrome_identifier))
  in
  let destination_action index =
    Ui.Event.Handler.create (fun _ ->
      Ui.Event.Handler.Private.invoke on_select_destination (Ui.Event.Payload.Int64 index))
  in
  let header =
    match header_signal with
    | None -> Journal_header.view
    | Some presentation_signal -> Journal_header.reactive_view ~presentation_signal
  in
  header
    ~platform
    ~key:(Ui.Key.string ("journal-root:" ^ string_of_int graph_generation))
    ~context:
      (match destination with
       | Journal_routes.Journals -> Journal_header.Context.journals
       | Favorites -> Journal_header.Context.favorites)
    ~sync_phase
    ~sync_error
    ~on_error_info:
      (if error_info_available || Option.is_some header_signal
       then Some on_error_info
       else None)
    ~on_account_action:
      (if account_menu_available
       then
         Some
           (fun (action : Journal_header.account_action) ->
             on_account_action.send
               (match action with
                | Open_settings -> Open_settings
                | Open_diagnostics -> Open_diagnostics
                | Switch_graph -> Switch_graph
                | Open_feature_demos -> Open_feature_demos
                | Request_local_cache_reset -> Request_local_cache_reset
                | Sign_out -> Sign_out))
       else None)
    ~local_deletion_available:cache_reset_available
    ~filter_control
    ~on_journals:(destination_action 0L)
    ~on_favorites:(destination_action 1L)
    ~on_capture:(bind_action on_capture_event Open_capture)
    ~scroll_visible:(Journal_timeline_state.jump_down_available timeline_state)
    ~on_scroll_down
    ~capture_enabled
    ~capture_expanded
    ~body:content
;;

let worker_error_detail_value = function
  | Logseq_db_worker.Error.Detail_string value -> value
  | Detail_int value -> Int64.to_string value
  | Detail_bool value -> string_of_bool value
  | Detail_uuid value -> Logseq_db_types.Graph_types.Uuid.to_string value
  | Detail_strings values -> String.concat ", " values
  | Detail_uuids values ->
    values |> List.map Logseq_db_types.Graph_types.Uuid.to_string |> String.concat ", "
;;

let error_info_page ~sync_error ~operation_failure occurrences dispatch =
  let labeled_row label value = Presentation.labeled label (V.text value) in
  let cause_row label (cause : Logseq_db_worker.Error.cause) =
    let code = Option.fold ~none:"" ~some:(fun value -> " · " ^ value) cause.code in
    V.column
      [ V.text
          ~style:(Ui.Style.Text_style.create ~font_weight:Semi_bold ())
          (Printf.sprintf
             "%s · %s%s"
             (Logseq_db_worker.Error.component_string cause.component)
             cause.operation
             code)
      ; secondary_text cause.message
      ]
    |> Presentation.labeled label
    |> V.semantics
         ~properties:
           (Ui.Semantics.create
              ~label:
                (Printf.sprintf
                   "%s, %s, %s"
                   label
                   (Logseq_db_worker.Error.component_string cause.component)
                   cause.message)
              ())
  in
  let card (occurrence : worker_error_occurrence) =
    let error = occurrence.error in
    let trace = Logseq_db_worker.Error.trace error in
    let status = if occurrence.active then "Active" else "Resolved" in
    let metadata =
      [ Some ("Operation", occurrence.operation)
      ; Option.map (fun phase -> "Request phase", phase) occurrence.phase
      ; Option.map
          (fun request_id ->
             "Request ID", Logseq_db_types.Graph_types.Uuid.to_string request_id)
          occurrence.request_id
      ; Some ("Graph generation", string_of_int occurrence.graph_generation)
      ; Option.map
          (fun graph_id ->
             "Graph ID", Logseq_db_types.Graph_types.Uuid.to_string graph_id)
          occurrence.graph_id
      ; Option.map (fun label -> "Observed at", label) occurrence.occurred_at_label
      ]
      |> List.filter_map Fun.id
    in
    let details =
      Logseq_db_worker.Error.details error
      |> List.map (fun (detail : Logseq_db_worker.Error.detail) ->
        detail.name, worker_error_detail_value detail.value)
    in
    let causes =
      List.mapi
        (fun index cause -> cause_row ("Context " ^ string_of_int (index + 1)) cause)
        trace.contexts
      @ [ cause_row "Origin" trace.origin ]
      @
      if trace.truncated
      then [ labeled_row "Causal trace" "Earlier outer contexts were truncated." ]
      else []
    in
    Presentation.section
      ~key:(Ui.Key.int64 occurrence.sequence)
      (Logseq_db_worker.Error.code_string (Logseq_db_worker.Error.code error))
      ([ V.text (Logseq_db_worker.Error.message error)
       ; labeled_row ("Occurrence " ^ Int64.to_string occurrence.sequence) status
       ]
       @ List.map (fun row -> labeled_row (fst row) (snd row)) metadata
       @ List.map (fun row -> labeled_row (fst row) (snd row)) details
       @ causes)
    |> V.with_test_id
         (Ui.Test_id.string
            ("journal-worker-error-" ^ Int64.to_string occurrence.sequence))
  in
  let rows =
    match occurrences with
    | [] when Option.is_none operation_failure && Option.is_none sync_error ->
      [ secondary_text "No worker errors observed." ]
    | occurrences -> List.map card occurrences
  in
  let operation =
    match operation_failure with
    | None -> []
    | Some (title, message, recovery) ->
      [ Presentation.section title [ V.text message; V.text recovery ] ]
  in
  let sync =
    match sync_error with
    | None -> []
    | Some message -> [ V.feedback_banner ~kind:`error ~message () ]
  in
  Presentation.form (sync @ operation @ rows)
  |> dismiss_toolbar
       ~test_id:"journal-error-info-close"
       ~command:Close_error_info
       dispatch
  |> V.Body.with_test_id (Ui.Test_id.string "journal-error-info-page")
;;

let diagnostics_page ?(errors = []) ~snapshot ~(graph : Logseq_db_worker.graph_state)
      ~admission ~offline ~uploads diagnostics dispatch =
  Journal_diagnostics_view.view
    { snapshot; graph; admission; diagnostics
    ; application_errors = application_error_rows errors
    ; offline; uploads
    }
    ~on_retry:(fun operation ->
      bind_action dispatch (Retry_attachment_upload (graph.generation, operation)))
    ~on_logs:(fun () -> dispatch.send (Load_logs Latest))
    ~on_refresh:(bind_action dispatch Open_diagnostics)
    ~on_close:(bind_action dispatch Close_diagnostics)
;;

module Cache_confirmation = struct
  let local_cache ~token ~graph_name dispatch body =
    let request =
      Option.map
        (fun token ->
           V.Confirmation.request
             ~token
             ~title:"Delete local copy?"
             ~message:
               (Printf.sprintf
                  "Remove “%s” from this device only.\n\n\
                   Unsynced changes, drafts, and attachments on this device will be \
                   lost.\n\n\
                   Your cloud copy will be kept. You can download it again."
                  graph_name)
             [ V.Confirmation.action ~key:"cancel" ~title:"Cancel" ~role:Cancel ()
             ; V.Confirmation.action
                 ~key:"delete"
                 ~title:"Delete local copy"
                 ~role:Destructive
                 ()
             ])
        token
    in
    V.Confirmation.alert
      ~key:(Ui.Key.string "local-cache-confirmation")
      ~request
      ~on_response:dispatch.native
      body
    |> V.with_test_id (Ui.Test_id.string "local-cache-reset-confirmation")
  ;;
end

let copy_feedback_text scope (feedback : detail_copy_feedback) =
  if feedback.copy_scope <> scope
  then None
  else
    Some
      (match feedback.copy_format, feedback.copy_phase with
       | Subtree, Copying -> "Copying block and descendants…"
       | Subtree, Copied -> "Copied block and descendants"
       | Block_reference, Copying -> "Copying block reference…"
       | Block_reference, Copied -> "Copied block reference"
       | Code, Copying -> "Copying code…"
       | Code, Copied -> "Copied code"
       | _, Copy_failed_detail message -> "Copy failed: " ^ message)
;;

let code_reader_page ~platform ~copy_enabled ~copy_feedback ~on_copy ~text ~language =
  let code =
    `Assoc
      (("text", `String text)
       :: (match language with
           | Some value -> [ "language", `String value ]
           | None -> []))
  in
  let payload =
    Yojson.Safe.to_string (`Assoc [ "mode", `String "code-reader"; "code", code ])
  in
  let content =
    V.of_lui
      (Journal_lui_native.mount ~key:"code-reader" ~payload ~children:[]
         Journal_lui_native.chrome_identifier)
    |> V.Body.static
  in
  content
  |> Journal_header.detail
       ~platform
       ~title:"Code"
       ~scroll_visible:false
       ~capture_available:false
       ~capture_enabled:false
       ~on_copy
       ~copy_enabled
       ~copy_feedback
       ~on_capture:(Ui.Event.Handler.create (fun _ -> ()))
       ~on_scroll_down:(Ui.Event.Handler.create (fun _ -> ()))
;;

let detail_page ~media_store ?(on_region = fun _ -> ()) ~state ~on_scroll_completed dispatch =
  let detail = Journal_routes.detail state.routes in
  let preview_roots =
    Option.fold ~none:[]
      ~some:(fun detail ->
        List.filter_map
          (function
            | Journal_detail.Block { block; _ } ->
              Some (Journal_model.id block, Journal_model.asset_file_type block)
            | More _ -> None)
          (Journal_detail.rows detail))
      detail
  in
  let scope = Detail_outline.scope state.routes in
  let media_scope = media_presentation_scope state ~detail:true in
  let sources = state.reference_sources in
  let content : Journal_detail_view.content =
    match detail with
    | Some detail -> Ready detail
    | None ->
      (match Journal_routes.route state.routes with
       | Detail_loading -> Loading (Journal_routes.loading_indicator state.routes)
       | Missing_detail -> Missing
       | Failed_detail message -> Failed message
       | Detail | Timeline -> Empty)
  in
  let props : Journal_detail_view.props =
    { content; scope
    ; enabled = state.write_enabled && state.pending_delete = None && state.pending_status = None
    ; copy_enabled = state.graph_ready && Option.is_some detail
    ; copy_feedback = Option.bind state.detail_copy_feedback (copy_feedback_text scope)
    ; import_request = Journal_asset_import.file_request ~id:0
    ; import_completion = state.import_completion
    ; render_title = Journal_model.Title.render ~reference_style:Linked
        ~lookup:(fun id -> Reference_sources.find_opt id sources)
    ; status_name = task_status_name state
    ; platform = state.environment.platform
    ; composer_open = state.modal = Append_sheet
    }
  in
  let local command = dispatch.send (Detail_action (scope, command)) in
  Journal_detail_view.view props
    ~render_media:(fun ~known_images ~title ~root child ->
      Journal_media_view.view ~store:media_store ~on_region ~scope:media_scope
        ~known_images ~preview_roots ~title ~root
        ~on_event:(fun event -> dispatch.send (Media (media_scope, event))) child)
    ~on_scroll_completed
    ~on_action:(function
      | Append -> local Open_append
      | Open_block id -> local (Detail_open id)
      | Open_code id -> local (Detail_open_code id)
      | Delete_block id -> local (Detail_delete id)
      | Copy_block id -> local (Copy_block (Subtree, id))
      | Copy_reference id -> local (Copy_block (Block_reference, id))
      | Load_more id -> local (Detail_more id)
      | Toggle_bot_reply id -> local (Detail_toggle_bot_reply id)
      | Retry -> local Detail_retry
      | Visible_range (first, last) ->
        local (Detail_visible_range (first, last));
        dispatch.send (Media_range (media_scope, first, last))
      | Bottom_changed value -> local (Detail_bottom_changed value)
      | Jump_bottom -> local Detail_jump_bottom
      | Import_asset payload -> local (Import_asset payload))
;;

let manager_picker_live state : Journal_manager_view.picker_live =
  let open Journal_manager_view in
  let status = match state.local_copy_deleting, state.local_copy_check, state.local_copy_message with
    | Some _, _, _ -> Working "Deleting local copy…"
    | _, Some _, _ -> Working "Checking local copy…"
    | _, _, Some (Ok message) -> Notice message
    | _, _, Some (Error message) -> Problem { message; retry_refresh = false }
    | _ -> (match state.manager with
      | Some manager when manager.startup.catalog_loading -> Working "Refreshing graphs…"
      | Some manager -> (match manager.last_error with
        | Some message ->
          Problem { message; retry_refresh = manager.startup.failure = Some During_catalog }
        | None -> Idle)
      | None -> Idle) in
  let copies = state.local_copies in
  { residents=(match state.manager with None->[] | Some m->
      let ids=if m.resident_graphs=[] then Option.to_list m.selected_graph else m.resident_graphs in
      List.map Logseq_db_types.Graph_types.Uuid.to_string ids)
  ; replacement=state.resident_replacement
  ; status
  ; authenticated = Option.exists (fun manager -> manager.Graph_service.startup.authenticated) state.manager
  ; checking = Option.is_some state.local_copy_check
  ; deleting = state.local_copy_deleting
  ; presence = (fun id -> Local_copies.find_opt id copies)
  }
;;

let manager_props state dispatch : Journal_manager_view.props =
  let can_choose_graph =
    Option.fold ~none:false ~some:(fun (snapshot : Graph_service.snapshot) ->
      (snapshot.startup.authenticated || snapshot.startup.local_access=Graph_service.Local_available || snapshot.catalog<>[])
      && Option.is_some snapshot.selected_graph && Option.is_none snapshot.local_deletion) state.manager in
  let busy ?value ?(allow_graph_selection = false) _title message =
    Journal_manager_view.Busy
      { loading = Journal_startup.Presentation.loading_indicator state.startup_presentation
      ; initial = Journal_startup.Presentation.initial_attempt state.startup_presentation
      ; active = Journal_startup.Presentation.foreground state.startup_presentation
      ; value; message; choose_graph = allow_graph_selection && can_choose_graph } in
  let graph_picker (snapshot : Graph_service.snapshot) =
    Journal_manager_view.Picker
      { graphs = state.graph_catalog; selected_graph = snapshot.selected_graph
      ; live = manager_picker_live state } in
  let unlock error =
    let error = match Unlock_presentation.error state.unlock with Some _ as error -> error | None -> error in
    let pending = Unlock_presentation.pending state.unlock in
    let challenge_ready = Unlock_presentation.challenge_ready state.unlock in
    let graph_name =
      Option.bind state.manager (fun snapshot ->
        Option.bind snapshot.selected_graph (fun selected ->
          List.find_opt (fun (graph : Graph_service.graph) ->
            Logseq_db_types.Graph_types.Uuid.equal graph.graph_id selected) snapshot.catalog))
      |> Option.map (fun (graph : Graph_service.graph) -> graph.name)
      |> Option.value ~default:"Encrypted graph" in
    Journal_manager_view.Unlock
      { graph_name; password = state.e2ee_password; pending; challenge_ready; error } in
  let presentation = Journal_startup.Presentation.screen state.startup_presentation in
  match presentation, state.manager with
  | Account_failure, _ -> Account_failure
  | Interaction { phase=Signed_out; _ }, None -> Signed_out
  | _, None -> busy "Loading journal" ""
  | _, Some snapshot ->
    let startup = match presentation with
      | Interaction startup -> startup
      | _ -> Journal_startup.derive ~snapshot ~graph:state.graph_state in
    (match startup.phase with
     | _ when state.graph_picker_open -> graph_picker snapshot
     | _ when Unlock_presentation.pending state.unlock -> unlock None
     | Awaiting_selection -> graph_picker snapshot
     | Awaiting_e2ee_password -> unlock None
     | Failed when Option.fold ~none:false
         ~some:(fun (error : Journal_startup.startup_error) -> error.recovery = Some Submit_e2ee_password)
         startup.error ->
       unlock (Option.map (fun (error : Journal_startup.startup_error) -> error.message) startup.error)
     | Signed_out when presentation=Waiting -> busy ~allow_graph_selection:true "Loading journal" ""
     | Signed_out -> Signed_out
     | Loading_catalog -> busy ~allow_graph_selection:true "Loading your graphs" ""
     | _ when Option.is_some state.graph_error && state.graph_state.phase = Graph_open
         && state.graph_state.generation = snapshot.startup.graph_generation
         && Option.equal Logseq_db_types.Graph_types.Uuid.equal state.graph_state.graph_id snapshot.selected_graph ->
       Graph_unavailable (graph_unavailable_view
         ~message:(graph_error_message (Option.get state.graph_error))
         ~on_details:(if state.worker_errors=[] then None else Some (bind_action dispatch Open_error_info))
         ~on_diagnostics:(bind_action dispatch Open_diagnostics)
         ~on_choose_graph:(Some (bind_action dispatch Switch_graph)))
     | Ready -> busy ~allow_graph_selection:true "Opening journal" ""
     | Restoring_local -> busy ~allow_graph_selection:true "Restoring your graph" ""
     | Deleting_local ->
       busy "Deleting the local copy" ""
     | Bootstrapping ->
       let value, message = match state.bootstrap_progress with
         | None -> None, "Preparing the local mirror"
         | Some progress ->
           let value = Option.bind progress.Graph_service.total_bytes (fun total ->
             if total <= 0L || progress.received_bytes < 0L then None
             else Some (Float.min 1. (Int64.to_float progress.received_bytes /. Int64.to_float total))) in
           value, Printf.sprintf "Downloaded %Ld bytes" progress.received_bytes in
       busy ?value ~allow_graph_selection:true "Downloading graph" message
     | Failed ->
       let message, recovery = match startup.error with
         | None -> "Unable to open graph", None
         | Some error -> error.message, error.recovery in
       let recovery : Journal_manager_view.recovery option = match recovery with
         | Some Refresh_catalog -> Some Refresh
         | Some Retry_graph_open -> Option.map (fun id ->
             Journal_manager_view.Retry_local (Logseq_db_types.Graph_types.Uuid.to_string id)) snapshot.selected_graph
         | Some Begin_online_recovery -> Some (Recover_online
             (match snapshot.startup.local_access with
              | Graph_service.Local_unavailable Local_mirror_unavailable -> "Download graph"
              | Local_unavailable Local_key_unavailable -> "Recover encryption key"
              | _ -> "Retry"))
         | Some Submit_e2ee_password | Some Sign_in | None -> None in
       Failed { message; recovery
              ; choose_graph = Option.is_some snapshot.selected_graph && Option.is_none snapshot.local_deletion })
;;

let manager_page ?picker_signal state dispatch =
  let props = manager_props state dispatch in
  let submit_password =
    let editor = Journal_capture.session_id state.e2ee_password in
    Option.map (fun challenge -> Submit_e2ee_password (challenge, editor))
      (Unlock_presentation.advertised_challenge state.unlock)
  in
  let on_action = function
    | Journal_manager_view.Startup_retry -> dispatch.send Startup_retry
    | Refresh_catalog -> dispatch.send Refresh_catalog
    | Begin_online_recovery -> dispatch.send Begin_online_recovery
    | Remove_resident id -> dispatch.send (Remove_resident id)
    | Move_resident (index,direction) -> dispatch.send (Move_resident (index,direction))
    | Replace_resident id -> dispatch.send (Replace_resident id)
    | Cancel_replacement -> dispatch.send Cancel_resident_replacement
    | Select_graph id -> dispatch.send (Select_graph id)
    | Switch_graph -> dispatch.send Switch_graph
    | Close_picker -> dispatch.send Close_graph_picker
    | Visible_range (first, last) -> dispatch.send (Graph_picker_visible (first, last))
    | Request_local_copy_reset id -> dispatch.send (Request_graph_local_cache_reset id)
    | Sign_out -> dispatch.send Sign_out
    | Submit_password -> Option.iter dispatch.send submit_password
    | Edit_password edit -> Ui.Event.Handler.Private.invoke dispatch.native (Ui.Event.Payload.Text_edit edit)
    | Diagnostics -> dispatch.send Open_diagnostics in
  match props, picker_signal with
  | Journal_manager_view.Picker _, Some source ->
    V.of_lui (Lui_elements.scoped (fun context ->
      let picker_signal = Signal.map manager_picker_live source in
      Signal.on_dispose context.Lui_ui.ui_scope (fun () -> Signal.dispose_signal picker_signal);
      Ui.mount (Journal_manager_view.view ~picker_signal props ~on_action)))
    |> V.Body.static
  | _ -> Journal_manager_view.view props ~on_action
;;

let identity_sequence = ref 0L
let managed_sync_origin = ref "https://api.logseq.io"
let draft_support_directory = ref None

let fresh_identity () =
  identity_sequence := Int64.succ !identity_sequence;
  let entropy =
    Printf.sprintf "%f:%Ld:%d" (Unix.gettimeofday ()) !identity_sequence (Unix.getpid ())
    |> Digest.string
    |> Digest.to_hex
  in
  Printf.sprintf
    "%s-%s-4%s-8%s-%s"
    (String.sub entropy 0 8)
    (String.sub entropy 8 4)
    (String.sub entropy 13 3)
    (String.sub entropy 17 3)
    (String.sub entropy 20 12)
;;

let block_identity_state = ref Logseq_db_types.Squuid.empty
let block_identity_mutex = Mutex.create ()

let read_block_entropy () =
  let descriptor = Unix.openfile "/dev/urandom" [ Unix.O_RDONLY; Unix.O_CLOEXEC ] 0 in
  Fun.protect
    ~finally:(fun () -> Unix.close descriptor)
    (fun () ->
       let bytes = Bytes.create 16 in
       let rec read offset =
         if offset < Bytes.length bytes
         then (
           match Unix.read descriptor bytes offset (Bytes.length bytes - offset) with
           | 0 -> raise End_of_file
           | count -> read (offset + count)
           | exception Unix.Unix_error (Unix.EINTR, _, _) -> read offset)
       in
       read 0;
       bytes)
;;

let with_block_identity ?(entropy = read_block_entropy) ~creation_time ~f () =
  Mutex.lock block_identity_mutex;
  let identity =
    Fun.protect
      ~finally:(fun () -> Mutex.unlock block_identity_mutex)
      (fun () ->
         let random =
           try Ok (entropy ()) with
           | _ ->
             Error
               "Unable to create a block ID because device randomness is unavailable. \
                Your draft is kept; try saving again."
         in
         Result.bind random (fun random_bytes ->
           match
             Logseq_db_types.Squuid.next
               !block_identity_state
               ~timestamp_ms:(Journal_time.instant_unix_ms creation_time)
               ~random_bytes
           with
           | Ok (state, identity) ->
             block_identity_state := state;
             Ok identity
           | Error error ->
             let message =
               match error with
               | Timestamp_out_of_range ->
                 "The clock is outside the supported block ID range. Check your device \
                  date and try saving again."
               | Invalid_random_length _ ->
                 "OS randomness returned an invalid length. Try saving again."
               | Payload_exhausted ->
                 "Block IDs at the current timestamp are exhausted. Wait for the clock \
                  to advance and try saving again."
             in
             Error ("Unable to create a block ID. Your draft is kept. " ^ message)))
  in
  Result.map f identity
;;

let sibling_order value = Printf.sprintf "%012Ld" value

let media_key state =
  if state.graph_state.phase = Logseq_db_worker.Graph_open
  then Some (state.graph_state.generation, state.graph_state.graph_id)
  else None
;;

let upload_context state =
  if state.graph_state.phase = Logseq_db_worker.Graph_open
  then
    Option.map
      (fun graph -> state.graph_state.generation, graph)
      state.graph_state.graph_id
  else None
;;

type action =
  | Graph_update of Graph_service.timeline_scope * (state -> state * unit Effect.t)
  | Update of (state -> state * unit Effect.t)
  | Platform_response of int * (bytes, string) result
  | Environment_changed of Journal_environment.snapshot

module Action_dispatch = Journal_action_dispatch.Make (struct
    type t = action

    let show = function
      | Graph_update _ -> "Graph_update"
      | Update _ -> "Update"
      | Platform_response (tag, _) -> Printf.sprintf "Platform_response %d" tag
      | Environment_changed _ -> "Environment_changed"
    ;;

    let gen =
      QCheck.Gen.map
        (fun tag -> Platform_response (tag, Error "native.platform.cancelled"))
        (QCheck.Gen.int_bound 65535)
    ;;
  end)

type app_context =
  { app : (state, action) Lui_app.reducer_app
  ; pump : Journal_pump.t
  ; session : Worker_session.t
  ; diagnostic_log : Diagnostic_log.t
  ; send_action : action -> unit
  ; apply_platform : bytes -> unit Effect.t
  ; fail_platform : int -> string -> (int64 * int64) option -> unit
  ; running : bool ref
  ; unsubscribe_worker : unit -> unit
  ; retire_coordination : unit -> unit
  ; release_staging : unit -> unit
  }

let latest_patch = ref ""
let current_app : app_context option ref = ref None

let report_cleanup_warning message =
  try output_string stderr message; flush stderr with _ -> ()
;;

let dispose_context context =
  context.running := false;
  current_app := None;
  let warning operation error =
    let module D=Logseq_db_types.Failure_diagnostic in
    let detail=D.of_source ~operation:"closeDatabase" ~reason:"cleanupFailed" (Printexc.to_string error) in
    report_cleanup_warning ("journal: operation=" ^ operation ^ " " ^ D.message detail ^ "\n") in
  (try context.retire_coordination () with error -> warning "retireCoordination" error);
  context.unsubscribe_worker ();
  Diagnostic_log.close context.diagnostic_log;
  (try context.release_staging () with error -> warning "releaseDraftStaging" error);
  (try ignore (Lui_app.dispose context.app) with error -> warning "disposeApplication" error);
  Worker_session.release context.session Foreground_ui
;;

let decode_extension_values payload =
  let decode = function
    | `Assoc fields ->
      List.fold_left(fun result (key,value)->Result.bind result(fun map->
        let value=match value with
          | `String text->Ok(Lui_protocol.StringValue text)
          | `Bool flag->Ok(Lui_protocol.BoolValue flag)
          | `Int number->Ok(Lui_protocol.IntValue number)
          | `Float number->Ok(Lui_protocol.FloatValue number)
          | _->Error "invalid JSON value" in
        Result.map(fun value->Lui_protocol.String_map.add key value map)value))
        (Ok Lui_protocol.String_map.empty)fields
    | _->Error "Native event shape is invalid" in
  try Logseq_db_types.Json_codec.decode decode (Yojson.Safe.from_string payload)
  with Yojson.Json_error _->Error "Native event JSON syntax is invalid"
;;

let startup_scope state : Graph_service.startup_scope =
  match state.manager with
  | Some m -> {account_generation=m.startup.account_generation;presentation_generation=m.startup.presentation_generation}
  | None -> {account_generation=0;presentation_generation=0}
;;
let timeline_scope state : Graph_service.timeline_scope option =
  Option.bind state.manager (fun m -> Option.map (fun graph_id ->
    ({startup=startup_scope state;graph_id;graph_generation=m.startup.graph_generation} : Graph_service.timeline_scope)) m.selected_graph)
;;

let timeline_owner_of_scope (scope:Graph_service.asset_scope) : Graph_service.timeline_scope =
  {startup={account_generation=scope.account.account_generation;presentation_generation=scope.account.presentation_generation};
   graph_id=scope.graph_id;graph_generation=scope.graph_generation}
let runtime_owner_is_live state (owner:Graph_service.timeline_scope) =
  match state.manager with
  | None -> true
  | Some manager ->
    manager.startup.account_generation=owner.startup.account_generation
    && (if manager.resident_graphs=[] then
          manager.selected_graph=Some owner.graph_id && manager.startup.graph_generation=owner.graph_generation
        else List.mem owner.graph_id manager.resident_graphs
          && match List.find_opt (fun (scope:Graph_service.asset_scope)->scope.graph_id=owner.graph_id) manager.resident_scopes with
             | Some scope -> scope.graph_generation=owner.graph_generation
             | None -> true)
;;
let prune_resident_models state =
  let retained,drafts=Graph_drafts.fold(fun key saved (retained,drafts)->
    match timeline_scope saved with
    | Some owner when not(runtime_owner_is_live state owner) ->
      retained,Graph_drafts.add (Logseq_db_types.Graph_types.Uuid.to_string owner.graph_id)
        (interrupted_graph_draft saved) drafts
    | _ -> Graph_drafts.add key saved retained,drafts)
    state.resident_states (Graph_drafts.empty,state.graph_drafts) in
  {state with resident_states=retained;graph_drafts=drafts}
;;
let next_resident_owner state =
  Option.bind state.manager (fun manager->Option.bind manager.selected_graph (fun current->
    Option.bind (Root_navigation.next_graph ~current manager.resident_graphs) (fun id->
      List.find_opt (fun (scope:Graph_service.asset_scope)->scope.graph_id=id) manager.resident_scopes
      |> Option.map timeline_owner_of_scope)))
;;

let graph_switch_enabled state =
  Option.is_some(next_resident_owner state) && not state.graph_picker_open
  && Journal_routes.route state.routes=Timeline
  && Journal_routes.destination state.routes=Journal_routes.Journals
  && state.modal=No_modal && not state.asset_settings_open && state.graph_ready
;;

let start
      ~diagnostic_log
      ~on_view_region
      ~on_platform_request
      ~allow_test_token_challenges
      ~defer_host_apply
      ~calendar_sampler
      ~filter_preferences
      ~initial_asset_settings
      ~share_inbox
      ~session
      ~platform_code
      ~host_code
  : app_context
  =
  let client = Worker_session.client session in
  let reuse_initial_local_account = ref true in
  let filter_preferences = ref filter_preferences in
  let graph_filter_key id =
    String.lowercase_ascii (Logseq_db_types.Graph_types.Uuid.to_string id) in
  let save_filters id preferences =
    let key = graph_filter_key id in
    match Timeline_filter_preferences.commit ~persist:Journal_bridge.commit_timeline_filter
        !filter_preferences ~key preferences with
    | Some retained -> filter_preferences := retained; true
    | None -> false in
  let saved_filters id calendar =
    let open Timeline_filter in
    let invalid reason =
      Printf.eprintf "Invalid Timeline filter preferences for %s: %s\n%!" (graph_filter_key id) reason;
      initial_filters in
    match List.assoc_opt (graph_filter_key id) !filter_preferences with
    | None -> initial_filters
    | Some (`String text) ->
      (match Timeline_filter_preferences.decode text with
       | Error message -> invalid message
       | Ok preferences ->
         let filters = initialize_filters preferences in
         (try ignore (Journal_filter_date.resolve_days (time (applied filters)) ~today:(Journal_calendar.local_day calendar)); filters
          with Invalid_argument reason -> invalid reason))
    | Some _ -> invalid "Expected a text record" in
  let reset_timeline timeline ~today =
    let timeline = advance_timeline timeline Cancel_scroll in
    advance_timeline timeline (Reset { today })
  in
  let restore_filters ~switched state =
    match state.graph_state.graph_id, state.calendar with
    | Some id, Some calendar when switched || not state.filters_restored ->
      let filters = saved_filters id calendar in
      let restored = { state with filters_restored = true; filters } in
      let restored =
        if not state.filters_restored || Timeline_filter.applied filters = Timeline_filter.applied state.filters
        then restored
        else
          { restored with feed_loaded = false; feed_refresh = None
          ; timeline = reset_timeline state.timeline ~today:(Journal_calendar.local_day calendar)
          ; timeline_structure_revision = state.timeline_structure_revision + 1
          ; presented_feed_context = None } in
      let warning = match List.assoc_opt (graph_filter_key id) !filter_preferences with
        | Some (`String "") -> Some "The saved Timeline filters for this graph exceed the storage limit or are invalid."
        | None when List.mem_assoc "overflow" !filter_preferences ->
          Some "Some saved Timeline filters could not be loaded (64-graph storage limit or invalid startup data)."
        | _ -> None in
      Option.fold ~none:restored ~some:(fun message ->
        show_sync_error restored (Non_worker_sync_failure message)) warning
    | _ -> state in
  let pump = Journal_pump.create () in
  Journal_pump.set_wakeup pump Journal_bridge.wakeup;
  let running = ref true in
  let app_cell : (state, action) Lui_app.reducer_app option ref = ref None in
  (* ocaml-signal is single-threaded and [Signal.update] is not reentrant, so
     sends issued while an update is running (effects, edge callbacks,
     continuations) are queued and drained once the outer update finishes. *)
  let dispatch_state =
    match Action_dispatch.initial () with
    | Ok state -> ref state
  in
  let rec dispatch_action event =
    let transition = Action_dispatch.step !dispatch_state event in
    dispatch_state := transition.next;
    match transition.effects with
    | [] -> ()
    | effects ->
      List.iter
        (fun (Action_dispatch.Deliver action) ->
          Option.iter (fun app -> ignore (Lui_app.send app action : bool)) !app_cell)
        effects;
      dispatch_action Action_dispatch.Delivery_returned
  in
  let send_action action =
    if Option.is_some !app_cell then dispatch_action (Action_dispatch.Submit action)
  in
  let state_ref = ref initial_state in
  let filter_sheet_epoch = ref 0 in
  let processing_owner : Graph_service.timeline_scope option ref = ref None in
  let visible_owner : Graph_service.timeline_scope option ref = ref None in
  let preview_owner = ref None in
  let landed_owner = ref None in
  let presentation_enabled = ref true in
  let pending_change_notices = Hashtbl.create 3 in
  let graph_cells : ((unit -> unit -> unit) * (unit -> unit)) list ref = ref [] in
  let graph_ref make =
    let cell=ref(make ()) in
    graph_cells := !graph_cells @ [(fun () -> let value= !cell in fun () -> cell:=value),(fun () -> cell:=make ())];
    cell in
  let runtime_sessions = Hashtbl.create 3 in
  let runtime_owners = Hashtbl.create 3 in
  let retired_runtimes = Hashtbl.create 3 in
  let active_runtime = ref None in
  let owner_key (owner:Graph_service.timeline_scope) =
    Journal_ids.graph_page_key ~account:owner.startup.account_generation
      ~graph:owner.graph_id ~generation:owner.graph_generation in
  let resident_key id generation =
    Logseq_db_types.Graph_types.Uuid.to_string id ^ ":" ^ string_of_int generation
  in
  let graph_handoff_owner=ref None in
  let coordination_owner_allowed=ref(fun (_:Graph_service.timeline_scope)->true) in
  let runtime_owner_is_live state owner=
    runtime_owner_is_live state owner && !coordination_owner_allowed owner in
  let model_key state = Option.map (fun owner -> owner_key owner) (timeline_scope state) in
  let state_for_runtime key (owner:Graph_service.timeline_scope) =
    if model_key !state_ref = Some key then Some !state_ref
    else Graph_drafts.find_opt
      (resident_key owner.graph_id owner.graph_generation)
      !state_ref.resident_states
  in
  let snapshot_cells () = List.map (fun (save,_) -> save ()) !graph_cells in
  let save_runtime () = Option.iter (fun key ->
    match Hashtbl.find_opt retired_runtimes key with
    | Some(owner,_) -> Hashtbl.replace retired_runtimes key (owner,snapshot_cells ())
    | None -> Hashtbl.replace runtime_sessions key (snapshot_cells ())) !active_runtime in
  let activate_runtime owner = if !coordination_owner_allowed owner then (
    let key=owner_key owner in
    Hashtbl.replace runtime_owners key owner;
    if !active_runtime=None && !state_ref.graph_state.graph_id=Some owner.graph_id
       && !state_ref.graph_state.generation=owner.graph_generation then (
      active_runtime:=Some key;save_runtime ())
    else if !active_runtime<>Some key then (
      save_runtime ();
      (match Hashtbl.find_opt runtime_sessions key with
       | Some restore -> List.iter (fun restore -> restore ()) restore
       | None -> List.iter (fun (_,reset)->reset ()) !graph_cells);
      active_runtime:=Some key)) in
  let current_owner () = match !processing_owner with Some _ as owner->owner | None->timeline_scope !state_ref in
  let run_owned owner build = match owner with
    | None -> Effect.run (build ())
    | Some owner -> send_action (Graph_update (owner,fun state->state,(fun ()->Effect.run (build ())))) in
  let set_state transition : unit Effect.t =
    let owner=current_owner () in
    fun () -> match owner with
      | None -> send_action (Update (fun state->transition state,Effect.ignore))
      | Some owner -> send_action (Graph_update (owner,fun state->transition state,Effect.ignore))
  in
  let set_state_and_effect transition : unit Effect.t =
    let owner=current_owner () in
    fun () -> match owner with None->send_action (Update transition)
      | Some owner->send_action (Graph_update (owner,transition))
  in
  let set_state_ref = ref None in
  set_state_ref := Some set_state;
  (* Platform requests are fire-and-forget: the host replies on the
     [platform_response] hook, or reports a failed request through
     [platform_failure]; both resolve the continuation registered under the
     matching response tag. *)
  let platform_requests =
    Journal_platform_requests.create
      ~emit:(fun request ->
        on_platform_request request;
        Journal_bridge.platform_request (Bytes.to_string request))
      ~enqueue:(Journal_pump.enqueue pump)
      ~is_running:(fun () -> !running)
      ~current_scope:(fun () -> startup_scope !state_ref)
      ~send_response:(fun tag result -> send_action (Platform_response (tag,result)))
      ~decode_failure:(fun reason -> send_action (Update (fun state ->
        report_ui_error state ~operation:"decodePlatformRequest" ~phase:"native"
          ~message:(Journal_bridge.platform_failure_message reason),Effect.ignore)))
  in
  let platform_request request ~f : unit Effect.t =
    let owner=current_owner () in
    fun () -> Journal_platform_requests.emit platform_requests
      ~on_result:(fun result -> run_owned owner (fun () -> f result)) request
  in
  let module Wc = Journal_worker_coordination.Worker_api in
  let module Coordination = Journal_worker_coordination.Worker_pure_coordinator in
  let module Coordination_host = Journal_worker_coordination_host in
  let module Copy = Journal_pure_copy in
  let copy_state = ref (Result.get_ok (Copy.initial ())) in
  let copy_owner = ref None in
  let copy_sequence = ref 0L in
  let termination_in_flight = ref false in
  let copy_poll : (Coordination.view -> unit) option ref = ref None in
  let copy_cancel : (unit -> unit) option ref = ref None in
  let coordination_host = ref None in
  let coordination_host_id = ref None in
  let coordination_account : string option option ref = ref None in
  let coordination_sdk_seen = ref false in
  let retired_coordination_hosts = ref Rrbvec.empty in
  let coordination_lifecycle_changed = ref(fun()->()) in
  let account_lifecycle =
    match Account_pure_lifecycle.initial () with
    | Ok initial -> ref initial
    | Error _ -> .
  in
  let step_account_lifecycle event =
    let transition = Account_pure_lifecycle.step !account_lifecycle event in
    account_lifecycle := transition.next;
    transition.effects
  in
  let account_lifecycle_changed=ref(fun()->()) in
  let detail_observations_changed = ref(fun()->()) in
  let coordination_assets_changed=ref(fun (_:Wc.asset_notice Rrbvec.t)->()) in
  let coordinated_changefeed_notice=ref(fun (_:Wc.changefeed_notice)->()) in
  let mutation_acknowledgements_changed=ref(fun()->()) in
  let retained_insertions_changed=ref(fun()->())in
  let detail_observations_cell=graph_ref(fun()->Result.get_ok (Detail_observation.initial ())) in
  let observation_wanted routes =
    Lui_navigation.Path.entries(Journal_routes.path routes) |> List.to_seq
    |> Seq.filter_map(fun (entry:Journal_routes.detail_route Lui_navigation.entry)->
      Option.bind(Journal_routes.at_entry routes ~entry_id:entry.id)(fun local->
        Option.bind(Journal_routes.detail_block_id local)(fun root->
          match Wc.Uuid.of_string root with Error _->None|Ok root->
            Some(entry.id,Journal_routes.detail_request_generation local,root))))
    |> Seq.fold_left Rrbvec.push_back Rrbvec.empty in
  let all_coordination_hosts () = match !coordination_host with
    | None-> !retired_coordination_hosts
    | Some(_,host)->Rrbvec.push_back !retired_coordination_hosts host in
  coordination_owner_allowed:=(fun owner->
    not(Option.exists(fun(_,closing)->owner_key closing=owner_key owner)!graph_handoff_owner)
    && not(Rrbvec.exists(fun host->Coordination_host.host_change_blocks host ~owner)(all_coordination_hosts())));
  let reconcile_import_sources () =
    let hosts=all_coordination_hosts() in
    let pending=Rrbvec.fold_left(fun pending recipient->
      Rrbvec.fold_left(fun pending intent->
        if Rrbvec.exists(fun provider->Coordination.import_source_proof(Coordination_host.view provider)intent<>None)hosts
        then pending else Rrbvec.push_back pending intent)pending
        (Coordination.pending_import_source_intents(Coordination_host.view recipient)))Rrbvec.empty hosts in
    Option.iter(fun(_,provider)->Coordination_host.recover_import_sources provider pending
      ~failed:(fun session error->
        let scope=Option.bind (!state_ref).manager(fun(manager:Graph_service.snapshot)->
          List.find_opt(Wc.matches_asset_scope session)manager.resident_scopes)in
        Option.iter(fun scope->run_owned(Some(timeline_owner_of_scope scope))(fun()->
          match !set_state_ref with None->Effect.ignore|Some set_state->set_state(fun state->
            report_coordination_error state ~operation:"recoverImportSource" ~phase:"readback"
              ~recovery:"The original attachment input is retained." error)))scope))!coordination_host;
    Rrbvec.iter(fun recipient->
      Rrbvec.iter(fun intent->
        Option.iter(fun proof->Coordination_host.post recipient(Coordination.Import_source_reconciled proof))
          (Rrbvec.find_map(fun provider->Coordination.import_source_proof(Coordination_host.view provider)intent)hosts))
        (Coordination.pending_import_source_intents(Coordination_host.view recipient)))hosts;
    Rrbvec.iter(fun provider->
      Rrbvec.iter(fun proof->
        Journal_pump.enqueue pump(fun()->
          let recipients=Rrbvec.map Coordination_host.view(all_coordination_hosts()) in
          if Coordination.import_source_proof_consumed proof recipients then Coordination_host.post provider(Coordination.Import_source_proof_returned proof)))
        (Coordination.completed_import_source_proofs(Coordination_host.view provider)))hosts
  in
  let prune_retired_coordination_hosts () =
    retired_coordination_hosts:=Rrbvec.filter(fun host->
      Coordination.shutdown_state(Coordination_host.view host)<>Coordination.Stopped
      || Coordination.import_sources_pending(Coordination_host.view host) ~owner:None)!retired_coordination_hosts in
  let allow_import_source_discard staged=
    match Wc.Uuid.of_string(Journal_asset_import.staged_token staged) with
    |Error _->true
    |Ok operation->not(Rrbvec.exists(fun host->Coordination.import_source_pending(Coordination_host.view host) ~operation)
        (all_coordination_hosts())) in
  let explicit_finish_cleanup=finish_cleanup in
  let run_cleanup cleanup=run_cleanup ~allow_discard:allow_import_source_discard cleanup in
  let finish_cleanup transition=finish_cleanup ~allow_discard:allow_import_source_discard transition in
  let step_root_with_effects =
    step_root_with_effects ~allow_discard:allow_import_source_discard in
  let root_event event state =
    let next, after_install = step_root_with_effects state event in
    next, Effect.many after_install in
  let defer_root_cleanup = defer_root_cleanup ~allow_discard:allow_import_source_discard in
  let step_root_delivery = step_root_delivery ~allow_discard:allow_import_source_discard in
  let import_failure_transition state batch=import_failure_transition ~allow_discard:allow_import_source_discard state batch in
  let shutdown_coordination () =
    Rrbvec.iter(fun host->ignore(Coordination_host.shutdown host))(all_coordination_hosts()) in
  let preserves_active_coordination
        (binding : Journal_platform.local_account_binding)
        (decision : Worker_session.local_account_reuse) =
    match decision, !coordination_host, !state_ref.manager with
    | Worker_session.Reuse_admitted_resident scope,
      Some ((origin, user, host_account_generation), host),
      Some manager ->
      let account_generation = scope.account.account_generation in
      Coordination.shutdown_state (Coordination_host.view host) = Coordination.Active
      && Rrbvec.is_empty !retired_coordination_hosts
      && String.equal user binding.user_id
      && Uri.equal (Uri.of_string origin) (Uri.of_string binding.managed_sync_origin)
      && host_account_generation = account_generation
      && manager.Graph_service.startup.account_generation = account_generation
      && manager.Graph_service.startup.graph_generation = scope.graph_generation
      && manager.Graph_service.selected_graph = Some scope.graph_id
    | Worker_session.Reuse_admitted_resident _, None, _ ->
      Rrbvec.is_empty !retired_coordination_hosts
    | _ -> false
  in
  let coordination_stopped () = Rrbvec.fold_left(fun stopped host->
    stopped && Coordination.shutdown_state(Coordination_host.view host)=Coordination.Stopped)
    true(all_coordination_hosts()) in
  let active_coordination_host () =
    match current_owner(), !coordination_host with
    | Some owner, Some (_, host)
      when runtime_owner_is_live !state_ref owner
           && Coordination.shutdown_state (Coordination_host.view host) = Coordination.Active ->
      Some host
    | _ -> None
  in
  let ensure_coordination () =
    let scope=Option.bind !state_ref.manager (fun manager ->
      List.find_opt(fun (scope:Graph_service.asset_scope)->
        match current_owner() with
        | Some owner -> scope.graph_id=owner.graph_id && scope.graph_generation=owner.graph_generation
        | None -> Some scope.graph_id= !state_ref.graph_state.graph_id
          && scope.graph_generation= !state_ref.graph_state.generation)manager.resident_scopes) in
    let identity = match !coordination_account, !state_ref.manager, scope with
      | Some (Some user), Some manager, _ ->
        Some (!managed_sync_origin, user, manager.Graph_service.startup.account_generation)
      | Some None, _, _ -> None
      | None, _, Some scope ->
        Some (Uri.to_string scope.account.managed_sync_origin,
          scope.account.user_id, scope.account.account_generation)
      | _ -> None in
    match identity with
    | _ when !termination_in_flight->Error "Journal is closing."
    | _ when Account_pure_lifecycle.waiting !account_lifecycle->Error "The previous account is still closing."
    | None->Error "The graph reader is still preparing. Try Copy again."
    | Some ((origin,user,_) as identity)->
      (match !coordination_host with
       | Some(previous,host) when previous=identity
           && Coordination.shutdown_state(Coordination_host.view host)=Coordination.Active->Ok host
       | previous->
         Option.iter(fun(_,host)->
           ignore(Coordination_host.shutdown host);
           retired_coordination_hosts:=Rrbvec.push_back !retired_coordination_hosts host)previous;
         let id=fresh_identity () in
         let previous_notice_view=ref None in
         match Coordination_host.create ~client
           ~client_id:(Wc.Uuid.of_string id |> Result.get_ok) ~managed_origin:origin ~user_id:user
           ~enqueue:(Journal_pump.enqueue_coordination pump)
           ~changed:(fun view->
             let notices=Coordination.changefeed_updates ~previous:!previous_notice_view view in
             let assets=Coordination.asset_updates ~previous:!previous_notice_view view in
             previous_notice_view:=Some view;
             reconcile_import_sources();
             if !coordination_host_id=Some id then (
               Rrbvec.iter (fun notice-> !coordinated_changefeed_notice notice) notices;
               Option.iter(fun poll->poll view)!copy_poll;
               !detail_observations_changed();
               !coordination_assets_changed assets;
               !mutation_acknowledgements_changed();
               !retained_insertions_changed());
             !coordination_lifecycle_changed()) with
         | Error error->Error(coordinated_error_message error)
         | Ok host->coordination_host_id:=Some id;coordination_host:=Some(identity,host);Ok host)
  in
  let route_coordination_event event =
    let module Runner=Journal_worker_coordination.Worker_effect_runner in
    let active=Option.map snd !coordination_host in
    let consumed=ref false in
    let deliver host=let delivery=Coordination_host.on_event host event in
      if delivery.Runner.disposition=Runner.Consumed then consumed:=true in
    Option.iter deliver active;
    Rrbvec.iter deliver !retired_coordination_hosts;
    prune_retired_coordination_hosts();
    !consumed
  in
  let retire_coordination () =
    Journal_pump.retire_application pump;
    if Worker_session.has_headless_owner session then (
      let hosts = all_coordination_hosts () in
      Rrbvec.iter Coordination_host.detach_ui hosts;
      shutdown_coordination ();
      Journal_pump.drain pump;
      let unfinished = Rrbvec.filter (fun host ->
        Coordination.shutdown_state (Coordination_host.view host) <> Coordination.Stopped) in
      let remaining = ref (unfinished hosts) in
      if not (Rrbvec.is_empty !remaining) then (
        let unsubscribe = ref ignore in
        unsubscribe := Worker_session.subscribe session ~wakeup:ignore (function
          | Worker.Response _ as event ->
            Rrbvec.iter (fun host ->
              ignore (Coordination_host.on_event host event)) !remaining;
            Journal_pump.drain pump;
            remaining := unfinished !remaining;
            if Rrbvec.is_empty !remaining then !unsubscribe ()
          | Worker.Terminal _ -> !unsubscribe ()
          | Worker.Push _ -> ())))
  in
  let report_worker_refusal (request : Graph_service.request) (refused : Worker.send_result) =
    match request, refused with
    | Graph_service.Client_command (Reconcile_authenticated_user _), Full -> ()
    | _ ->
      let operation = match request with
        | Graph_service.Client_command (Submit_e2ee_password _) -> "submitE2eePassword"
        | Client_command (Restore_local_account _) -> "restoreLocalAccount"
        | Client_command (Select_graph _) -> "selectGraph"
        | Client_command (Refresh_catalog _) -> "refreshCatalog"
        | Client_command (Begin_online_recovery _) -> "recoverOnline"
        | Client_command (Set_foreground _) -> "setForeground"
        | Client_command Return_to_graph_picker -> "returnToGraphPicker"
        | Client_command _ -> "clientCommand"
        | Import_asset _ | Import_asset_at _ -> "importAsset"
        | Inspect_local_copy _ -> "inspectLocalCopy"
        | Delete_local_copy _ -> "deleteLocalCopy"
        | Asset_command _ | Asset_command_at _ -> "assetCommand"
        | Acquire_imported_file _ | Acquire_asset_file _ -> "acquireAssetFile"
        | Release_asset_file _ -> "releaseAssetFile"
        | Get_graph_state | Get_graph_state_at _ -> "getGraphState"
        | Get_timeline_unread _ -> "getTimelineUnread"
        | Register_coordination _ -> "registerCoordination"
        | Release_coordination _ -> "releaseCoordination"
        | Coordination_acknowledge_changes _ -> "acknowledgeChanges"
        | Coordination_query _ -> "coordinationQuery"
        | Coordination_mutation _ -> "coordinationMutation"
        | Coordination_confirm _ -> "coordinationConfirm"
        | Coordination_recover_mutations _ -> "coordinationRecovery"
        | Coordination_acknowledge_mutation _ -> "coordinationIntentAck"
        | Coordination_observe _ -> "coordinationObserve"
        | Coordination_refresh_observation _ -> "coordinationRefreshObservation"
        | Coordination_release_observation _ -> "coordinationReleaseObservation"
        | Coordination_import _ -> "coordinationImport"
        | Coordination_recover_import_inputs _ -> "coordinationImportRecovery"
        | Coordination_confirm_import_input _ -> "coordinationImportSourceConfirm"
        | Coordination_acknowledge_import_input _ -> "coordinationImportSourceAck"
        | Coordination_quiesce_writers _ -> "coordinationQuiesceWriters"
        | Coordination_prepare_host_change _ -> "coordinationPrepareHostChange"
        | Coordination_apply_host_change _ -> "coordinationApplyHostChange"
        | Coordination_confirm_host_change _ -> "coordinationConfirmHostChange"
        | Coordination_finalize_asset_demand _ -> "finalizeAssetDemand"
        | Coordination_finalize_observation _ -> "finalizeObservation"
        | Coordination_asset_demand _ -> "coordinationAssetDemand"
        | Coordination_release_asset_demand _ -> "coordinationReleaseAssetDemand"
      in
      Effect.run (set_state (fun state -> report_ui_error state ~operation ~phase:"admission"))
  in
  let worker_admission =
    Journal_worker_admission.create
      ~runtime_epoch:(Worker.runtime_epoch client)
      ~worker_generation:(Worker.worker_generation client)
      ~send:(Worker_session.send session)
      ~refused:report_worker_refusal
  in
  let worker_owners = Hashtbl.create 64 in
  let dispatch_worker request =
    let owner=current_owner () in
    let targeted,owner=match owner,request with
      | Some owner,Graph_service.Get_graph_state -> Graph_service.Get_graph_state_at owner,Some owner
      | _,Get_graph_state_at scope -> request,Some scope
      | _,Client_command (Acknowledge_timeline_presented scope | Begin_online_recovery scope) -> request,Some scope
      | _ -> request,None in
    let result=if Option.exists(fun owner->not(!coordination_owner_allowed owner))owner
      then Worker.Not_ready else Journal_worker_admission.dispatch worker_admission targeted in
    (match result,owner with Worker.Accepted id,Some owner->Hashtbl.replace worker_owners id owner|_->());
    result
  in
  let pending_scope_refreshes = Hashtbl.create 3 in
  let try_focus_refresh owner =
    match dispatch_worker (Graph_service.Get_graph_state_at owner) with
    | Worker.Accepted _ | Stopping -> Hashtbl.remove pending_scope_refreshes (owner_key owner)
    | Full | Not_ready -> Hashtbl.replace pending_scope_refreshes (owner_key owner) owner
  in
  let drain_focus_refresh () =
    Effect.of_thunk (fun () ->
      Hashtbl.to_seq_values pending_scope_refreshes |> List.of_seq
      |> List.iter (fun owner ->
        if runtime_owner_is_live !state_ref owner then try_focus_refresh owner
        else Hashtbl.remove pending_scope_refreshes (owner_key owner)))
  in
  let cancel_copy () =
    let { Copy.next; _ } = Copy.step !copy_state Copy.Cancel in
    copy_state := next;
    copy_owner:=None;copy_poll:=None;
    Option.iter(fun cancel->cancel())!copy_cancel;copy_cancel:=None;
    set_state(fun state->{state with detail_copy_feedback=None})()
  in
  let copy_current owner =
    !copy_owner = Some owner
    && !state_ref.graph_state.generation = fst owner
    && !state_ref.graph_state.phase = Graph_open
    && !state_ref.graph_ready
  in
  let copy_error owner message =
    set_state (fun state ->
      if copy_current owner
      then (match state.detail_copy_feedback with
        | Some feedback when feedback.copy_owner = owner ->
          { state with detail_copy_feedback = Some
              { feedback with copy_phase = Copy_failed_detail message } }
        | _ -> { state with timeline_notice = Some (Copy_failed message) })
      else state)
  in
  let schedule_copy_read (type a) owner (query:a Wc.query)
      (convert:a -> Copy.read_result) completed =
    Effect.of_thunk(fun()->match ensure_coordination() with
      | Error message->completed(Error message)
      | Ok host->
        let fail message=copy_poll:=None;copy_cancel:=None;completed(Error message) in
        let await view=
          if not(copy_current owner) then cancel_copy() else
          match Coordination.bootstrap view with
          | Wc.Ready projection->
            let session=List.find_map(fun resident->
              if resident.Wc.phase=Wc.Open && Option.fold ~none:false
                ~some:(Wc.matches_scope resident.session)(current_owner())
              then Some resident.session else None)(Wc.residents projection) in
            (match session with
             | None->fail "The graph is no longer available for copying."
             | Some session->
               let budget=Wc.read_budget session ~maximum_items:64
                 ~maximum_bytes:(Wc.capabilities session).limits.response_budget_bytes in
               let requested=Result.bind budget(fun budget->Coordination_host.request host session(Wc.Query(budget,query))) in
               match requested with
               | Error error->fail(coordinated_error_message error)
               | Ok ticket->
                 copy_cancel:=Some(fun()->Coordination_host.post host(Coordination.Cancel ticket);
                   Coordination_host.post host(Coordination.Forget ticket));
                 copy_poll:=Some(fun view->match Coordination.reply view ticket with
                   | None->()
                   | Some reply->
                     copy_poll:=None;copy_cancel:=None;
                     Coordination_host.post host(Coordination.Forget ticket);
                     let result=match reply with
                       | Wc.Answered(Ok value)->Ok(convert value)
                       | Answered(Error(Response_budget_exceeded))->Error "The selected block is too large to copy."
                       | Answered(Error(Stale_read _ | Resync_required _ | Revoked_session))->Error "The graph changed while copying. Try again."
                       | (Answered(Error _)|Not_admitted _|Interrupted _) as failed->
                         Error(Coordination_host.reply_error_message ~fallback:"The copy read failed." failed) in
                     completed result))
          | Awaiting_baseline|Bootstrap_not_ready _->()
          | Bootstrap_failed error|Binding_revoked error->fail(coordinated_error_message error)
        in
        copy_poll:=Some await;
        let view=Coordination_host.view host in
        match Coordination.bootstrap view with
        | Wc.Bootstrap_failed _|Binding_revoked _->Coordination_host.post host Coordination.Retry_bootstrap
        | _->await view)
  in
  let write_clipboard owner text =
    if not (copy_current owner)
    then Effect.ignore
    else
      match Journal_platform.copy_text_request ~text with
      | Error message -> copy_error owner message
      | Ok request ->
        platform_request request ~f:(fun result ->
          if not (copy_current owner)
          then Effect.ignore
          else (
            match Result.bind result Journal_platform.decode_copy_text_response with
            | Ok () -> set_state (fun state ->
                match state.detail_copy_feedback with
                | Some feedback when feedback.copy_owner = owner ->
                  { state with detail_copy_feedback = Some
                      { feedback with copy_phase = Copied } }
                | _ -> state)
            | Error message -> copy_error owner message))
  in
  let rec copy_transition owner event =
    if !copy_owner <> Some owner
    then Effect.ignore
    else if not (copy_current owner)
    then (
      cancel_copy ();
      Effect.ignore)
    else (
      let { Copy.next; effects } = Copy.step !copy_state event in
      copy_state := next;
      Effect.many (List.map (copy_action owner) effects))
  and copy_action owner = function
    | Copy.Failed message -> copy_error owner message
    | Copied text -> write_clipboard owner text
    | Read(ticket,query,outcome)->
      let completed result=if copy_current owner then Effect.run(copy_transition owner
        (match result with Ok result->Copy.Completed(ticket,result)|Error message->Copy.Read_failed(ticket,message))) in
      schedule_copy_read owner query outcome completed
  in
  let copy_feedback_active state =
    Option.is_some (Journal_routes.detail state.routes)
    || Option.is_some (Journal_routes.code_detail state.routes)
  in
  (* Owner allocation is synchronous: the copy pipeline callbacks match on
     copy_owner, and the effect list elements evaluate in unspecified order. *)
  let prepare_copy_owner () =
    cancel_copy ();
    copy_sequence := Int64.succ !copy_sequence;
    let owner = !state_ref.graph_state.generation, !copy_sequence in
    copy_owner := Some owner;
    owner
  in
  let begin_copy_feedback copy_format owner =
    set_state (fun state ->
      { state with detail_copy_feedback =
          if copy_feedback_active state
          then Some
            { copy_scope = Detail_outline.scope state.routes; copy_owner = owner
            ; copy_format; copy_phase = Copying }
          else None })
  in
  let begin_copy copy_format block_id =
    match Logseq_db_types.Graph_types.Uuid.of_string block_id with
    | Error _ -> Effect.ignore
    | Ok root ->
      let owner = prepare_copy_owner () in
      Effect.many
        [ begin_copy_feedback copy_format owner
        ; (match copy_format with
           | Subtree -> copy_transition owner (Start root)
           | Block_reference -> write_clipboard owner (Journal_model.reference root)
           | Code -> Effect.ignore) ]
  in
  let begin_copy_code text =
    let owner = prepare_copy_owner () in
    Effect.many
      [ begin_copy_feedback Code owner
      ; write_clipboard owner text ]
  in
  let media_projection_changes=ref(fun (_:Worker_pure_data.change_window list)->()) in
  let graph_runtime_cell = graph_ref (fun () ->
    Journal_graph_runtime.create
      ~on_projection_changes:(fun windows-> !media_projection_changes windows)
      ~on_change:(fun event->Option.iter(fun(_,host)->Coordination_host.post host event)!coordination_host)
      ~validate_session:(fun session -> match current_owner(),!coordination_host with
        | Some owner,Some (_,host) -> Coordination_host.validate_session ~owner host session
        | _ -> Error Wc.Revoked_session)
      ~localtime:(Journal_calendar.Sampler.localtime calendar_sampler)
      ()) in
  let media_changes_cell = graph_ref (fun () ->
    Hashtbl.create 16) in
  let media_store_cell = graph_ref (fun () ->
    Journal_media_view.Store.create ~observe:on_view_region ()) in
  let timeline_store_cell = graph_ref (fun () ->
    Journal_timeline.Store.create ~observe:on_view_region ()) in
  let timeline_store_generation = graph_ref (fun () -> initial_state.graph_state.generation) in
  let presentation_owner () = match !landed_owner with
    | Some key->Some key | None->Option.map owner_key !visible_owner in
  let prepare_presentation state =
    let owner=model_key state in
    let active=(owner=presentation_owner () && !presentation_enabled) || (owner<>None && owner= !preview_owner) in
    Journal_timeline.Store.set_active (!timeline_store_cell) active;
    if !timeline_store_generation <> state.graph_state.generation
    then (
      timeline_store_generation := state.graph_state.generation;
      Journal_timeline.Store.reset (!timeline_store_cell));
    let timeline_structure_revision =
      Journal_timeline.Store.synchronize (!timeline_store_cell) state.timeline
    in
    if state.timeline_structure_revision = timeline_structure_revision
    then state
    else (
      report_app_feed ~row_revision:timeline_structure_revision ~stage:"app-row-store"
        ~reason:"publish-row-store" state state;
      { state with timeline_structure_revision })
  in
  ignore (Journal_timeline.Store.synchronize (!timeline_store_cell) initial_state.timeline : int);
  let media_context = graph_ref (fun () -> None) in
  let prev_media_owners = graph_ref (fun () -> (media_presentation_scopes initial_state)) in
  let prev_detail_media_roots = graph_ref (fun () -> (media_detail_roots initial_state)) in
  let prev_detail_media_routes = graph_ref (fun () -> initial_state.routes) in
  let asset_demand = ref(fun ~graph_generation:_ ~name:_ (_:Wc.asset_priority) (_:Logseq_db_types.Asset_descriptor.t list)->None) in
  let media_acquire = ref(fun (_:Journal_media_runtime.ticket) (_:Wc.asset_file)->false) in
  let asset_retry = ref(fun ~graph_generation:_ (_:Wc.Uuid.t)->false) in
  let coordinated_media_read = ref(fun (_:Journal_media_runtime.read_request)->false) in
  let release_coordinated_resource ?returned session operation =
    let retry=ref false in
    let admitted=Rrbvec.find_map(fun host->
      match Coordination_host.request host session operation with
      |Ok ticket->Coordination_host.watch host ticket ~f:(fun _->());
        Option.iter(fun event->Coordination_host.post host event)returned;Some()
      |Error Wc.Revoked_session->None
      |Error _->retry:=true;None)(all_coordination_hosts()) in
    admitted<>None || not !retry in
  let release_coordinated_file lease=release_coordinated_resource ~returned:(Coordination.File_lease_returned lease)(Wc.file_lease_session lease)(Wc.Release_file lease) in
  let release_coordinated_consumer (ticket,demand) = match demand with
    |Some demand->release_coordinated_resource(Wc.asset_demand_session demand)(Wc.Release_asset_demand demand)
    |None->Rrbvec.iter(fun host->Coordination_host.post host(Coordination.Cancel ticket))(all_coordination_hosts());true in
  let media_runtime_cell = graph_ref (fun () ->
    let graph= !graph_runtime_cell and changes= !media_changes_cell in
    Journal_media_runtime.create
      ~release_file:release_coordinated_file
      ~release_consumer:release_coordinated_consumer
      ~read_planned:(fun request_id->Journal_graph_runtime.register_external_read graph ~request_id)
      ~read_retired:(fun request_id->Journal_graph_runtime.retire_external_read graph ~request_id)
      ~read:(fun request-> !coordinated_media_read request)
      ~demand:(fun ~graph_generation ~name priority assets -> !asset_demand ~graph_generation ~name priority assets)
      ~acquire:(fun ticket file -> !media_acquire ticket file)
      ~retry_asset:(fun ~graph_generation asset -> !asset_retry ~graph_generation asset)
      ~changed:(fun root view -> Hashtbl.replace changes root view) ()) in
  media_projection_changes:=(fun windows->
    Journal_media_runtime.changes (!media_runtime_cell) windows;
    Option.iter(fun message->Journal_graph_runtime.report_projection_failure (!graph_runtime_cell)
      (Wc.Service_failed message))(Journal_media_runtime.change_application_error (!media_runtime_cell) windows));
  let sync_media state =
    let key = media_key state in
    if key <> !media_context
    then (
      media_context := key;
      Journal_media_view.Store.reset (!media_store_cell);
      Journal_media_runtime.reset (!media_runtime_cell) ~graph_generation:(Option.map fst key))
  in
  let flush_media_only set_state =
    let changes = Hashtbl.to_seq (!media_changes_cell) |> List.of_seq in
    Hashtbl.clear (!media_changes_cell);
    let context = !media_context in
    if changes = []
    then Effect.ignore
    else
      set_state (fun state ->
        if media_key state <> context
        then state
        else (
          let owner=Option.map owner_key (current_owner ()) in
          let active = (owner=presentation_owner () && !presentation_enabled)
            || (owner<>None && owner= !preview_owner) in
          Journal_media_view.Store.set_active (!media_store_cell) active;
          List.iter
            (fun (root, (view : Journal_media_runtime.view)) ->
               let empty = view.items = [] && view.error = None && not view.more in
               Journal_media_view.Store.update
                 (!media_store_cell)
                 ~root
                 (if empty then None else Some view))
            changes;
          state))
  in
  let capture_staged_items_cell = graph_ref (fun () ->
    Hashtbl.create 2) in
  let capture_import_queue_cell = graph_ref (fun () ->
    Queue.create ()) in
  let drain_capture_imports = ref (fun () -> Effect.ignore) in
  let coordinated_asset_read = ref(fun (_:Journal_asset_runtime.read_request)->false) in
  let asset_changes_cell = graph_ref (fun () -> None) in
  let asset_runtime_cell = graph_ref (fun () ->
    Journal_asset_runtime.create
      ~release_consumer:release_coordinated_consumer
      ~read_planned:(fun request_id->Journal_graph_runtime.register_external_read (!graph_runtime_cell) ~request_id)
      ~read_retired:(fun request_id->Journal_graph_runtime.retire_external_read (!graph_runtime_cell) ~request_id)
      ~read:(fun request-> !coordinated_asset_read request)
      ~changed:(fun generation recent favorites ->
        asset_changes_cell := Some(generation,recent,favorites))
      ~demand:(fun ~graph_generation ~name priority assets -> !asset_demand ~graph_generation ~name priority assets) ()) in
  let flush_media set_state =
    Effect.bind (flush_media_only set_state) ~f:(fun()->
      match !asset_changes_cell with
      | None -> Effect.ignore
      | Some(generation,recent,favorites) ->
        asset_changes_cell := None;
        set_state(fun state->match generation with
          | Some generation when state.graph_state.generation=generation ->
            {state with asset_offline=Some(generation,recent,favorites)}
          | None -> {state with asset_offline=None}
          | Some _ -> state)) in
  let media_changes = !media_projection_changes in
  media_projection_changes := (fun windows->
    media_changes windows;
    Journal_asset_runtime.changes (!asset_runtime_cell) windows;
    Option.iter(fun message->Journal_graph_runtime.report_projection_failure (!graph_runtime_cell)
      (Wc.Service_failed message))(Journal_asset_runtime.change_application_error (!asset_runtime_cell) windows));
  let observe_projection_query : type a. request_id:Wc.Uuid.t -> a Wc.query -> unit =
    fun ~request_id query ->
    sync_media !state_ref;
    Journal_media_runtime.observe_query (!media_runtime_cell) ~request_id query;
    Journal_asset_runtime.observe_query (!asset_runtime_cell) ~request_id query
  in
  let forget_projection_request request_id =
    Journal_media_runtime.forget_request (!media_runtime_cell) request_id;
    Journal_asset_runtime.forget_request (!asset_runtime_cell) ~request_id
  in
  let resume_media_change_application=ref(fun()->Effect.ignore) in
  let apply_media_read ~request_id ~result ~f =
    let originating_owner=current_owner() in
    Effect.bind (Effect.of_thunk(fun()->
      let consumed,application=Journal_graph_runtime.with_external_read (!graph_runtime_cell)
        ~request_id ~f in
      let result=match result with Error _->result|Ok()->
        Hashtbl.fold(fun root (_view:Journal_media_runtime.view) result->
          match result,Journal_media_runtime.projection_read_error (!media_runtime_cell) ~root with
          | Ok(),Some message->Error(Wc.Service_failed message)|_->result)
          (!media_changes_cell)(Ok()) in
      consumed,application,result))
      ~f:(fun(consumed,application,result)->
        let flush=match !set_state_ref with None->Effect.ignore|Some set_state->
          Effect.bind (match consumed,result with
            |true,Error error->set_state(fun state->report_coordination_error state
                ~operation:"readMedia" ~phase:"read" error)
            |_->Effect.ignore) ~f:(fun()->flush_media set_state) in
        Effect.bind flush ~f:(fun()->
          Option.iter(fun token->Option.iter(fun(_,host)->Coordination_host.post host
            (if consumed then Coordination.Change_consumer_applied(token,request_id,result)
             else Coordination.Change_consumer_retired(token,request_id))) !coordination_host)application;
          if consumed && Result.is_ok result then
            Journal_pump.enqueue pump(fun()->run_owned originating_owner(fun()-> !resume_media_change_application()));
          Effect.ignore))
  in
  let coordinated_asset_context () =
    match current_owner(),ensure_coordination() with
    |Some owner,Ok host->
      Option.bind(Coordination.projection(Coordination_host.view host))(fun projection->
        List.find_map(fun resident->if resident.Wc.phase=Wc.Open && Wc.matches_scope resident.session owner
          then Some(owner,host,resident.session) else None)(Wc.residents projection))
    |_->None in
  let report_asset_coordination owner operation error =
    if runtime_owner_is_live !state_ref owner then
      run_owned (Some owner) (fun () -> set_state (fun state ->
        report_coordination_error state ~operation ~phase:"asset" error)) in
  asset_demand := (fun ~graph_generation ~name priority assets ->
    match coordinated_asset_context() with
    |Some(owner,host,session) when owner.graph_generation=graph_generation->
      (match Wc.asset_consumer session ~name with
       |Error error->report_asset_coordination owner "replaceAssetDemand" error;None
       |Ok consumer->
         match Coordination_host.request host session(Wc.Replace_asset_demand(consumer,priority,assets)) with
         |Error error->report_asset_coordination owner "replaceAssetDemand" error;None
         |Ok ticket->
           let media_runtime= !media_runtime_cell and asset_runtime= !asset_runtime_cell in
           Coordination_host.watch host ticket ~f:(function
             |Wc.Answered(Ok demand)->
               let media=Journal_media_runtime.receive_demand media_runtime ticket demand
               and assets=Journal_asset_runtime.receive_demand asset_runtime ticket demand in
               if not(media || assets) then
                 ignore(release_coordinated_consumer(ticket,Some demand):bool)
             |Answered(Error Revoked_session)|Interrupted Cancelled|Interrupted Worker_stopped->()
             |failed->
               Option.iter (report_asset_coordination owner "replaceAssetDemand")
                 (Coordination_host.reply_error failed);
               if runtime_owner_is_live !state_ref owner then
               run_owned(Some owner)(fun()->Effect.of_thunk(fun()->
                 Journal_media_runtime.demand_backpressured ~ticket media_runtime name;
                 Journal_asset_runtime.demand_backpressured ~ticket asset_runtime name)));
           Some ticket)
    |_->None);
  asset_retry := (fun ~graph_generation asset ->
    match coordinated_asset_context() with
    |Some(owner,host,session) when owner.graph_generation=graph_generation->
      (match Coordination_host.request host session(Wc.Retry_asset asset) with
       |Error error->report_asset_coordination owner "retryAsset" error;false
       |Ok ticket->Coordination_host.watch host ticket ~f:(fun reply->
         Option.iter (report_asset_coordination owner "retryAsset")
           (Coordination_host.reply_error reply));true)
    |_->false);
  media_acquire := (fun ticket file ->
    match coordinated_asset_context() with
    |Some(owner,host,session)->
      (match Coordination_host.request host session(Wc.Acquire_asset_file file) with
       |Error error->report_asset_coordination owner "acquireAssetFile" error;false
       |Ok acquire->
         let runtime= !media_runtime_cell in
         Coordination_host.watch host acquire ~f:(fun reply->
           Option.iter (report_asset_coordination owner "acquireAssetFile")
             (Coordination_host.reply_error reply);
           let lease=match reply with Wc.Answered(Ok lease)->lease|_->None in
           if runtime_owner_is_live !state_ref owner then run_owned(Some owner)(fun()->
             Effect.bind(Effect.of_thunk(fun()->Journal_media_runtime.receive_file runtime ticket lease))
               ~f:(fun()->flush_media set_state))
           else (
             Journal_media_runtime.reset runtime ~graph_generation:None;
             Journal_media_runtime.receive_file runtime ticket lease));
         true)
    |_->false);
  coordinated_media_read := (fun ((Journal_media_runtime.Read request) as original)->
    match current_owner(),ensure_coordination() with
    | Some _,Ok host when Coordination.bootstrap(Coordination_host.view host)=Wc.Awaiting_baseline->
      false
    | Some owner,Ok host->
      (match Coordination_host.plan_query_when_available host ~owner
         ~maximum_items:request.maximum_items
         ~maximum_bytes:Worker_pure_data.maximum_response_bytes request.query with
       | Error error->report_asset_coordination owner "readMedia" error;false
       | Ok ticket->
         Coordination_host.watch_read host ticket ~f:(fun origin reply->
           if runtime_owner_is_live !state_ref owner then run_owned (Some owner)(fun()->
             let value=match origin,reply with
               | Some(session,_),Wc.Answered(Ok value)
                 when Coordination_host.validate_session ~owner host session=Ok()->Ok value
               | _,Wc.Answered(Error error)->Error error
               | _,(Wc.Not_admitted _ | Wc.Interrupted _) ->
                 Error(Option.get(Coordination_host.reply_error reply))
               | _->Error(Wc.Service_failed "The media listing belongs to a retired session") in
             let request_id=Journal_media_runtime.read_request_id original in
             apply_media_read ~request_id ~result:(Result.map(fun _->())value) ~f:(fun()->
               let owned=Journal_media_runtime.owns_read (!media_runtime_cell) request_id in
               match value with
               | Ok value->Journal_media_runtime.receive_read (!media_runtime_cell)(request.outcome value)
               | Error _->Journal_media_runtime.reject_read (!media_runtime_cell) request.ticket;owned)));
         true)
    | _->false);
  let apply_asset_read ~request_id ~result ~f =
    Effect.bind (Effect.of_thunk(fun()->
      let (consumed,handled_retry),application=
        Journal_graph_runtime.with_external_read (!graph_runtime_cell) ~request_id ~f in
      let result=if handled_retry then Ok () else result in
      let result=match result,Journal_asset_runtime.projection_read_error (!asset_runtime_cell) with
        | Ok(),Some message->Error(Wc.Service_failed message)|_->result in
      let result=Hashtbl.fold(fun root (_:Journal_media_runtime.view) result->
        match result,Journal_media_runtime.projection_read_error (!media_runtime_cell) ~root with
        | Ok(),Some message->Error(Wc.Service_failed message)|_->result)(!media_changes_cell)result in
      consumed,application,result)) ~f:(fun(consumed,application,result)->
      let flush=match !set_state_ref with None->Effect.ignore|Some set_state->
        Effect.bind (match consumed,result with
          |true,Error error->set_state(fun state->report_coordination_error state
              ~operation:"readOfflineAssets" ~phase:"read" error)
          |_->Effect.ignore) ~f:(fun()->flush_media set_state) in
      Effect.bind flush ~f:(fun()->
        Option.iter(fun token->Option.iter(fun(_,host)->Coordination_host.post host
          (if consumed then Coordination.Change_consumer_applied(token,request_id,result)
           else Coordination.Change_consumer_retired(token,request_id)))!coordination_host)application;
        Effect.ignore)) in
  coordinated_asset_read := (fun (Journal_asset_runtime.Read request) ->
    match current_owner(),ensure_coordination() with
    | Some _,Ok host when Coordination.bootstrap(Coordination_host.view host)=Wc.Awaiting_baseline->false
    | Some owner,Ok host ->
      (match Coordination_host.plan_query_when_available host ~owner
          ~maximum_items:request.maximum_items
          ~maximum_bytes:Worker_pure_data.maximum_response_bytes request.query with
       | Error error->report_asset_coordination owner "readMedia" error;false
       | Ok ticket ->
         let shared = match request.query with
           | Wc.Journals _ -> true
           | Wc.Page _ -> true
           | Wc.Outline_block _ -> true
           | _ -> false in
         if shared then Journal_media_runtime.observe_query (!media_runtime_cell)
           ~request_id:request.request_id request.query;
         Coordination_host.watch_read host ticket ~f:(fun origin reply->
           if runtime_owner_is_live !state_ref owner then run_owned (Some owner) (fun()->
             let value=match origin,reply with
               | Some(session,_),Wc.Answered(Ok value)
                 when Coordination_host.validate_session ~owner host session=Ok()->Ok value
               | _,Wc.Answered(Error error)->Error error
               | _,failed->Error(Option.value(Coordination_host.reply_error failed)
                   ~default:(Wc.Service_failed "The offline attachment read belongs to a retired session.")) in
             apply_asset_read ~request_id:request.request_id ~result:(Result.map(fun _->())value) ~f:(fun()->
               let owned=Journal_asset_runtime.owns_read (!asset_runtime_cell) request.request_id in
               match value with
               | Ok value ->
                 let consumed=Journal_asset_runtime.receive_read (!asset_runtime_cell)
                     ~request_id:request.request_id (request.outcome value) in
                 if consumed then (
                   if shared then Journal_media_runtime.observe_query_result (!media_runtime_cell)
                     ~request_id:request.request_id request.query value)
                 else forget_projection_request request.request_id;
                 consumed,false
               | Error error ->
                 let handled_retry=
                   Journal_asset_runtime.reject (!asset_runtime_cell)
                     ~request_id:request.request_id ~error in
                 Journal_media_runtime.forget_request (!media_runtime_cell) request.request_id;
                 owned,handled_retry)));
         true)
    | _->false);
  let asset_settings = ref initial_asset_settings in
  let refresh_assets ~graph_generation calendar =
    Option.iter
      (fun (calendar, settings) ->
         Journal_asset_runtime.refresh
           (!asset_runtime_cell)
           ~graph_generation
           ~today:(Journal_calendar.local_day calendar)
           ~settings)
      (Option.bind calendar (fun calendar ->
         Option.map (fun settings -> calendar, settings) !asset_settings))
  in
  let started_graph_generation = graph_ref (fun () -> None) in
  let unlock_request = graph_ref (fun () -> None) in
  let unlock_owner state = Unlock_presentation.scope state.unlock in
  let reject_unlock owner challenge () =
    Option.iter (fun owner ->
      set_state (fun state ->
        let unlock =
          (Unlock_presentation.step state.unlock (Submission_rejected (owner, challenge))).next in
        if unlock == state.unlock then state else { state with unlock }) ()) owner in
  let pending_startup_commands = ref [] in
  let manager_residency_handoff = ref None in
  let pending_resident_selection = ref None in
  let resume_resident_selection = ref(fun()->Effect.ignore) in
  let residency_navigation_blocked () = match !manager_residency_handoff with
    |Some(account,host,id)when (startup_scope !state_ref).account_generation=account
      && Option.exists(fun(_,active)->active==host)!coordination_host ->
      let view=Coordination_host.view host in
      (match Coordination.handoff view id with
       |Some(Wc.Host_change_applied _)->false
       |None->Coordination.projection view=None
       |Some _->true)
    |_->false in
  let send_manager command =
    Effect.of_thunk (fun () ->
      (match command with
       | Graph_service.Reconcile_authenticated_user _ ->
         let scope = startup_scope !state_ref in
         pending_startup_commands := List.filter (fun (owner, pending) ->
           owner <> scope || match pending with
           | Graph_service.Reconcile_authenticated_user _ -> false
           | _ -> true) !pending_startup_commands
       | _ -> ());
      let retain () =
        let scope=startup_scope !state_ref in
        let current=List.filter(fun(owner,_)->owner=scope)!pending_startup_commands in
        if not(List.mem(scope,command)current)then
          pending_startup_commands:=current @ [scope,command] in
      let owner = unlock_owner !state_ref in
      let result = dispatch_worker (Graph_service.Client_command command) in
      match command with
       | Graph_service.Submit_e2ee_password (challenge, _) ->
         (match result with
          | Worker.Accepted request_id ->
            unlock_request := Some (request_id, owner, challenge);
            unlock_log "phase=queue result=accepted request_id=%Ld"
              (Journal_worker_ids.Worker.Request_id.to_int64 request_id)
          | Full -> unlock_log "phase=queue result=full"; reject_unlock owner challenge ()
          | Not_ready -> unlock_log "phase=queue result=not-ready"; reject_unlock owner challenge ()
          | Stopping -> unlock_log "phase=queue result=stopping"; reject_unlock owner challenge ())
       | (Graph_service.Restore_local_account _ | Local_account_unavailable _ | Reconcile_authenticated_user _ | Request_sign_in _
         | Cancel_online _ | Acknowledge_timeline_presented _ | Refresh_catalog _ | Begin_online_recovery _
         | Configure_resident_graphs _ | Focus_resident_graph _) ->
         (match result with
          | Worker.Full | Not_ready -> retain()
          | Accepted _ | Stopping -> ())
       | _ -> ())
  in
  let drain_startup_commands () =
    let commands= !pending_startup_commands in pending_startup_commands:=[];
    Effect.many (List.filter_map (fun (owner,command) ->
      let current=startup_scope !state_ref in
      let live=owner=current || (owner.account_generation=current.account_generation &&
        match command with Graph_service.Configure_resident_graphs _ | Focus_resident_graph _ -> true | _->false) in
      let live=live && (match command with
        |Graph_service.Acknowledge_timeline_presented scope|Begin_online_recovery scope->runtime_owner_is_live !state_ref scope
        |_->true) in
      if live then Some (send_manager command) else None) commands)
  in
  let local_copy_requests = Hashtbl.create 2 in
  let visible_copy_queue = Queue.create () in
  let visible_copy_range = ref None in
  let visible_copy_owner state =
    match state.manager with
    | Some manager when state.graph_picker_open || manager.startup.awaiting_selection -> Some manager
    | _ -> None
  in
  let cancel_copy_request id =
    Hashtbl.remove local_copy_requests id;
    Journal_worker_admission.retire worker_admission id;
    Worker.cancel client ~request_id:id
  in
  let copy_check_pending graph_id =
    Hashtbl.fold (fun _ (request, _) found ->
      found || request.Graph_service.graph_id = graph_id) local_copy_requests false
  in
  let cancel_automatic_copy_checks () =
    Hashtbl.fold (fun id (_, confirm) ids -> if confirm then ids else id :: ids)
      local_copy_requests []
    |> List.iter cancel_copy_request
  in
  let clear_visible_copy_range () =
    visible_copy_range := None;
    Queue.clear visible_copy_queue
  in
  let cancel_local_copy_checks () =
    clear_visible_copy_range ();
    Hashtbl.to_seq_keys local_copy_requests |> List.of_seq |> List.iter cancel_copy_request
  in
  let local_copy_request ?(confirm=true) (request:Graph_service.local_copy_request) =
    Effect.of_thunk(fun()->
      if confirm then (
        let superseded=Hashtbl.fold(fun id(previous,_) ids->
          if previous.Graph_service.graph_id=request.graph_id
            && previous.account_generation=request.account_generation then id::ids else ids)local_copy_requests [] in
        List.iter cancel_copy_request superseded);
      match dispatch_worker(Graph_service.Inspect_local_copy request)with
      |Worker.Accepted id->Hashtbl.replace local_copy_requests id(request,confirm)
      |Full|Not_ready|Stopping->set_state(fun state->if confirm then
          {state with local_copy_check=None;local_copy_message=Some (Error "The local copy request could not start. Try again.")}
        else {state with local_copies=Local_copies.add(Logseq_db_types.Graph_types.Uuid.to_string request.graph_id)
          (Error "Unable to check the local copy. Try again.")state.local_copies})())
  in
  let drain_visible_copies () =
    Effect.of_thunk (fun () ->
      let automatic_in_flight = Hashtbl.fold
              (fun _ (_,confirm) active ->active || not confirm)
          local_copy_requests false in
      let state = !state_ref in
      match visible_copy_owner state with
      | Some manager when manager.startup.authenticated
          && not automatic_in_flight && Hashtbl.length local_copy_requests < 2 ->
        let rec next () =
          match Queue.take_opt visible_copy_queue with
          | None -> ()
          | Some (request : Graph_service.local_copy_request) ->
            let key = Logseq_db_types.Graph_types.Uuid.to_string request.graph_id in
            if manager.startup.account_generation = request.account_generation
              && not (Local_copies.mem key state.local_copies)
              && not (copy_check_pending request.graph_id)
            then Effect.run (local_copy_request ~confirm:false request)
            else next ()
        in
        next ()
      | _ -> ())
  in
  let queue_visible_copies state =
    Queue.clear visible_copy_queue;
    match !visible_copy_range, visible_copy_owner state with
    | Some (account_generation, first, last), Some manager
        when manager.startup.account_generation = account_generation
          && manager.startup.authenticated ->
      let length = Int64.of_int (Rrbvec.length state.graph_catalog) in
      let first = Int64.max 0L (Int64.min first length) |> Int64.to_int in
      let last = Int64.max 0L (Int64.min last length) |> Int64.to_int in
      for index = first to min last (first + 20) - 1 do
        let graph = Rrbvec.nth state.graph_catalog index in
        let key = Logseq_db_types.Graph_types.Uuid.to_string graph.graph_id in
        if not (Local_copies.mem key state.local_copies) && not (copy_check_pending graph.graph_id) then
          Queue.add Graph_service.{ graph_id = graph.graph_id; account_generation } visible_copy_queue
      done
    | _ -> ()
  in
  let discard_graph_copy_draft state graph_id =
    finish_cleanup (Root_navigation.discard_retained_graph_draft state graph_id)
  in
  let submit request =
    let retained=match request,(!state_ref).direct_capture with
      | Journal_graph_request.Capture{command;_},Some capture
        when Journal_capture.pending_command capture=Some command->Journal_capture.retained_chain capture
      | _->None in
    let child=match request with
      | Journal_graph_request.Create_child command->Journal_routes.child_chain (!state_ref).routes ~command
      | _->None in
    Journal_graph_runtime.submit ?capture_chain:retained ?child_chain:child (!graph_runtime_cell) request in
  let capture_chain_snapshot () =
    Option.bind (!state_ref).direct_capture (fun capture->
      Option.bind(Journal_capture.pending_command capture)(fun command->
        Option.map(fun chain->command,chain)
          (Journal_graph_runtime.capture_chain (!graph_runtime_cell) ~command))) in
  let owns_business_snapshot state = function
    | `Capture(command,_)->owns_capture state command
    | `Child(command,_)->Journal_routes.has_child_request state.routes command in
  let apply_business_snapshot state = function
    | `Capture(command,chain)->
      if not(owns_capture state command) then state else
      (match state.direct_capture with
       | None->state
       | Some capture->let next=(Journal_capture.step capture (Retain_capture_chain chain)).next in
         if next==capture then state else {state with direct_capture=Some next})
    | `Child(command,chain)->
      if not(Journal_routes.has_child_request state.routes command) then state else
      let routes=route_state state.routes (Retain_child_chain (command, chain)) in
      if routes==state.routes then state else {state with routes} in
  let retain_business_chains output =
    let snapshots=Rrbvec.map(fun(command,chain)->`Child(command,chain))
      (Journal_graph_runtime.changed_child_chains (!graph_runtime_cell) output) in
    let snapshots=match capture_chain_snapshot () with
      | None->snapshots
      | Some(command,chain)->
        if Option.fold ~none:false ~some:(fun capture->
            Option.fold ~none:false ~some:(fun previous->previous==chain)(Journal_capture.retained_chain capture))
            (!state_ref).direct_capture
        then snapshots else Rrbvec.push_back snapshots (`Capture(command,chain)) in
    if not(Rrbvec.is_empty snapshots) then
      Effect.run(set_state(fun state->Rrbvec.fold_left apply_business_snapshot state snapshots)) in
  let fail_graph_transport state message =
    terminal_graph_state state (Transport_graph_error message)
  in
  let coordinated_read_finished = ref (fun (_:Graph_service.timeline_scope)
      (_:Wc.Uuid.t) (_:Coordination.change_application option) (_: (Wc.session * Wc.read_budget) option) (_:(Journal_graph_runtime.worker_read_result,string) result) -> ()) in
  let watch_mutation_result host reconciliation ~f =
    let map_reply map = function
      |Wc.Answered result->Wc.Answered(Result.map map result)
      |Not_admitted reason->Wc.Not_admitted reason
      |Interrupted reason->Wc.Interrupted reason in
    match reconciliation with
    |Coordination.Submission_ticket ticket->
      Coordination_host.watch host ticket ~f:(fun reply->f(map_reply(function
        |Wc.Submission_rejected error->Wc.Rejected error
        |Submission_unknown->Wc.Outcome_unknown
        |Submission_unknown_with_cause cause->Wc.Outcome_unknown_with_cause cause
        |Submission_committed receipt->Wc.Committed_pending_presentation receipt)reply))
    |Confirmation_ticket ticket->
      Coordination_host.watch host ticket ~f:(fun reply->f(map_reply(fun confirmation->Wc.Confirmed confirmation)reply))
  in
  let refuse_coordination error=Journal_graph_transport.Refused
    (Coordination_host.diagnostic_error error) in
  let attachment_chain_active chain =
    match
      Journal_graph_mutation_confirmation.Pure_insertion.recovery_status chain
    with
    | Journal_graph_mutation_confirmation.Pure_insertion.Scheduled _
    | Journal_graph_mutation_confirmation.Pure_insertion.Paused _ -> false
    | Journal_graph_mutation_confirmation.Pure_insertion.Idle -> true
  in
  let direct_capture_attachment_saving (state : state) command =
    match state.direct_capture with
    | Some capture ->
      Journal_capture.phase capture = Journal_capture.Saving
      && Journal_capture.pending_attachments capture <> []
      && Journal_capture.pending_command capture = Some command
    | None -> false
  in
  let previously_admitted_attachment_read request =
    if not !termination_in_flight then false else
    let runtime = !graph_runtime_cell in
    let state = !state_ref in
    match Journal_graph_runtime.child_snapshot runtime request with
    | Some (command, chain) ->
      attachment_chain_active chain
      && Journal_routes.child_attachment_saving state.routes command
    | None ->
      (match Journal_graph_runtime.capture_snapshot runtime request with
       | Some (command, chain) ->
         attachment_chain_active chain
         && direct_capture_attachment_saving state command
       | None -> false)
  in
  let send_coordinated_read request read =
    let owner = current_owner () in
    let coordination =
      if !termination_in_flight then
        if previously_admitted_attachment_read request then
          match active_coordination_host () with
          | Some host -> `Active host
          | None -> `Error "Journal is closing."
        else if
          Option.exists (fun owner -> runtime_owner_is_live !state_ref owner) owner
          && Option.is_some (active_coordination_host ())
        then `Cancelled
        else `Error "Journal is closing."
      else
        match ensure_coordination () with
        | Ok host -> `Active host
        | Error message -> `Error message
    in
    match owner,coordination with
    | Some owner,`Active host ->
      let application=Journal_graph_runtime.application_for_request (!graph_runtime_cell) ~request_id:request in
      let watch : type a. Wc.session option -> a Coordination.ticket -> (a -> Journal_graph_runtime.worker_read_result) -> unit =
        fun expected_session ticket outcome ->
        Coordination_host.watch_read host ticket ~f:(fun origin reply ->
          let is_changes=match read with
            |Journal_graph_runtime.Read{query=Wc.Changes _;_}|Acknowledge _->true|_->false in
          let result=match reply with
            | Wc.Answered(Ok value) ->
              let session=match expected_session,origin with Some session,_->Some session|None,Some(session,_)->Some session|_->None in
              (match session,!coordination_host with
               | Some session,Some(_,current) when Coordination_host.validate_session ~owner current session=Ok () ->Ok(outcome value)
               | _->Error "The graph execution changed before the read was delivered.")
            | Answered(Error(Wc.Stale_read _)) when is_changes ->Ok Journal_graph_runtime.Changes_retired
            | Answered(Error(Wc.Resync_required message)) when is_changes ->Ok(Journal_graph_runtime.Changes_resync message)
            | Answered(Error(Wc.Stale_read message))->Ok(Journal_graph_runtime.Read_failed{code=Logseq_db_worker.Error.Stale_read_cursor;message})
            | Answered(Error Wc.Response_budget_exceeded)->Ok(Journal_graph_runtime.Read_failed{code=Logseq_db_worker.Error.Response_too_large;message="The read exceeded its response budget."})
            | Answered(Error(Wc.Db_error error))->Ok(Journal_graph_runtime.Read_error error)
            | Answered(Error error)->Ok(Journal_graph_runtime.Read_error
                (Coordination_host.diagnostic_error error))
            | Not_admitted reason->Ok(Journal_graph_runtime.Read_error
                (Coordination_host.admission_diagnostic reason))
            | Interrupted reason->Ok(Journal_graph_runtime.Read_error
                (Coordination_host.interruption_diagnostic reason)) in
          !coordinated_read_finished owner request application origin result)
      in
      (match read with
       | Journal_graph_runtime.Read read ->
         let observed=match read.query,Journal_graph_runtime.detail_observation_input (!graph_runtime_cell) request with
           | Wc.Outline_block{uuid;_},Some(generation,maximum_children)->
             (match Rrbvec.find_opt(fun(_,actual,root)->actual=generation && root=uuid)
                (observation_wanted (!state_ref).routes),Coordination.projection(Coordination_host.view host) with
              | Some(entry_id,_,_),Some projection->
                let session=List.find_map(fun resident->if resident.Wc.phase=Wc.Open
                  && Wc.matches_scope resident.session owner then Some resident.session else None)(Wc.residents projection) in
                (match session with None->Some Journal_graph_transport.Not_ready|Some session->
                  match Wc.read_budget session ~maximum_items:read.maximum_items ~maximum_bytes:Worker_pure_data.maximum_response_bytes with
                  | Error error->Some(refuse_coordination error)
                  | Ok budget->
                    observe_projection_query ~request_id:request read.query;
                    match Coordination_host.request host session(Wc.Observe(budget,read.query)) with
                    | Error error->Some(refuse_coordination error)
                    | Ok ticket->
                      let context:Detail_observation.context={entry_id;request_generation=generation;root=uuid;
                        owner;original=request;maximum_children} in
                      let transition=Detail_observation.step !detail_observations_cell
                        (Detail_observation.Planned(context,ticket)) in
                      detail_observations_cell:=transition.next;
                      List.iter(function
                        | Detail_observation.Cancel_initial ticket->Coordination_host.post host(Coordination.Cancel ticket)
                        | Forget_initial ticket->Coordination_host.post host(Coordination.Forget ticket)
                        | Release handle->Coordination_host.post host(Coordination.Observation_returned handle)
                        | _->())transition.effects;
                      !detail_observations_changed();
                      Some Journal_graph_transport.Accepted)
              | _->None)
           | _->None in
         (match observed with Some result->result|None->
         let is_change_read =
           match read.query with Wc.Changes _ -> true | _ -> Option.is_some application in
         let plan_query =
           if is_change_read
           then Coordination_host.plan_query_when_available
           else Coordination_host.plan_query in
         match plan_query host ~owner ~maximum_items:read.maximum_items
           ~maximum_bytes:Worker_pure_data.maximum_response_bytes read.query with
          | Ok ticket->
            observe_projection_query ~request_id:request read.query;
            watch None ticket (fun value->Journal_graph_runtime.Query_result(read.query,value));
            Journal_graph_transport.Accepted
          | Error error->refuse_coordination error)
       | Confirm_readback read ->
         (match Coordination_host.reconcile_mutation host ~presentation:read.presentation read.intent with
          | Ok ticket->
            observe_projection_query ~request_id:request read.query;
            let confirmed confirmation = match Wc.confirmation_primary confirmation with
              | Wc.Confirmed_block value->Journal_graph_runtime.Query_result(read.query,value)
              | _->Read_failed{code=Logseq_db_worker.Error.Invalid_request;message="The canonical mutation target is unavailable."} in
            (match ticket with
             |Coordination.Confirmation_ticket ticket->watch (Some(Wc.presentation_session read.presentation)) ticket confirmed
             |Submission_ticket ticket->watch (Some(Wc.presentation_session read.presentation)) ticket (fun _->
               Journal_graph_runtime.Read_failed{code=Logseq_db_worker.Error.Invalid_request;message="The change is awaiting confirmation."}));
            Journal_graph_transport.Accepted
          | Error error->refuse_coordination error)
       | Acknowledge read ->
         (match Coordination_host.request host (Wc.change_batch_session read.batch)(Wc.Acknowledge_changes read.batch) with
          | Ok ticket->watch(Some(Wc.change_batch_session read.batch))ticket (fun ack->Journal_graph_runtime.Changes_acknowledged ack);Journal_graph_transport.Accepted
          | Error error->refuse_coordination error)
       )
    | _,`Cancelled->Journal_graph_transport.Cancelled
    | _,`Error message->refuse_coordination(Wc.Service_failed message)
    | _->Journal_graph_transport.Not_ready in
  let coordinated_mutation_finished=ref(fun (_:Graph_service.timeline_scope)
    (_:Wc.Uuid.t) (_:(Wc.mutation_progress,string)result)->()) in
  let coordinated_child_ack_finished=ref(fun (_:Graph_service.timeline_scope)
    (_:Wc.Uuid.t) (_:Wc.presentation) (_:(unit,string)result)->()) in
  let send_coordinated_intent request =
    match current_owner(),ensure_coordination() with
    | Some owner,Ok host ->
      (match Option.bind(Coordination.projection(Coordination_host.view host))Wc.selected with
       | Some presentation when Wc.matches_scope(Wc.presentation_session presentation)owner ->
         let session=Wc.presentation_session presentation in
         (match Result.bind (Journal_graph_runtime.worker_intent (!graph_runtime_cell) request session)
            (fun intent -> Journal_graph_runtime.bind_mutation (!graph_runtime_cell) request ~presentation ~intent
              |> Result.map (fun () -> intent)) with
          | Ok intent ->
            let rec watch ticket =
              watch_mutation_result host ticket ~f:(fun reply->
                match reply with
                | Wc.Answered(Ok(Wc.Committed_pending_presentation _))->
                  (match Coordination_host.reconcile_mutation host ~presentation intent with
                   | Ok ticket->watch ticket
                   | Error error-> !coordinated_mutation_finished owner request(Error(coordinated_error_message error)))
                | Answered(Ok progress)-> !coordinated_mutation_finished owner request(Ok progress)
                | failed-> !coordinated_mutation_finished owner request(Error
                    (Coordination_host.reply_error_message ~fallback:"The change could not be confirmed." failed))) in
            let dispatch ()=match Coordination_host.reconcile_mutation host ~presentation intent with
              | Ok ticket->watch ticket;Journal_graph_transport.Accepted
              | Error error->refuse_coordination error in
            let snapshot=match Journal_graph_runtime.capture_snapshot (!graph_runtime_cell) request with
              | Some(command,chain)->Some(`Capture(command,chain))
              | None->Option.map(fun(command,chain)->`Child(command,chain))
                (Journal_graph_runtime.child_snapshot (!graph_runtime_cell) request) in
            (match snapshot with
             | None->dispatch ()
             | Some snapshot->
               Effect.run(set_state_and_effect(fun state->
                 if not(owns_business_snapshot state snapshot) then state,Effect.ignore else
                 apply_business_snapshot state snapshot,Effect.of_thunk(fun()->
                   match dispatch () with
                   | Journal_graph_transport.Accepted->()
                   | _-> !coordinated_mutation_finished owner request
                     (Error "The entry could not be admitted."))));
               Journal_graph_transport.Accepted)
          | Error error->refuse_coordination error)
       | _->Journal_graph_transport.Not_ready)
    | _->Journal_graph_transport.Not_ready in
  let send_coordinated_child_ack request (intent,applied_presentation) =
    match current_owner(),!coordination_host with
    | Some owner,Some(_,host)->
      (match Option.bind(Coordination.projection(Coordination_host.view host))Wc.selected with
       | Some presentation when Wc.matches_scope(Wc.presentation_session presentation)owner ->
         (match Coordination_host.settle_applied_mutation host ~presentation ~applied_presentation intent with
          | Error error->refuse_coordination error
          | Ok(Coordination.Acknowledgement ticket)->
            Coordination_host.watch host ticket ~f:(fun reply->
              let result=match reply with Wc.Answered(Ok())->Ok()
                | failed->Error(Coordination_host.reply_error_message
                    ~fallback:"The child result is applied, but its acknowledgement could not finish." failed) in
              !coordinated_child_ack_finished owner request presentation result);
            Journal_graph_transport.Accepted
          | Ok(Coordination.Reconciliation ticket)->
            let bound=Journal_graph_runtime.rebind_child_ack (!graph_runtime_cell)request ~presentation in
            let rec watch ticket=watch_mutation_result host ticket ~f:(fun reply->
              match reply with
              | Wc.Answered(Ok(Wc.Committed_pending_presentation _)) when Result.is_ok bound ->
                (match Coordination_host.reconcile_mutation host ~presentation intent with
                 | Ok ticket->watch ticket
                 | Error error-> !coordinated_mutation_finished owner request(Error(coordinated_error_message error)))
              | Answered(Ok progress) when Result.is_ok bound -> !coordinated_mutation_finished owner request(Ok progress)
              | failed-> !coordinated_mutation_finished owner request(Error
                  (match bound with
                   | Error error -> coordinated_error_message error
                   | Ok () -> Coordination_host.reply_error_message ~fallback:"The child could not be reconciled." failed))) in
            watch ticket;Journal_graph_transport.Accepted)
       | _->Journal_graph_transport.Not_ready)
    | _->Journal_graph_transport.Not_ready in
  let schedule_insertion_recovery=ref(fun (_:Logseq_db_types.Graph_types.Uuid.t)
    (_:Journal_graph_mutation_confirmation.Pure_insertion.recovery)->())in
  let decorate_waiting_response (response : Journal_graph_runtime.response) =
    match response.payload with
    | Child_waiting { command; _ } ->
      resolve_waiting_response
        ~recovery_status:(Journal_graph_runtime.child_recovery_status (!graph_runtime_cell) ~command)
        response
    | Capture_waiting { command; _ } ->
      resolve_waiting_response
        ~recovery_status:(Journal_graph_runtime.capture_recovery_status (!graph_runtime_cell) ~command)
        response
    | _ -> response
  in
  let deliver_output (output : Journal_graph_runtime.output) =
    retain_business_chains output;
    List.iter
      (fun response ->
         match response.Journal_graph_runtime.payload with
         | Projection_changes _ -> ()
         | Projection_resync ->
           Journal_media_runtime.resync (!media_runtime_cell);
           Journal_asset_runtime.resync (!asset_runtime_cell)
         | _ -> ())
      output.responses;
    let delivery=Journal_graph_transport.deliver
      ~runtime:(!graph_runtime_cell)
      ~send:(fun request ->
        match Journal_graph_runtime.worker_read (!graph_runtime_cell) request with
        | Some read -> send_coordinated_read request read
        | None ->
        match Journal_graph_runtime.worker_child_ack (!graph_runtime_cell) request with
        | Some ack->send_coordinated_child_ack request ack
        | None -> send_coordinated_intent request)
      output in
    Rrbvec.iter(fun(root,recovery)-> !schedule_insertion_recovery root recovery)
      (Journal_graph_runtime.take_insertion_recoveries (!graph_runtime_cell));
    let responses = List.filter (fun response ->
      match response.Journal_graph_runtime.payload with
      | Creator_names_changed updates ->
        Journal_timeline.Store.publish_creators !timeline_store_cell updates;
        false
      | _ -> true) delivery.responses in
    let responses = List.map decorate_waiting_response responses in
    { delivery with responses }
  in
  let retire_graph_scope () =
    Journal_graph_runtime.reset (!graph_runtime_cell);
    Journal_timeline.Store.clear_creators !timeline_store_cell
  in
  let rec acknowledge_mutation ~applied_presentation intent =
    if not(Journal_graph_runtime.begin_mutation_acknowledgement (!graph_runtime_cell)intent)then () else
    let owner=current_owner() in
    let completed ?presentation success =
      run_owned owner(fun()->
        Journal_graph_runtime.finish_mutation_acknowledgement (!graph_runtime_cell)intent;
        set_state_and_effect(fun state->
      match state.pending_status with
      | Some pending when pending.mutation_id=Logseq_db_types.Graph_types.Uuid.to_string(Wc.durable_intent_id intent)
          && pending.settled_intent=Some(intent,applied_presentation) ->
        let current=match presentation,timeline_scope state,!coordination_host with
          | Some presentation,Some owner,Some(_,host)->
            Coordination.current_presentation ~owner (Coordination_host.view host)presentation
          | _->false in
        if success && current then
          {state with pending_status=None},Effect.of_thunk(fun()->
            Journal_graph_runtime.acknowledge_mutation (!graph_runtime_cell)intent)
        else {state with timeline_notice=Some(Status_pending
          "The status result is applied, but its acknowledgement could not finish.")},Effect.ignore
      | _->(match state.pending_delete with
        | Some pending when pending.mutation_id=Logseq_db_types.Graph_types.Uuid.to_string(Wc.durable_intent_id intent)
            && pending.settled_intent=Some(intent,applied_presentation)->
          let current=match presentation,timeline_scope state,!coordination_host with
            | Some presentation,Some owner,Some(_,host)->Coordination.current_presentation ~owner
                (Coordination_host.view host)presentation
            | _->false in
          if success && current then {state with pending_delete=None},Effect.of_thunk(fun()->
            Journal_graph_runtime.acknowledge_mutation (!graph_runtime_cell)intent)
          else {state with timeline_notice=Some(Delete_pending
            "The deletion result is applied, but its acknowledgement could not finish.")},Effect.ignore
        | _->state,Effect.ignore))) in
    let failed () =
      run_owned owner(fun()->Effect.of_thunk(fun()->
        Journal_graph_runtime.finish_mutation_acknowledgement (!graph_runtime_cell)intent));
      let presentation=Option.bind !coordination_host(fun(_,host)->
        Option.bind(Coordination.projection(Coordination_host.view host))Wc.selected)in
      let live=match owner,current_owner(),!coordination_host with
        | Some original,Some current,Some(_,host) when owner_key original=owner_key current ->
          Option.exists(fun presentation->Wc.matches_scope(Wc.presentation_session presentation)current)
            (Option.bind(Coordination.projection(Coordination_host.view host))Wc.selected)
        | _->false in
      if live && Option.exists(fun presentation->Journal_graph_runtime.claim_mutation_ack_recovery (!graph_runtime_cell) intent ~presentation)presentation
      then acknowledge_mutation ~applied_presentation intent
      else completed false in
    match !coordination_host with
    | None->failed ()
    | Some(_,host)->
      (match Option.bind(Coordination.projection(Coordination_host.view host))Wc.selected with
       | None->failed ()
       | Some presentation->
         (match Coordination_host.settle_applied_mutation host ~presentation ~applied_presentation intent with
          | Error _->failed ()
          | Ok(Coordination.Acknowledgement ticket)->Coordination_host.watch host ticket ~f:(function
            | Wc.Answered(Ok())->completed ~presentation true
            | _->failed ())
          | Ok(Coordination.Reconciliation ticket)->
            Journal_graph_runtime.finish_mutation_acknowledgement (!graph_runtime_cell)intent;
            (match Journal_graph_runtime.pending_mutation (!graph_runtime_cell)
                ~mutation_id:(Logseq_db_types.Graph_types.Uuid.to_string(Wc.durable_intent_id intent)) with
             | None->watch_mutation_result host ticket ~f:(fun _->failed ())
             | Some request->
               Effect.run(set_state(fun state->match state.pending_status with
                 | Some pending when pending.settled_intent=Some(intent,applied_presentation)->
                   {state with pending_status=Some{pending with settled_intent=None}}
                 | _->(match state.pending_delete with
                   | Some pending when pending.settled_intent=Some(intent,applied_presentation)->
                     {state with pending_delete=Some{pending with settled_intent=None}}
                   | _->state)));
               let finish result=Option.iter(fun owner-> !coordinated_mutation_finished owner request result)owner in
               let bound=Journal_graph_runtime.bind_mutation (!graph_runtime_cell) request ~presentation ~intent in
               let rec watch ticket=watch_mutation_result host ticket ~f:(function
                 | Wc.Answered(Ok(Wc.Committed_pending_presentation _))->
                   (match Coordination_host.reconcile_mutation host ~presentation intent with
                    | Ok ticket->watch ticket
                    | Error error->finish(Error(coordinated_error_message error)))
                 | Wc.Answered(Ok progress)->finish(Ok progress)
                 | failed->finish(Error(match bound with
                   | Error error->coordinated_error_message error
                   | Ok ()->Coordination_host.reply_error_message ~fallback:"The change could not be confirmed." failed))) in
               watch ticket))) in
  mutation_acknowledgements_changed:=(fun()->
    match !coordination_host,timeline_scope !state_ref with
    |Some(_,host),Some owner->
      let view=Coordination_host.view host in
      (match Option.bind(Coordination.projection view)Wc.selected with
       |Some presentation when Coordination.current_presentation ~owner view presentation->
         let settled=match (!state_ref).pending_status with
           |Some pending->pending.settled_intent
           |None->Option.bind (!state_ref).pending_delete(fun pending->pending.settled_intent)in
         Option.iter(fun(intent,applied_presentation)->
           if applied_presentation<>presentation &&
             Journal_graph_runtime.claim_mutation_ack_recovery (!graph_runtime_cell)intent ~presentation
           then acknowledge_mutation ~applied_presentation intent)settled
       |_->())
    |_->());
  let rec apply_graph_responses set_state_and_effect responses =
    if responses = [] then Effect.ignore else
    set_state_and_effect (fun state ->
      let state, effects = List.fold_left (fun (state, effects) response ->
        let response=match response.Journal_graph_runtime.payload with
          | Capture_projection_ready{command;presentation;_} when not(
              match timeline_scope state,!coordination_host with
              | Some owner,Some(_,host)->Coordination.current_presentation ~owner(Coordination_host.view host)presentation
              | _->false)->Journal_graph_runtime.{payload=Capture_waiting{command;
                message="The Capture confirmation belongs to an earlier presentation."}}
          | Capture_projection_settled{command;presentation;_} when not(
              match timeline_scope state,!coordination_host,presentation with
              | Some owner,Some(_,host),Some presentation->Coordination.current_presentation ~owner(Coordination_host.view host)presentation
              | _->false)->Journal_graph_runtime.{payload=Capture_waiting{command;
                message="The Capture acknowledgement belongs to an earlier presentation."}}
          | Child_projection_ready{command;presentation;_} when not(
              match timeline_scope state,!coordination_host with
              | Some owner,Some(_,host)->Coordination.current_presentation ~owner(Coordination_host.view host)presentation
              | _->false)->
            Journal_graph_runtime.{payload=Child_failed{mutation_id=command.mutation_id;block_id=command.block_id;
              failure=Projection_failure "The child confirmation belongs to an earlier presentation."}}
          | Child_projection_settled{command;presentation;_} when not(
              match timeline_scope state,!coordination_host,presentation with
              | Some owner,Some(_,host),Some presentation->Coordination.current_presentation ~owner(Coordination_host.view host)presentation
              | _->false)->
            Journal_graph_runtime.{payload=Child_failed{mutation_id=command.mutation_id;block_id=command.block_id;
              failure=Projection_failure "The child cleanup belongs to an earlier presentation."}}
          | Mutation_settled(intent,presentation,_) when not(
              match timeline_scope state,!coordination_host with
              | Some owner,Some(_,host)->Coordination.current_presentation ~owner (Coordination_host.view host)presentation
              | _->false)->
            (match state.pending_status with
             | Some pending when pending.mutation_id=Logseq_db_types.Graph_types.Uuid.to_string(Wc.durable_intent_id intent)->
               Journal_graph_runtime.{payload=Mutation_waiting{mutation_id=pending.mutation_id;block_id=pending.block_id;
                 message="The confirmation belongs to an earlier presentation."}}
             | _->(match state.pending_delete with
               | Some pending when pending.mutation_id=Logseq_db_types.Graph_types.Uuid.to_string(Wc.durable_intent_id intent)->
                 Journal_graph_runtime.{payload=Mutation_waiting{mutation_id=pending.mutation_id;block_id=pending.block_id;
                   message="The deletion confirmation belongs to an earlier presentation."}}
               | _->Journal_graph_runtime.{payload=Reference_sources_changed []}))
          | _->response in
        let completion = match response.Journal_graph_runtime.payload with
          | Admission_inspected { request; observation } ->
            Some (Admission_refresh.Inspection_completed (request, Inspected observation))
          | Admission_unavailable request ->
            Some (Admission_refresh.Inspection_completed (request, Inspection_unavailable))
          | _ -> None in
        match completion with
        | None ->
          let next, after_install =
            step_root_with_effects state (Completed response)
          in
          let effects = List.rev_append after_install effects in
          report_app_response state next response;
          let effects=match response.payload,!coordination_host with
            | Journal_graph_runtime.Capture_projection_ready{root;round;command;presentation;result;failure},Some _ ->
              let applied=owns_capture next command && (match result,failure with
                | Block_captured{block;_},_->Journal_timeline_state.find_block next.timeline
                    ~block_id:command.block_id=Some block
                | Mutation_failed _,Some error->next.capture_error=Some(Local_capture_failure(coordinated_error_message error))
                | _->false) in
              if not applied then effects else
                let owner=timeline_scope next in
                Effect.of_thunk(fun()->run_owned owner(fun()->
                  Effect.bind(Effect.of_thunk(fun()->deliver_output
                    (Journal_graph_runtime.child_projection_applied (!graph_runtime_cell) ~root ~round ~presentation)))
                    ~f:(fun delivery->apply_graph_responses set_state_and_effect delivery.responses)))::effects
            | Journal_graph_runtime.Child_projection_ready{root;round;command;presentation;result;failure},Some _ ->
              let applied=match result with
                | Child_created{child;parent;_}->Journal_routes.child_projection_applied next.routes ~command ~child ~parent
                    ~error:(Option.map coordinated_error_message failure)
                | Child_failed{failure;_}->Journal_routes.child_failure_applied next.routes ~command
                    ~message:(failure_source_message failure)
                | _->false in
              if not applied then effects else
                let owner=timeline_scope next in
                Effect.of_thunk(fun()->run_owned owner(fun()->
                  Effect.bind(Effect.of_thunk(fun()->deliver_output
                    (Journal_graph_runtime.child_projection_applied (!graph_runtime_cell) ~root ~round ~presentation)))
                    ~f:(fun delivery->apply_graph_responses set_state_and_effect delivery.responses)))::effects
            | Journal_graph_runtime.Mutation_settled(intent,presentation,_),Some _->
              let acknowledgement=Effect.of_thunk(fun()->acknowledge_mutation ~applied_presentation:presentation intent) in
              acknowledgement::effects
            | _->effects in
          next, effects
        | Some event ->
          let transition = Admission_refresh.step state.admission_refresh event in
          ( { state with admission_refresh = transition.next }
          , run_admission_effects set_state_and_effect transition.effects :: effects ))
        (state, []) responses in
      state, Effect.many (List.rev effects))
  and run_admission_effects set_state_and_effect effects =
    effects
    |> List.map (fun (Admission_refresh.Inspect_admission request) ->
      if request.graph_generation <> !state_ref.graph_state.generation
      then Effect.ignore
      else Effect.bind
        (Effect.of_thunk (fun () ->
           deliver_output (submit (Journal_graph_request.Inspect_admission request))))
        ~f:(fun delivery -> apply_graph_responses set_state_and_effect delivery.responses))
    |> Effect.many
  in
  let retry_media_change_application () =
    let generation= !state_ref.next_request_generation in
    Effect.bind(Effect.of_thunk(fun()->match !coordination_host with
      | None->Journal_graph_runtime.{requests=[];responses=[]}
      | Some(_,host)->Journal_graph_runtime.retry_failed_change_application (!graph_runtime_cell)
          ~view:(Coordination_host.view host) ~request_generation:generation))
      ~f:(fun output->if output.Journal_graph_runtime.requests=[] then Effect.ignore else
        Effect.bind(set_state(fun state->{state with next_request_generation=
          Int64.max state.next_request_generation(Int64.succ generation)})) ~f:(fun()->
          Effect.bind(Effect.of_thunk(fun()->deliver_output output))
            ~f:(fun delivery->apply_graph_responses set_state_and_effect delivery.responses)))
  in
  resume_media_change_application:=retry_media_change_application;
  let trigger_admission set_state_and_effect ~graph_generation ~graph_open =
    match current_owner() with
    | Some owner when owner.graph_generation=graph_generation ->
      set_state_and_effect (fun state ->
        let transition =
          Admission_refresh.step state.admission_refresh
            (Refresh_requested { graph_generation; graph_open })
        in
        ( { state with admission_refresh = transition.next }
        , run_admission_effects set_state_and_effect transition.effects ))
    | _ -> Effect.ignore
  in
  let apply_delivery_responses state delivery =
    step_root_delivery ~on_error:fail_graph_transport state delivery
  in
  let send request =
    Effect.bind
      (Effect.of_thunk (fun () -> deliver_output (submit request)))
      ~f:(fun delivery ->
        set_state_and_effect (fun state -> apply_delivery_responses state delivery))
  in
  retained_insertions_changed:=(fun()->
    match current_owner(),!coordination_host with
    |Some owner,Some(_,host)->
      let view=Coordination_host.view host in
      (match Option.bind(Coordination.projection view)Wc.selected with
       |Some presentation when Coordination.current_presentation ~owner view presentation->
         activate_runtime owner;
         let runtime= !graph_runtime_cell in
         let capture=Option.bind (!state_ref).direct_capture(resumable_capture ~runtime)in
         let module Mutations=Set.Make(String)in
         let children=resumable_children ~runtime (!state_ref).routes in
         let candidates=Rrbvec.fold_left(fun names((command:Journal_graph_projection.create_child),_)->
           Mutations.add command.mutation_id names)Mutations.empty children in
         if capture<>None || not(Rrbvec.is_empty children)then
           Effect.run(set_state_and_effect(fun state->
             let runtime= !graph_runtime_cell in
             let capture=Option.bind capture(fun command->Option.bind state.direct_capture(fun current->
               match resumable_capture ~runtime current with
               | Some current_command when current_command=command ->
                 let capture,retry=Journal_capture.retry_attempt current in
                 (match retry with
                  | Some (Journal_capture.Retry_capture request)->Some(capture,request)
                  | Some (Journal_capture.Retry_asset _)|None->None)
               | _ -> None))in
             let children=resumable_children ~runtime state.routes |> Rrbvec.filter(fun((current:Journal_graph_projection.create_child),_)->
               Mutations.mem current.mutation_id candidates)in
             let state=match capture with
               | None->state
               | Some(capture,_)->
                 let capture_error,capture_error_owner=
                   match state.capture_error_owner with
                   | Some(Detail_composer _)->state.capture_error,state.capture_error_owner
                   | Some Timeline_composer|None->
                     Some(Local_capture_failure resuming_retry_message),Some Timeline_composer in
                 {state with direct_capture=Some capture;capture_error;capture_error_owner}in
             let routes=Rrbvec.fold_left(fun routes((command:Journal_graph_projection.create_child),_)->
               route_state routes
                 (Await_child_confirmation
                    { block_id = command.Journal_graph_projection.block_id
                    ; message = resuming_retry_message
                    }))state.routes children in
             let children_effect=Rrbvec.fold_left(fun accumulated(command,_)->
               Effect.bind accumulated ~f:(fun()->send(Journal_graph_request.Create_child command)))Effect.ignore children in
             {state with routes},Effect.many(children_effect::
               Option.fold ~none:[] ~some:(fun(_,request)->[send request])capture)))
       |_->())
    |_->());
  coordinated_read_finished := (fun owner request application origin result ->
    if runtime_owner_is_live !state_ref owner then run_owned (Some owner) (fun () ->
      if not(Journal_graph_runtime.owns_read (!graph_runtime_cell) request) then Effect.ignore else
      let result=match result,origin,!coordination_host with
        | Ok _,Some(session,_),Some(_,host)
          when Coordination_host.validate_session ~owner host session<>Ok ()->
          Error "The graph execution changed before the read was applied."
        | Ok _,Some _,None->Error "The read lost its Worker binding."
        | _->result in
      let result=match Journal_graph_runtime.mutation_presentation (!graph_runtime_cell) request,!coordination_host with
        | Some presentation,Some(_,host) when not(Coordination.current_presentation(Coordination_host.view host)presentation)->
          Error "The confirmation belongs to an earlier presentation."
        | Some _,None->Error "The confirmation lost its Worker binding."
        | _->result in
      let application,result=match result,!coordination_host with
        | Ok(Journal_graph_runtime.Query_result(Wc.Changes _,batch)),Some(_,host) ->
          let view=Coordination_host.view host in
          if not(Coordination.owns_change_batch view batch)
             || (Coordination.change_application_started view batch && Coordination.change_application_error view batch=None)
          then None,Ok Journal_graph_runtime.Changes_retired
          else (match Coordination_host.begin_change_application host batch ~root:request with
            | Ok token when Journal_graph_runtime.set_change_application (!graph_runtime_cell) ~request_id:request token ->Some token,result
            | _->None,Error "The graph change application could not be started.")
        | _->application,result in
      let resync_generation= !state_ref.next_request_generation in
      let prepare=match result with
        | Ok(Journal_graph_runtime.Changes_resync _)->set_state(fun state->{state with next_request_generation=Int64.max state.next_request_generation(Int64.succ resync_generation)})
        | _->Effect.ignore in
      let asset_projection_error=ref None in
      let output=match result with
        | Ok result ->
          Journal_graph_runtime.with_read_projection (!graph_runtime_cell) ~request_id:request ~f:(fun()->
          let asset_error_before=Journal_asset_runtime.projection_read_error (!asset_runtime_cell) in
          (match result with
           | Journal_graph_runtime.Query_result (query,value) ->
             Journal_media_runtime.observe_query_result (!media_runtime_cell)
               ~request_id:request query value;
             Journal_asset_runtime.observe_query_result (!asset_runtime_cell)
               ~request_id:request query value
           | Read_failed _ | Read_error _ | Changes_acknowledged _ | Changes_resync _ | Changes_retired ->
             forget_projection_request request);
          asset_projection_error :=
            (if asset_error_before=None then Journal_asset_runtime.projection_read_error (!asset_runtime_cell)
             else None));
          Journal_graph_runtime.receive_worker_read ~resync_generation ?origin (!graph_runtime_cell) ~request_id:request result
        | Error message -> forget_projection_request request;
          Journal_graph_runtime.fail_request (!graph_runtime_cell) request ~message in
      Effect.bind prepare ~f:(fun()->
      Effect.bind (Effect.of_thunk(fun()->deliver_output output)) ~f:(fun delivery ->
        Effect.bind (apply_graph_responses set_state_and_effect delivery.responses) ~f:(fun()->
          let media_error=Hashtbl.fold(fun root (_view:Journal_media_runtime.view) found->
            match found,Journal_media_runtime.projection_read_error (!media_runtime_cell) ~root with None,Some message->Some message|_->found)(!media_changes_cell)None in
          let projection_error=match media_error with
            | Some _->media_error
            | None-> !asset_projection_error in
          Effect.bind(flush_media set_state) ~f:(fun()->
          Option.iter(fun token->Option.iter(fun(_,host)->Coordination_host.post host
            (Coordination.Change_consumer_applied(token,request,
              match result,delivery.error,projection_error with
              | Error message,_,_|_,Some message,_|_,_,Some message->Error(Wc.Service_failed message)
              | _->Ok())))!coordination_host) application;
          set_state(fun state->match delivery.error with
            | None->state
            | Some message when Option.is_some state.feed_refresh->fail_feed_transport state message
            | Some message->fail_graph_transport state message)))))));
  coordinated_child_ack_finished := (fun owner request presentation result ->
    if runtime_owner_is_live !state_ref owner then run_owned(Some owner)(fun()->
      let current=match !coordination_host with
        | Some(_,host)->Coordination.current_presentation ~owner(Coordination_host.view host)presentation
        | None->false in
      let result=if current then result else Error "The child result needs the current presentation before cleanup." in
      let output=Journal_graph_runtime.receive_child_ack (!graph_runtime_cell)request result in
      Effect.bind(Effect.of_thunk(fun()->deliver_output output))~f:(fun delivery->
        apply_graph_responses set_state_and_effect delivery.responses)));
  coordinated_mutation_finished := (fun owner request result ->
    if runtime_owner_is_live !state_ref owner then run_owned(Some owner)(fun()->
      let result=match result,!coordination_host with
        | Ok(Wc.Confirmed confirmation),Some(_,host) when not(
            Option.fold ~none:false ~some:(fun owner->Coordination.current_presentation ~owner
              (Coordination_host.view host)(Wc.confirmation_presentation confirmation))(timeline_scope !state_ref))->
          Error "The confirmation belongs to an earlier presentation."
        | Ok(Wc.Confirmed _),None->Error "The confirmation lost its Worker binding."
        | _->result in
      let output=match result with
        | Ok progress->Journal_graph_runtime.receive_mutation (!graph_runtime_cell)request progress
        | Error message->Journal_graph_runtime.mutation_waiting (!graph_runtime_cell)request message in
      Effect.bind(Effect.of_thunk(fun()->deliver_output output))~f:(fun delivery->
        apply_graph_responses set_state_and_effect delivery.responses)));
  detail_observations_changed := (fun()->
    let owner=current_owner() in
    run_owned owner(fun()->Effect.of_thunk(fun()->match !coordination_host with
      | None->()
      | Some(_,host)->
        let cleanup=Detail_observation.step !detail_observations_cell
          (Detail_observation.Retain(observation_wanted (!state_ref).routes)) in
        let updates=Detail_observation.step cleanup.next
          (Detail_observation.Inspect(Coordination_host.view host)) in
        detail_observations_cell:=updates.next;
        let live context=match Journal_routes.at_entry (!state_ref).routes ~entry_id:context.Detail_observation.entry_id with
          | Some route->Journal_routes.detail_request_generation route=context.request_generation
            && Journal_routes.detail_block_id route=Some(Wc.Uuid.to_string context.root)
            && runtime_owner_is_live !state_ref context.owner
          | None->false in
        let forward context sample (request:Wc.Uuid.t)=
          observe_projection_query ~request_id:request
            (Wc.Outline_block{uuid=context.Detail_observation.root;revision=None});
          !coordinated_read_finished context.Detail_observation.owner request None
            (Some(Wc.observation_session sample.Wc.observation,Wc.observation_budget sample.observation))
            (Ok(Journal_graph_runtime.Query_result(Wc.Outline_block{uuid=context.Detail_observation.root;revision=None},sample.value))) in
        let interpret = function
          | Detail_observation.Cancel_initial ticket->Coordination_host.post host(Coordination.Cancel ticket)
          | Forget_initial ticket->Coordination_host.post host(Coordination.Forget ticket)
          | Release handle->Coordination_host.post host(Coordination.Observation_returned handle)
          | Initial(context,sample) when live context ->
            let session=Wc.observation_session sample.observation in
            (match Coordination_host.validate_session ~owner:context.owner host session with
             | Error _->()
             | Ok()->
               !coordinated_read_finished context.owner context.original None
               (Some(session,Wc.observation_budget sample.observation))
               (Ok(Journal_graph_runtime.Query_result(Wc.Outline_block{uuid=context.Detail_observation.root;revision=None},sample.value))))
          | Updated(context,sample) when live context ->
            let session=Wc.observation_session sample.observation in
            (match Coordination_host.validate_session ~owner:context.owner host session with
             | Error _->()
             | Ok()->
               let block_id=Wc.Uuid.to_string context.root in
               (match sample.value with
                | Worker_pure_data.V2_missing_block _->
                  Effect.run(set_state_and_effect(fun state->
                    {state with routes=route_state state.routes (Observed_missing
                      { entry_id = context.entry_id; request_generation = context.request_generation; block_id })},
                    Effect.of_thunk(fun()->forward context sample
                      (Journal_graph_runtime.plan_observed_block (!graph_runtime_cell) ~root:context.root))))
                | Worker_pure_data.V2_present_block _->
                  let route=Journal_routes.at_entry (!state_ref).routes ~entry_id:context.entry_id |> Option.get in
                  (match Journal_routes.route route with
                   | Journal_routes.Detail->forward context sample
                     (Journal_graph_runtime.plan_observed_block (!graph_runtime_cell) ~root:context.root)
                   | _->Effect.run(set_state_and_effect(fun state->
                     let routes=route_state state.routes (Observed_present
                       { entry_id = context.entry_id; request_generation = context.request_generation; block_id }) in
                     favorites_event {state with routes} Invalidate,Effect.of_thunk(fun()->forward context sample
                       (Journal_graph_runtime.plan_observed_detail (!graph_runtime_cell)
                         ~generation:context.request_generation ~limit:context.maximum_children ~root:context.root)))))))
          | Rejected(context,error) when live context ->
            Effect.run(set_state(fun state->match error with
              | Wc.Db_error error->record_worker_error state ~operation:"observeBlock" ~phase:"observation" error
              | _->report_ui_error state ~operation:"observeBlock" ~phase:"observation"
                ~message:(coordinated_error_message error)))
          | Failed(context,error) when live context ->
            !coordinated_read_finished context.owner context.original None None (Error(coordinated_error_message error));
            Effect.run(set_state(fun state->match error with
              | Wc.Db_error error->record_worker_error state ~operation:"observeBlock" ~phase:"observation" error
              | _->report_ui_error state ~operation:"observeBlock" ~phase:"observation"
                ~message:(coordinated_error_message error)))
          | _->() in
        List.iter interpret cleanup.effects;
        List.iter interpret updates.effects)));
  let observe_graph_state
        set_state
        set_state_and_effect
        (graph_state : Logseq_db_worker.graph_state)
    =
    if Option.exists(fun owner->not(runtime_owner_is_live !state_ref owner))(current_owner())
    then Effect.ignore else
    let update =
      set_state_and_effect (fun state ->
        let state =
          match graph_state.phase, graph_state.error with
          | Graph_failed, Some error
            when state.graph_state.phase <> Graph_failed
                 || state.graph_state.generation <> graph_state.generation ->
            if graph_lifecycle_owns_publication error
            then record_worker_error state ~operation:"graphLifecycle" error
            else state
          | Graph_failed, Some _
          | Graph_failed, None
          | Graph_closed, _
          | Graph_opening, _
          | Graph_open, _
          | Graph_closing, _ -> state
        in
        let graph_error =
          match graph_state.phase, graph_state.error with
          | Graph_failed, Some error ->
            List.find_opt
              (fun occurrence -> occurrence.error == error)
              state.worker_errors
            |> Option.map (fun occurrence -> Worker_graph_error occurrence)
          | Graph_failed, None
          | Graph_closed, _
          | Graph_opening, _
          | Graph_open, _
          | Graph_closing, _ -> None
        in
        let state, after_install =
          if
            state.graph_state.generation <> graph_state.generation
            || state.graph_state.graph_id <> graph_state.graph_id
          then
            root_event
              (Graph_replaced
                 { generation = graph_state.generation; graph_id = graph_state.graph_id })
              state
          else state, Effect.ignore
        in
        ( { state with
          graph_state
        ; write_enabled =
            (if graph_state.phase = Graph_open then state.write_enabled else false)
        ; graph_ready =
            (if graph_state.phase = Graph_open then state.graph_ready else false)
        ; graph_error
          }
        , after_install ))
    in
    if
      graph_state.phase <> Graph_open
      || Option.fold
           ~none:false
           ~some:(fun (generation, _) -> generation <> graph_state.generation)
           !copy_owner
    then cancel_copy ();
    let start_graph =
      match graph_state.phase with
      | Graph_open when not (Option.fold ~none:false
          ~some:(fun (owner:Graph_service.timeline_scope)->
            Some owner.graph_id=graph_state.graph_id && owner.graph_generation=graph_state.generation)
          (current_owner())) -> Effect.ignore
      | Graph_open ->
        let graph_key =
          Option.map Logseq_db_types.Graph_types.Uuid.to_string graph_state.graph_id
          |> Option.value ~default:"local"
        in
        if !started_graph_generation = Some (graph_key, graph_state.generation)
        then Effect.ignore
        else (
          started_graph_generation := Some (graph_key, graph_state.generation);
          startup_feed_load_time := Some (Unix.gettimeofday ());
          log_startup_stage ~stage:"app.graph_open.load_feed_start" ();
          retire_graph_scope ();
          let current = !state_ref in
          let graph_info = Journal_graph_runtime.start (!graph_runtime_cell) in
          let feed_generation = current.next_request_generation in
          let feed_output =
            match current.calendar with
            | None -> Journal_graph_runtime.{ requests = []; responses = [] }
            | Some calendar ->
              let criteria = Option.fold ~none:Timeline_filter.all
                  ~some:(fun id -> Timeline_filter.applied (saved_filters id calendar)) graph_state.graph_id in
              let days = Journal_filter_date.resolve_days (Timeline_filter.time criteria) ~today:(Journal_calendar.local_day calendar) in
              Journal_graph_runtime.set_timeline_filter (!graph_runtime_cell)
                ~tags:(Timeline_filter.tags criteria) ~statuses:(Timeline_filter.statuses criteria) ~days;
              submit
                (Journal_graph_request.Load_feed
                   { cursor = None; root_limit = initial_feed_root_limit
                   ; day_limit = feed_day_limit
                   ; request_generation = feed_generation
                   })
          in
          let output =
            Journal_graph_runtime.
              { requests = graph_info :: feed_output.requests
              ; responses = feed_output.responses
              }
          in
          let prepare =
            set_state (fun state ->
              let state =
                { state with
                  favorites =
                    initial_favorites ~graph_generation:graph_state.generation
                ; favorites_media_roots = Rrbvec.empty
                ; favorites_requests = []
                }
              in
              step_root state (Initial_feed_started
                { request_generation = feed_generation
                ; local_day = Option.map Journal_calendar.local_day state.calendar
                }))
          in
          Effect.bind prepare ~f:(fun () ->
            Effect.bind
              (Effect.of_thunk (fun () ->
                 refresh_assets
                   ~graph_generation:graph_state.generation
                   !state_ref.calendar;
                 deliver_output output))
              ~f:(fun delivery ->
                set_state_and_effect (fun state -> apply_delivery_responses state delivery))))
      | Graph_closed | Graph_opening | Graph_closing | Graph_failed ->
        retire_graph_scope ();
        started_graph_generation := None;
        Journal_asset_runtime.shutdown (!asset_runtime_cell);
        Effect.ignore
    in
    Effect.bind update ~f:(fun () ->
      Effect.many
        [ start_graph
        ; trigger_admission
            set_state_and_effect
            ~graph_generation:graph_state.generation
            ~graph_open:(graph_state.phase = Graph_open)
        ])
  in
  let import_sources_pending owner=Rrbvec.exists(fun host->
    Coordination.import_sources_pending(Coordination_host.view host) ~owner:(Some owner))(all_coordination_hosts()) in
  let release_runtime_staging () =
    if Option.exists import_sources_pending(current_owner()) then () else (
    Queue.iter (fun (_,_,staged)->run_cleanup(Rrbvec.singleton(Discard_staged_file staged))) (!capture_import_queue_cell);
    Queue.clear (!capture_import_queue_cell);
    Hashtbl.iter (fun _ entry->run_cleanup(cleanup_batches [entry.batch])) (!capture_staged_items_cell);
    Hashtbl.clear (!capture_staged_items_cell))
  in
  let capture_imports_queued_here () =
    (not (Queue.is_empty !capture_import_queue_cell))
    || Hashtbl.length !capture_staged_items_cell > 0
  in
  let state_has_pending_capture_imports (state : state) =
    Option.is_some state.capture_imports
    || Option.exists
         (fun capture ->
            Journal_capture.phase capture = Journal_capture.Saving
            && Option.is_some (Journal_capture.asset_import capture))
         state.direct_capture
    || Journal_routes.has_pending_asset_import state.routes
  in
  let runtime_has_pending_attachment_save (state : state) =
    let runtime = !graph_runtime_cell in
    Rrbvec.exists
      (fun ((command : Journal_graph_projection.create_child), chain) ->
         attachment_chain_active chain
         && Journal_routes.child_attachment_saving state.routes command)
      (Journal_graph_runtime.retained_child_chains runtime)
    ||
    match state.direct_capture with
    | Some capture ->
      Option.exists
        (fun command ->
           direct_capture_attachment_saving state command
           && Option.exists attachment_chain_active
                (Journal_graph_runtime.capture_chain runtime ~command))
        (Journal_capture.pending_command capture)
    | None -> false
  in
  let runtime_has_pending_capture_imports (state : state option) () =
    capture_imports_queued_here ()
    || Option.exists state_has_pending_capture_imports state
    || Option.exists runtime_has_pending_attachment_save state
  in
  let live_runtime_has_pending_capture_imports () =
    let current=snapshot_cells () and active= !active_runtime and previous= !processing_owner in
    Fun.protect ~finally:(fun()->
      List.iter(fun restore->restore())current;
      active_runtime:=active;processing_owner:=previous)
      (fun()->
        let active_live=Option.bind active(fun key->
          Option.bind(Hashtbl.find_opt runtime_owners key)(fun owner->
            if runtime_owner_is_live !state_ref owner then Some key else None)) in
        Option.exists (fun key ->
          let state = Option.bind (Hashtbl.find_opt runtime_owners key) (fun owner ->
            state_for_runtime key owner) in
          runtime_has_pending_capture_imports state ()) active_live
        || (Hashtbl.to_seq runtime_owners |> Seq.exists(fun(key,owner)->
          not(Option.exists(fun active->active=key)active_live)
          && runtime_owner_is_live !state_ref owner
          && Option.exists(fun restore->
            List.iter(fun restore->restore())restore;
            let state = state_for_runtime key owner in
            runtime_has_pending_capture_imports state ()) (Hashtbl.find_opt runtime_sessions key))))
  in
  let retire_absent_runtimes next =
    let restore=snapshot_cells () and active= !active_runtime and previous= !processing_owner in
    let retired=Hashtbl.to_seq runtime_owners |> List.of_seq
      |> List.filter(fun (_,owner)->not(runtime_owner_is_live next owner)) in
    List.iter (fun (key,owner)->
      Option.iter (List.iter(fun restore->restore ())) (Hashtbl.find_opt runtime_sessions key);
      processing_owner:=Some owner;active_runtime:=Some key;
      let pending=Hashtbl.to_seq worker_owners |> List.of_seq
        |> List.filter_map(fun(id,scope)->if owner_key scope=key then Some id else None) in
      List.iter(fun id->Worker.cancel client ~request_id:id) pending;
      retire_graph_scope ();
      Journal_media_runtime.reset (!media_runtime_cell) ~graph_generation:None;
      Journal_asset_runtime.shutdown (!asset_runtime_cell);
      Hashtbl.replace retired_runtimes key (owner,snapshot_cells ());
      Hashtbl.remove runtime_sessions key;Hashtbl.remove runtime_owners key;
      Hashtbl.remove pending_change_notices key) retired;
    List.iter(fun restore->restore ()) restore;active_runtime:=active;processing_owner:=previous
  in
  let retired_runtime_io=ref Rrbvec.empty in
  let drain_retired_runtimes () =
    retired_runtime_io:=Rrbvec.empty;
    let current=snapshot_cells () and active= !active_runtime and previous= !processing_owner in
    Hashtbl.to_seq retired_runtimes |> List.of_seq |> List.iter(fun(key,(owner,restore))->
      List.iter(fun restore->restore ()) restore;active_runtime:=Some key;processing_owner:=Some owner;
      Journal_media_runtime.pump (!media_runtime_cell);Journal_asset_runtime.pump (!asset_runtime_cell);
      save_runtime ();
      let io_pending=(Hashtbl.to_seq_values worker_owners |> Seq.exists(fun scope->owner_key scope=key))
        || not(Journal_media_runtime.idle (!media_runtime_cell))
        || not(Journal_asset_runtime.idle (!asset_runtime_cell)) in
      if io_pending then retired_runtime_io:=Rrbvec.push_back !retired_runtime_io owner;
      if not io_pending && not(import_sources_pending owner) then (
        release_runtime_staging ();Hashtbl.remove retired_runtimes key));
    List.iter(fun restore->restore ()) current;active_runtime:=active;processing_owner:=previous
  in
  let with_live_runtime_resources action =
    let restore=snapshot_cells() and active= !active_runtime and previous= !processing_owner in
    Hashtbl.to_seq runtime_owners |> List.of_seq |> List.iter(fun(key,owner)->
      Option.iter(fun saved->List.iter(fun restore->restore())saved;
        active_runtime:=Some key;processing_owner:=Some owner;action();save_runtime())
        (Hashtbl.find_opt runtime_sessions key));
    List.iter(fun restore->restore())restore;active_runtime:=active;processing_owner:=previous in
  coordination_assets_changed:=(fun updates->with_live_runtime_resources(fun()->
    match current_owner(),!coordination_host with
    |Some owner,Some(_,host)->
      let view=Coordination_host.view host in
      let projection=Coordination.projection view in
      let session=Option.bind projection(fun projection->List.find_map(fun resident->
        if resident.Wc.phase=Wc.Open && Wc.matches_scope resident.session owner then Some resident.session else None)
        (Wc.residents projection)) in
      (match projection,session with
       |Some projection,Some session->
         let binding=Wc.projection_binding projection in
         Journal_media_runtime.bind_coordinated_resources
           ~upload_notices:(fun () -> Coordination.session_asset_notices view session)
           (!media_runtime_cell) binding;
         Journal_asset_runtime.bind_coordinated_resources (!asset_runtime_cell) binding;
         Rrbvec.iter(fun notice->
           let current()=match !coordination_host with
             |Some(_,actual) when actual==host->
               Coordination_host.validate_session ~owner actual (Wc.asset_notice_session notice)=Ok()
               && (match Wc.asset_notice_demand notice with
                 |None->true
                 |Some demand->List.mem notice (Coordination.asset_notices (Coordination_host.view actual) demand))
             |_->false in
           let apply()=if not(current()) then false else (
             Journal_media_runtime.notice (!media_runtime_cell) notice;
             Journal_asset_runtime.notice (!asset_runtime_cell) notice;true) in
           if current() then (
             let delivery=match Journal_asset_runtime.notice_reads (!asset_runtime_cell) notice with
               |[request_id]->apply_asset_read ~request_id ~result:(Ok()) ~f:(fun()->apply(),false)
               |[]->Effect.of_thunk(fun()->ignore(apply():bool))
               |_->assert false in
             Effect.run delivery))updates;
            Journal_asset_runtime.pump (!asset_runtime_cell);
            Journal_media_runtime.pump (!media_runtime_cell);
            Effect.run(flush_media set_state)
       |_->Journal_media_runtime.retire_coordinated_resources (!media_runtime_cell);
         Journal_asset_runtime.retire_coordinated_resources (!asset_runtime_cell);
         Effect.run(flush_media set_state))
    |_->()));
  let retry_failed_graph_handoff host =
    with_live_runtime_resources(fun()->
      Journal_media_runtime.retire_coordinated_resources (!media_runtime_cell);
      Journal_asset_runtime.retire_coordinated_resources (!asset_runtime_cell);
      Effect.run(flush_media set_state));
    Coordination_host.post host Coordination.Retry_bootstrap in
  let legacy_host_joins=ref Rrbvec.empty in
  let progress_legacy_host_joins () =
    retire_absent_runtimes !state_ref;
    drain_retired_runtimes();
    legacy_host_joins:=Rrbvec.filter(fun(host,id)->
      let blocked owner=Coordination_host.host_change_blocks host ~owner in
      let pending=(Hashtbl.to_seq_values runtime_owners |> Seq.exists blocked)
        || Rrbvec.exists blocked !retired_runtime_io
        || (Hashtbl.to_seq_values worker_owners |> Seq.exists blocked) in
      match Coordination.handoff(Coordination_host.view host)id with
      |Some(Wc.Quiescing _)->
        if pending || Coordination.projection(Coordination_host.view host)=None then true
        else (Coordination_host.post host(Coordination.Legacy_handoff_completed(id,Ok()));false)
      |_->false)!legacy_host_joins in
  let set_root_state_and_effect transition : unit Effect.t = fun()->send_action(Update transition) in
  let set_root_state transition : unit Effect.t =
    set_root_state_and_effect(fun state->transition state,Effect.ignore) in
  let sign_out_in_flight = ref false in
  let pending_graph_handoff_retry=ref(fun()->()) in
  let rec begin_host_change ?host ?graph_ticket ?(retries=1) ?admit change ~f = Effect.of_thunk(fun()->
    (match change with
     |Wc.Account_will_change|Connection_will_stop->
       pending_graph_handoff_retry:=(fun()->());graph_handoff_owner:=None
     |_->());
    if Option.exists(fun ticket->not(Option.exists(fun(actual,_)->actual==ticket)!graph_handoff_owner))graph_ticket
    then ()else
    match (match host with Some host->Ok host|None->ensure_coordination()) with
    |Error message->Effect.run(f(Error(Wc.Service_failed message)))
    |Ok host->
      let closing=match change,!state_ref.manager with
        |Wc.Graph_will_close graph,Some manager->
          List.find_opt(fun(scope:Graph_service.asset_scope)->scope.graph_id=graph)manager.resident_scopes
          |> Option.map timeline_owner_of_scope
        |_->None in
      let blocked=closing<>None && !graph_handoff_owner<>None && graph_ticket=None in
      if blocked then Effect.run(f(Error Wc.Host_change_in_progress))else
      let ticket=Option.value graph_ticket ~default:(ref()) in
      let closing=match graph_ticket,!graph_handoff_owner with
        |Some actual,Some(original,owner)when actual==original->Some owner
        |_->closing in
      let owner_changed()=Option.exists(fun(owner:Graph_service.timeline_scope)->
        Option.exists(fun(manager:Graph_service.snapshot)->
          List.exists(fun(scope:Graph_service.asset_scope)->scope.graph_id=owner.graph_id
            && owner_key(timeline_owner_of_scope scope)<>owner_key owner)manager.resident_scopes)!state_ref.manager)closing in
      if owner_changed() then (graph_handoff_owner:=None;Effect.run(f(Error Wc.Revoked_session)))else (
      Option.iter(fun owner->graph_handoff_owner:=Some(ticket,owner))closing;
      let owns_ticket()=Option.exists(fun(actual,_)->actual==ticket)!graph_handoff_owner in
      let release()=match !graph_handoff_owner with
        |Some(actual,_)when actual==ticket->graph_handoff_owner:=None
        |_->() in
      let account=(startup_scope !state_ref).account_generation in
      Journal_pump.enqueue pump(fun()->
        let current()=(startup_scope !state_ref).account_generation=account
          && Option.exists(fun(_,active)->active==host)!coordination_host in
        let finish result=let valid=current() && (closing=None || owns_ticket()) in
          let result=if owner_changed()then Error Wc.Revoked_session else result in
          release();if valid then Effect.run(f result) in
        let failed error=
          let reopen()=match !pending_resident_selection,closing with
            |Some(_,value),Some owner->value=Logseq_db_types.Graph_types.Uuid.to_string owner.graph_id
            |_->false in
          if closing=None then finish(Error error)else
          if not(owns_ticket())then ()else
          if retries>0 && closing<>None && not(reopen()) && current() then (
            let previous=Option.map Wc.projection_binding(Coordination.projection(Coordination_host.view host)) in
            let retry_started=ref false in
            let retry_job()=
              if not(current()) || !sign_out_in_flight || !termination_in_flight
              then (pending_graph_handoff_retry:=(fun()->());release())else
              match Coordination.bootstrap(Coordination_host.view host)with
              |Wc.Ready projection when !retry_started && not(Option.exists(Wc.equal_binding(Wc.projection_binding projection))previous)->
                pending_graph_handoff_retry:=(fun()->());
                if reopen()then finish(Error error)else
                if owner_changed()then finish(Error Wc.Revoked_session)else
                let owner=Option.get closing in
                let residents=Wc.residents projection in
                if List.exists(fun(resident:Wc.resident)->Wc.matches_scope resident.session owner)residents then
                  Effect.run(begin_host_change ~host ~graph_ticket:ticket ~retries:(retries-1) change ~f)
                else if List.exists(fun(resident:Wc.resident)->Wc.graph_id resident.session=owner.graph_id)residents then
                  finish(Error Wc.Revoked_session)
                else finish(Ok())
              |Wc.Bootstrap_failed failure|Binding_revoked failure when !retry_started->
                pending_graph_handoff_retry:=(fun()->());finish(Error failure)
              |_->() in
            pending_graph_handoff_retry:=retry_job;
            retry_failed_graph_handoff host;
            Journal_pump.enqueue pump(fun()->if !pending_graph_handoff_retry==retry_job then (
              retry_started:=true;retry_job())))
          else (finish(Error error);if current()then retry_failed_graph_handoff host) in
        if not(current()) || (closing<>None && not(owns_ticket()))then (
          release();
          Option.iter (fun _ -> Effect.run (f (Error Wc.Revoked_session))) admit)
        else if owner_changed() || Option.exists (fun check -> not (check ())) admit
        then finish(Error Wc.Revoked_session)else
        match Coordination_host.prepare_host_change ~legacy_pending:true host change with
        |Error error->(match change with Wc.Graph_will_close _->failed error|_->finish(Error error))
        |Ok id->
          (match change with Wc.Graph_will_close _->
            manager_residency_handoff:=Some(account,host,id)|_->());
          legacy_host_joins:=Rrbvec.push_back !legacy_host_joins(host,id);
          let rec watch outcome=match outcome with
            |Wc.Safe_to_proceed receipt->
              (match Coordination_host.authorize_host_change host receipt with
               |Error error->finish(Error error)
               |Ok()->Coordination_host.watch_handoff host id ~f:watch)
            |Wc.Host_change_applied _->
              (match !manager_residency_handoff with
               |Some(_,owner,waiting)when owner==host && waiting=id->
                 manager_residency_handoff:=None
               |_->());
              finish(Ok());
              if current()then Effect.run(!resume_resident_selection())
            |Wc.Handoff_failed(_,error)->
              (match change with
               |Wc.Graph_will_close _->failed error
               |_->finish(Error error);
                 if current() && ((match change with Wc.Graph_will_remove _->true|_->false)
                   || Coordination.handoff_restartable(Coordination_host.view host)id)then retry_failed_graph_handoff host)
            |Wc.Quiescing _|Wc.Applying_host_change _->() in
          Coordination_host.watch_handoff host id ~f:watch;
          progress_legacy_host_joins()))) in
  let pending_copy_removal = ref None in
  let cancel_pending_copy_removal () =
    let waiting = Option.map (fun (request, _, _, _) -> request) !pending_copy_removal in
    pending_copy_removal := None;
    fun state ->
      if waiting <> None && state.local_copy_deleting = waiting
      then { state with local_copy_deleting = None }
      else state
  in
  let local_copy_removable graph_id (manager : Graph_service.snapshot) =
    manager.startup.authenticated
    && manager.selected_graph <> Some graph_id
    && not (List.mem graph_id manager.resident_graphs)
    && List.exists (fun (graph : Graph_service.graph) -> graph.graph_id = graph_id) manager.catalog
  in
  let progress_copy_removal () =
    match !pending_copy_removal with
    | None -> ()
    | Some ((request : Graph_service.local_copy_request), host, id, submit) ->
      let finish result =
        pending_copy_removal := None;
        Effect.run (submit result)
      in
      if request.account_generation <> (startup_scope !state_ref).account_generation
         || not (Option.exists (fun (_, active) -> active == host) !coordination_host)
         || Account_pure_lifecycle.waiting !account_lifecycle
      then finish (Error Wc.Revoked_session)
      else
        let view = Coordination_host.view host in
        match Coordination.handoff view id with
        | Some (Wc.Host_change_applied _) -> finish (Ok ())
        | Some (Wc.Handoff_failed (_, error)) -> finish (Error error)
        | None -> finish (Error Wc.Revoked_session)
        | Some (Wc.Quiescing _ | Wc.Safe_to_proceed _ | Wc.Applying_host_change _) ->
          (match Coordination.bootstrap view with
           | Wc.Binding_revoked error | Wc.Bootstrap_failed error -> finish (Error error)
           | _ -> ())
  in
  let start_copy_removal (request : Graph_service.local_copy_request) ~f =
    Effect.of_thunk (fun () ->
      let close = Wc.Graph_will_close request.graph_id in
      let admit after_close () =
        let state = !state_ref in
        state.local_copy_deleting = Some request
        && not (Account_pure_lifecycle.waiting !account_lifecycle)
        && Option.fold ~none:true ~some:(fun host ->
          let view = Coordination_host.view host in
          Coordination.shutdown_state view = Coordination.Active
          && match Coordination.bootstrap view with Wc.Ready _ -> true | _ -> false) after_close
        && Option.exists (fun (manager : Graph_service.snapshot) ->
          manager.startup.account_generation = request.account_generation
          && local_copy_removable request.graph_id manager) state.manager
      in
      let submit ?after_close = function
        | Error error -> f (Error error)
        | Ok () ->
          begin_host_change ?host:after_close ~admit:(admit after_close)
            (Wc.Graph_will_remove (request.graph_id, Wc.Ordinary)) ~f
      in
      let wait_for host id =
        pending_copy_removal := Some (request, host, id, submit ~after_close:host);
        progress_copy_removal ()
      in
      match !manager_residency_handoff with
      | Some (account, host, id) when account = request.account_generation
          && Option.exists (fun (_, active) -> active == host) !coordination_host ->
        (match Coordination.handoff (Coordination_host.view host) id with
         | Some (Wc.Quiescing change) when change = close -> wait_for host id
         | Some (Wc.Safe_to_proceed receipt | Wc.Applying_host_change receipt)
           when Wc.handoff_change receipt = close ->
           wait_for host id
         | Some (Wc.Handoff_failed (change, error)) when change = close ->
           Effect.run (submit (Error error))
         | _ -> Effect.run (submit (Ok ())))
      | _ -> Effect.run (submit (Ok ())))
  in
  let pending_termination_start=ref None in
  let termination_requires_host=ref false and termination_host_completed=ref false in
  let deletion_busy ()=local_deletion_active !state_ref || !state_ref.local_copy_deleting<>None in
  let finish_termination_now () =
    let imports_pending= !termination_in_flight && live_runtime_has_pending_capture_imports() in
    if !termination_in_flight && not imports_pending && not(deletion_busy()) then (
      let start= !pending_termination_start in pending_termination_start:=None;Option.iter(fun start->start())start);
    let legacy_ready=not(deletion_busy()) && Hashtbl.length worker_owners=0
      && Rrbvec.length !retired_runtime_io=0
      && Option.fold ~none:true ~some:(fun manager->
        manager.Graph_service.startup.awaiting_selection || not manager.startup.authenticated)!state_ref.manager in
    if !termination_in_flight && not imports_pending && !pending_termination_start=None
      && (not !termination_requires_host || !termination_host_completed)
      && legacy_ready && coordination_stopped() then (
      termination_in_flight:=false;
      platform_request Journal_platform.termination_ready_request ~f:(fun _->Effect.ignore))
    else Effect.ignore in
  let finish_termination_pending=ref false in
  let finish_termination () = Effect.of_thunk(fun()->
    if !termination_in_flight && not !finish_termination_pending then (
      finish_termination_pending:=true;
      Journal_pump.enqueue pump(fun()->
        finish_termination_pending:=false;
        if !running then Effect.run(finish_termination_now ())))) in
  coordination_lifecycle_changed:=(fun()->
    progress_legacy_host_joins();prune_retired_coordination_hosts();
    progress_copy_removal ();
    !pending_graph_handoff_retry();
    !account_lifecycle_changed();
    if not(residency_navigation_blocked())then Effect.run(!resume_resident_selection());
    Effect.run(finish_termination()));
  let apply_manager_transition set_state set_state_and_effect manager_state =
    let manager = manager_state.Graph_service.snapshot in
    let previous_scopes = match !state_ref.manager with
      | None -> []
      | Some previous -> List.map (fun scope -> owner_key (timeline_owner_of_scope scope)) previous.resident_scopes
    in
    let admitted_scopes = List.filter (fun scope ->
      not (List.mem (owner_key (timeline_owner_of_scope scope)) previous_scopes)) manager.resident_scopes in
    retire_absent_runtimes { !state_ref with manager=Some manager };
    let previous_owner =
      Option.map
        (fun manager ->
           ( manager.Graph_service.startup.account_generation
           , manager.startup.graph_generation ))
        !state_ref.manager
    in
    if previous_owner <> Some (manager.startup.account_generation, manager.startup.graph_generation)
    then cancel_local_copy_checks ();
    let owner_changed = previous_owner <> None
      && previous_owner <> Some (manager.startup.account_generation, manager.startup.graph_generation) in
    let graph_already_current =
      !state_ref.graph_state.generation = manager.startup.graph_generation
      && !state_ref.graph_state.graph_id = manager.selected_graph
    in
    if (manager.startup.local_access=Graph_service.Local_pending && not manager.startup.restoring_local && not manager.startup.authenticated) || (owner_changed && not graph_already_current)
    then (if manager.resident_graphs=[] then (retire_graph_scope (); started_graph_generation := None));
    if not manager.startup.authenticated then cancel_copy ();
    let update = set_state_and_effect (fun state ->
      let state=match manager.selected_graph with
        | Some id when state.manager=None && state.graph_state.graph_id=Some id
            && state.graph_state.generation=manager.startup.graph_generation ->
          {state with manager=Some manager;draft_graph=Some id;graph_catalog=Rrbvec.of_list manager.catalog}
        | Some id when List.mem id manager.resident_graphs
            && (state.graph_state.graph_id<>Some id || state.graph_state.generation<>manager.startup.graph_generation) ->
          let focused=step_root state (Graph_focused {generation=manager.startup.graph_generation;graph_id=id}) in
          {focused with manager=Some manager;graph_catalog=Rrbvec.of_list manager.catalog}
        | _ -> state in
      defer_root_cleanup (manager_state_transition state manager_state)) in
    let sign_out =
      if (not manager.Graph_service.startup.authenticated) && !sign_out_in_flight
      then (
        sign_out_in_flight := false;
        platform_request Journal_platform.sign_out_request ~f:(fun result ->
          set_state (fun state ->
            match result with
            | Ok payload
              when Result.is_ok (Journal_platform.decode_sign_out_response payload) ->
              state
            | Error _ | Ok _ ->
              show_sync_error
                state
                (Non_worker_sync_failure "Unable to sign out of the authenticated session"))))
      else Effect.ignore
    in
    let termination_ready = finish_termination ()    in
    Effect.bind update ~f:(fun () ->
      let snapshot = !state_ref in
      Effect.many
        [
          Effect.of_thunk (fun () ->
            List.iter (fun scope -> try_focus_refresh (timeline_owner_of_scope scope)) admitted_scopes;
            if owner_changed && not graph_already_current then
              Option.iter (fun graph_id ->
                let owner : Graph_service.timeline_scope =
                  {startup={account_generation=manager.startup.account_generation;
                    presentation_generation=manager.startup.presentation_generation};
                   graph_id;graph_generation=manager.startup.graph_generation} in
                if not (List.exists (fun scope ->
                  owner_key (timeline_owner_of_scope scope)=owner_key owner) admitted_scopes)
                then try_focus_refresh owner)
                manager.selected_graph)
        ; Effect.of_thunk(fun()-> !mutation_acknowledgements_changed(); !retained_insertions_changed())
        ; sign_out
        ; termination_ready
        ; observe_graph_state set_state set_state_and_effect snapshot.graph_state
        ; trigger_admission
            set_state_and_effect
            ~graph_generation:snapshot.graph_state.generation
            ~graph_open:(snapshot.graph_state.phase = Graph_open)
        ])
  in
  let reconcile_failed_asset_import ~generation ~operation
      ~(import : Logseq_db_types.Asset_import.t) ~message =
    Journal_graph_runtime.forget_detail_block (!graph_runtime_cell)
      ~block_id:(Logseq_db_types.Graph_types.Uuid.to_string import.asset);
    let failure_message host intent message =
      match Coordination.import_progress (Coordination_host.view host) intent with
      | Some (Wc.Import_rejected error | Wc.Import_failed error) ->
        Coordination_host.error_message error
      | _ -> message
    in
    match coordinated_asset_context () with
    | Some (live_owner, host, session) when live_owner.graph_generation = generation ->
      (match Wc.asset_import_intent session import with
       | Error _ ->
         set_state (fun state ->
           fail_asset_operation state ~definitive:false operation message)
       | Ok intent ->
         (match Coordination_host.request host session (Wc.Confirm_import_source intent) with
          | Error _ ->
            set_state (fun state ->
              fail_asset_operation state ~definitive:false operation message)
          | Ok ticket ->
            Coordination_host.watch host ticket ~f:(fun reply ->
              let message =
                match reply with
                | Wc.Answered (Ok (Some recovered)) ->
                  (match recovered.Wc.prepared with
                   | Some _ -> message
                   | None -> failure_message host intent message)
                | Wc.Answered (Ok None) -> failure_message host intent message
                | _ -> message
              in
              if runtime_owner_is_live !state_ref live_owner then
                run_owned (Some live_owner) (fun () ->
                  set_state (fun state ->
                    fail_asset_operation state ~definitive:false operation message)))
            ; Effect.ignore))
    | _ ->
      set_state (fun state ->
        fail_asset_operation state ~definitive:false operation message)
  in
  let complete_import pending typed_result =
    let result=Result.map Wc.import_data typed_result in
      let capture_completion =
        match pending with
        | Some (generation, operation, _) ->
          (match Hashtbl.find_opt (!capture_staged_items_cell) operation with
           | None -> Effect.ignore
           | Some entry ->
             let batch = entry.batch in
             (match result with
              | Ok _ ->
                run_cleanup (cleanup_batches [ batch ]);
                Effect.ignore
              | Error message ->
                (match entry.direct_asset with
                 | Some import ->
                   reconcile_failed_asset_import ~generation ~operation ~import ~message
                 | None ->
                   set_state (fun state -> import_failure_transition state batch))))
        | None -> Effect.ignore
      in
      let completion =
        let current =
          match pending with
          | Some (generation, operation, owner) ->
            let snapshot = !state_ref in
            generation = snapshot.graph_state.generation
            &&
            let routes =
              Option.bind owner (fun (entry_id, request_generation) ->
                Option.bind
                  (Journal_routes.at_entry snapshot.routes ~entry_id)
                  (fun routes ->
                     if
                       Journal_routes.detail_request_generation routes
                       = request_generation
                     then Some routes
                     else None))
            in
            (match result, owner, Option.bind routes Journal_routes.detail with
             | Ok receipt, None, _ ->
               Logseq_db_types.Graph_types.Uuid.to_string receipt.operation = operation
               && receipt.graph_generation = generation
             | Ok receipt, Some _, Some detail ->
               Journal_model.id (Journal_detail.root detail)
               = Logseq_db_types.Graph_types.Uuid.to_string receipt.target
             | Error _, _, _ -> true
             | _ -> false)
          | None -> false
        in
        Effect.bind
          (Effect.of_thunk (fun () ->
             sync_media !state_ref;
             let preview_root =
               match pending with
               | Some (_, operation, _) ->
                 Option.bind
                   (Hashtbl.find_opt (!capture_staged_items_cell) operation)
                   (fun entry ->
                      Option.map
                        (fun (import : Logseq_db_types.Asset_import.t) -> import.asset)
                        entry.direct_asset)
               | None -> None
             in
             Result.iter
               (Journal_media_runtime.imported
                  (!media_runtime_cell)
                  ~current
                  ?preview_root)
               typed_result))
          ~f:(fun () ->
            Effect.many
              [ flush_media set_state
              ; (match pending with
                 | None -> Effect.ignore
                 | Some (generation, operation, owner) ->
                   set_state (fun state ->
                     if
                       state.graph_state.generation <> generation
                       || Option.fold
                            ~none:false
                            ~some:(fun (entry_id, request_generation) ->
                              match Journal_routes.at_entry state.routes ~entry_id with
                              | Some routes ->
                                Journal_routes.detail_request_generation routes
                                <> request_generation
                              | None -> true)
                            owner
                     then state
                     else
                       { state with
                         timeline_notice =
                           (match owner, result with
                            | None, Error message -> Some (Import_failed message)
                            | _ -> state.timeline_notice)
                       ; import_completion =
                           Some
                             ( operation
                             , match result with
                               | Ok _ -> None
                               | Error message -> Some message )
                       }))
              ])
      in
      Effect.bind
        (Effect.bind
           (Effect.many [ capture_completion; completion ])
           ~f:(fun () ->
             (match pending with
              | Some (_,operation,_) -> Hashtbl.remove (!capture_staged_items_cell) operation
              | None -> ());
             !drain_capture_imports ()))
        ~f:(fun () -> finish_termination ())
  in
  let send_coordinated_import ?admitted_host source pending =
    let coordination=match admitted_host with Some host->Ok host|None->ensure_coordination() in
    match current_owner(),coordination with
    |Some owner,Ok host->
      let session=Option.bind(Coordination.projection(Coordination_host.view host))(fun projection->
        List.find_map(fun resident->if resident.Wc.phase=Wc.Open && Wc.matches_scope resident.session owner
          then Some resident.session else None)(Wc.residents projection)) in
      (match session with
       |None->Error "The destination is not ready for imports."
       |Some session->(match Wc.asset_import_intent session source with
         |Error error->Error(coordinated_error_message error)
         |Ok intent->(match Coordination_host.request host session(Wc.Import intent) with
           |Error error->Error(coordinated_error_message error)
           |Ok ticket->
             Coordination_host.watch host ticket ~f:(fun reply->
               let result=match reply with
                 |Wc.Answered(Ok(Wc.Imported imported))->Ok imported
                 |failed->let _,operation,_=pending in
                   let recovery=if Hashtbl.mem (!capture_staged_items_cell) operation
                     then "Import outcome is unknown. Your journal entry and attachment input are retained."
                     else "Import outcome is unknown. Select the file again." in
                   let cause=Coordination_host.reply_error_message ~fallback:recovery failed in
                   Error(match failed with
                     | Wc.Interrupted _ when cause<>recovery -> cause ^ ". " ^ recovery
                     | _ -> cause) in
               if runtime_owner_is_live !state_ref owner then
                 run_owned(Some owner)(fun()->complete_import(Some pending)result)
               else Result.iter(fun imported->Option.iter(fun lease->ignore(release_coordinated_file lease:bool))(Wc.import_preview imported))result);
             Ok())))
    |_->Error "The destination is not ready for imports."
  in
  let send_asset_import ~owner ~generation ~staged
      (import : Logseq_db_types.Asset_import.t) =
    let operation = asset_operation import in
    (match owner with
     | Some _ ->
       Journal_graph_runtime.watch_detail_block (!graph_runtime_cell)
         ~block_id:(Logseq_db_types.Graph_types.Uuid.to_string import.asset)
     | None -> ());
    if Hashtbl.mem (!capture_staged_items_cell) operation then Effect.ignore
    else
      let failed_upload =
        match coordinated_asset_context () with
        | Some (live_owner, host, session) when live_owner.graph_generation = generation ->
          Option.map
            (fun upload -> live_owner, host, session, upload)
            (Coordination.retryable_failed_upload
               (Coordination_host.view host)
               session
               import)
        | _ -> None
      in
      match failed_upload with
      | Some (live_owner, host, session, upload) ->
        (match Coordination_host.request host session (Wc.Retry_upload upload) with
         | Error error ->
           Journal_graph_runtime.forget_detail_block (!graph_runtime_cell)
             ~block_id:(Logseq_db_types.Graph_types.Uuid.to_string import.asset);
           set_state (fun state ->
             fail_asset_operation state ~definitive:false operation
               (coordinated_error_message error))
         | Ok ticket ->
           Coordination_host.watch host ticket ~f:(fun reply ->
             match reply with
             | Wc.Answered (Ok ()) | Wc.Answered (Error Revoked_session)
             | Wc.Interrupted Cancelled | Wc.Interrupted Worker_stopped -> ()
             | _ ->
               if runtime_owner_is_live !state_ref live_owner then
                 run_owned (Some live_owner) (fun () ->
                   Journal_graph_runtime.forget_detail_block (!graph_runtime_cell)
                     ~block_id:(Logseq_db_types.Graph_types.Uuid.to_string import.asset);
                   set_state (fun state ->
                     fail_asset_operation state ~definitive:false operation
                       (Coordination_host.reply_error_message
                          ~fallback:
                            "The upload retry did not finish. Check its status and retry the same attachment."
                          reply))))
           ; Effect.ignore)
      | None ->
        Hashtbl.replace (!capture_staged_items_cell) operation
          { batch =
              { batch_generation = generation
              ; batch_target = Logseq_db_types.Graph_types.Uuid.to_string import.target
              ; batch_items = [ staged ]
              }
          ; direct_asset = Some import
          };
        (match send_coordinated_import import (generation, operation, owner) with
         | Ok () -> Effect.ignore
         | Error message ->
           Hashtbl.remove (!capture_staged_items_cell) operation;
           (match owner with
            | Some _ ->
              Journal_graph_runtime.forget_detail_block (!graph_runtime_cell)
                ~block_id:(Logseq_db_types.Graph_types.Uuid.to_string import.asset)
            | None -> ());
           set_state (fun state ->
             fail_asset_operation state ~definitive:false operation message))
  in

  (* Staging and import dispatch run only after draft validation accepts the transition. *)
  let retry_or_send_asset_import ~owner ~generation ~staged import =
    Effect.bind
      (Effect.of_thunk (fun () ->
         send_asset_import ~owner ~generation ~staged import))
      ~f:Fun.id
  in
  let process_change_signal signal =
      let snapshot = !state_ref in
      let admission_refresh =
        trigger_admission
          set_state_and_effect
          ~graph_generation:snapshot.graph_state.generation
          ~graph_open:(snapshot.graph_state.phase = Graph_open)
      in
      if not snapshot.graph_ready
      then admission_refresh
      else (
        let generation = snapshot.next_request_generation in
        let output =
          Journal_graph_runtime.reconcile_signal
            (!graph_runtime_cell)
            ~request_generation:generation
            signal
        in
        if output.requests = [] && output.responses = []
        then Effect.ignore
        else (
          let prepare =
            if output.requests <> []
            then
              set_state (fun state ->
                { state with
                  next_request_generation =
                    Int64.max state.next_request_generation (Int64.succ generation)
                })
            else Effect.ignore
          in
          Effect.many
            [ admission_refresh
            ; Effect.bind prepare ~f:(fun () ->
                Effect.bind
                  (Effect.of_thunk (fun () -> deliver_output output))
                  ~f:(fun delivery ->
                    set_state_and_effect (fun state ->
                      step_root_delivery ~on_error:fail_feed_transport state delivery)))
            ]))
  in
  let handle_worker_event event =
    Journal_asset_runtime.pump (!asset_runtime_cell);
    sync_media !state_ref;
    Journal_media_runtime.pump (!media_runtime_cell);
    match event with
    | Worker.Push {payload=Graph_service.Coordination_updates _ | Coordination_observations _;_}
    | Worker.Response {outcome=Completed(Graph_service.Coordination_asset_demand_finalized _ | Coordination_observation_finalized _ | Coordination_query_revoked _ | Coordination_queried _ | Coordination_confirmed _ | Coordination_changes_acknowledged _ | Coordination_registered _ | Coordination_released _ | Coordination_mutation_result _ | Coordination_observed _ | Coordination_observation_released _ | Coordination_mutations_recovered _ | Coordination_mutation_acknowledged _ | Coordination_asset_demand_accepted _ | Coordination_asset_demand_released _ | Coordination_imported _ | Coordination_writers_quiesced _ | Coordination_host_prepared _ | Coordination_host_applied _ | Coordination_host_confirmed _ | Coordination_import_inputs_recovered _ | Coordination_import_input_confirmed _ | Coordination_import_input_acknowledged _);_}->Effect.ignore
    | Worker.Push {payload=Graph_service.Graph_push _ | Graph_pushes _ | Graph_states _ | Session_states _ | Asset_transfer_progress _ | Background_finished _;_} -> Effect.ignore
    | Worker.Response { request_id; outcome; _ }
      when Hashtbl.mem local_copy_requests request_id ->
      let request, confirm = Hashtbl.find local_copy_requests request_id in
      Hashtbl.remove local_copy_requests request_id;
      Effect.bind (set_state (fun state ->
        let owned = match state.manager with
          | Some manager -> manager.startup.account_generation = request.Graph_service.account_generation
               && ((not confirm) || state.local_copy_check=Some request)
          |None->false in
        if not owned then state else (
          let result = match outcome with
            | Worker.Completed (Graph_service.Local_copy_inspected (actual, result)) when actual = request -> result
            | _ -> Error "Unable to check the local copy. Try again." in
          let manager = Option.get state.manager in
          let visible = state.graph_picker_open || manager.startup.awaiting_selection in
          let state = { state with local_copy_check = (if confirm then None else state.local_copy_check)
            ; local_copies = Local_copies.add (Logseq_db_types.Graph_types.Uuid.to_string request.graph_id)
                result state.local_copies } in
             if
               (not confirm)
               || (not visible)
               || manager.selected_graph = Some request.graph_id
             then state
             else (
               match result with
            | Ok Graph_service.Downloaded -> { state with modal = Cache_reset_confirmation request.graph_id
                ; confirmation_sequence = Int64.succ state.confirmation_sequence
                ; local_copy_message = None }
            | Ok Not_downloaded -> { state with local_copy_message = Some (Ok "No local copy on this device.") }
               | Error message -> { state with local_copy_message = Some (Error message) }))))
        ~f:drain_visible_copies
    | Worker.Push { payload = (Asset_notice _ | Asset_notices _) as payload; _ } ->
      let notices = Graph_service.asset_notices payload in
      let applied=Effect.ignore in
      Effect.bind applied ~f:(fun()->Effect.many
        [ flush_media set_state
        ; set_state (fun state ->
            let state =
              { state with
                uploads =
                  List.fold_left
                    (fun uploads (scope, notice) ->
                       Journal_uploads.notice uploads scope notice)
                    (Journal_uploads.sync state.uploads (upload_context state))
                    notices
              }
            in
            List.fold_left
              (fun state ((scope : Graph_service.asset_scope), notice) ->
                 match notice with
                 | Graph_service.Upload_status
                     { operation
                     ; local_committed
                     ; status =
                         Logseq_db_worker_pure_reducer.Asset_upload.Failed_upload failure
                     ; _
                     }
                   when scope.graph_generation = state.graph_state.generation ->
                   if local_committed then
                     (* Once the Worker checkpoint/work stage is past local
                        commit, failures belong only to uploads/Diagnostics;
                        never release or discard the committed attachment. *)
                     state
                   else
                     (match failure with
                      | Logseq_db_worker_pure_reducer.Asset_upload.Network
                      | Authentication | Revoked_access -> state
                      | Persistence_failed _ | Missing_source | Size_rejected
                      | Invalid_content ->
                        let operation =
                          Logseq_db_types.Graph_types.Uuid.to_string operation
                        in
                        (match Hashtbl.find_opt (!capture_staged_items_cell) operation with
                         | Some { direct_asset = Some import; _ } ->
                           Journal_graph_runtime.forget_detail_block (!graph_runtime_cell)
                             ~block_id:
                               (Logseq_db_types.Graph_types.Uuid.to_string import.asset)
                         | Some _ | None -> ());
                        fail_asset_operation state ~definitive:false operation
                          (Journal_uploads.failure_message failure))
                 | _ -> state)
              state notices)
        ])
    | Worker.Response {outcome=Completed(Asset_imported _);_}->Effect.ignore
    | Worker.Response { request_id; outcome = Failed _ | Cancelled | Shutdown; _ }
      when Option.fold ~none:false ~some:(fun (owned, _, _) -> owned = request_id) !unlock_request ->
      let _, owner, challenge = Option.get !unlock_request in
      unlock_request := None;
      if owner = unlock_owner !state_ref && Unlock_presentation.pending !state_ref.unlock
      then Effect.of_thunk (reject_unlock owner challenge)
      else Effect.ignore
    | Worker.Response { outcome = Completed (Asset_file _); _ } -> Effect.ignore
    | Worker.Response { outcome = Completed (Local_copy_inspected _ | Local_copy_deleted _); _ } -> Effect.ignore
    | Worker.Response { outcome = Completed (Client_command_completed | Timeline_unread _); _ } -> Effect.ignore
    | Worker.Response { outcome = Completed (Graph_state graph_state); _ }
    | Worker.Push { payload = Graph_state_changed graph_state; _ } ->
      observe_graph_state set_state set_state_and_effect graph_state
    | Worker.Push { payload = Client_state_changed manager_state; _ } ->
      (match !processing_owner with
       |None->apply_manager_transition set_root_state set_root_state_and_effect manager_state
       |Some _->apply_manager_transition set_state set_state_and_effect manager_state)
    | Worker.Push { payload = Need_id_token challenge; _ } when allow_test_token_challenges ->
      platform_request (Journal_platform.id_token_request challenge) ~f:(fun response ->
        let answer =
          Result.bind response (fun payload ->
            Journal_platform.decode_id_token_response
              ~challenge_id:(Graph_service.token_request_id challenge)
              payload)
        in
        Effect.of_thunk (fun () ->
          match Graph_service.answer_token client challenge answer with
          | Worker.Control_accepted
          | Control_duplicate
          | Control_stale
          | Control_not_ready
          | Control_stopping -> ()
          | Control_unsupported -> failwith "Graph Service has no token control handler"))
    | Worker.Push { payload = Need_id_token _; _ } -> Effect.ignore
    | Worker.Push { payload = Bootstrap_progress progress; _ } ->
      set_state (fun state ->
        match state.manager with
        | Some manager when manager.selected_graph = Some progress.graph_id ->
          { state with bootstrap_progress = Some progress }
        | None | Some _ -> state)
    | Worker.Response { outcome = Failed error; _ } ->
      set_state (fun state ->
        let worker_error = service_error ~operation:"handleRequest" error in
        let state = record_worker_error state ~operation:"handleRequest" worker_error in
        match state.feed_refresh with
        | Some _ ->
          show_sync_error
            { state with feed_refresh = None }
            (Worker_sync_failure (latest_worker_error state))
        | None -> show_sync_error state (Worker_sync_failure (latest_worker_error state)))
    | Worker.Response { outcome = Cancelled | Shutdown; _ } ->
      set_state (fun state ->
        match state.feed_refresh with
        | Some _ ->
          show_sync_error
            { state with feed_refresh = None }
            (Non_worker_sync_failure "Worker unavailable")
        | None -> show_sync_error state (Non_worker_sync_failure "Worker unavailable"))
    | Worker.Terminal { error; _ } ->
      set_state (fun state ->
        let worker_error = service_error ~operation:"terminal" error in
        record_worker_error state ~operation:"terminal" worker_error
        |> fun state ->
        let unlock = (Unlock_presentation.step state.unlock Worker_terminated).next in
        terminal_graph_state { state with unlock } (Worker_graph_error (latest_worker_error state)))
  in
  let install_calendar set_state calendar =
    Journal_graph_runtime.set_calendar (!graph_runtime_cell) calendar;
    let snapshot = !state_ref in
    if snapshot.graph_state.phase = Graph_open
    then refresh_assets ~graph_generation:snapshot.graph_state.generation (Some calendar);
    set_state (fun state ->
      match state.calendar with
      | Some current when not (Journal_calendar.is_newer ~than:current calendar) -> state
      | None | Some _ ->
        let graph_error =
          match state.graph_error with
          | Some (Calendar_startup_failure _) -> None
          | other -> other
        in
        { state with calendar = Some calendar; graph_error })
  in
  let flush_restart_drafts = ref (fun () -> ()) in
  let calendar_foreground = ref true in
  let unread_context = ref None in
  let unread_pending = ref None in
  let unread_dirty = ref false in
  let unread_retried = ref false in
  let invalidate_unread () =
    unread_retried := false;
    unread_dirty := true
  in
  let cancel_unread () =
    Option.iter (fun (request_id, _) -> Worker.cancel client ~request_id) !unread_pending;
    unread_pending := None;
    invalidate_unread ()
  in
  let refresh_unread () =
    match !unread_context, !unread_pending with
    | Some (scope, today, criteria), None
      when !unread_dirty && !calendar_foreground && Worker_session.foreground session ->
      unread_dirty := false;
      (match Journal_background_bridge.unread_request scope ~today ~criteria with
       | None -> ()
       | Some (request, publish) ->
         match Worker_session.send session request with
         | Accepted id -> unread_pending := Some (id, publish)
         | Full | Not_ready -> unread_dirty := true
         | Stopping -> ())
    | _ -> ()
  in
  let sync_unread state =
    let context = match state.manager, state.calendar, state.graph_state.graph_id with
      | Some manager, Some calendar, Some id
        when !calendar_foreground && state.graph_ready && state.filters_restored
          && manager.selected_graph = Some id ->
        List.find_opt (fun (scope : Graph_service.asset_scope) ->
          scope.graph_id = id && scope.graph_generation = state.graph_state.generation
          && scope.account.account_generation = manager.startup.account_generation)
          manager.resident_scopes
        |> Option.map (fun scope ->
          scope, Journal_calendar.local_day calendar, Timeline_filter.applied state.filters)
      | _ -> None in
    if context <> !unread_context then (
      if !calendar_foreground then Journal_background_bridge.set_unread_filter context;
      unread_context := context;
      cancel_unread ());
    refresh_unread ()
  in
  let unread_event = function
    | Worker.Response { request_id; outcome; _ } ->
      (match !unread_pending with
       | Some (id, publish) when id = request_id ->
         unread_pending := None;
         (match outcome with
          | Completed (Graph_service.Timeline_unread roots)
            when not !unread_dirty && !calendar_foreground -> publish roots
          | Failed _ when not !unread_dirty && not !unread_retried ->
            unread_retried := true;
            unread_dirty := true
          | _ -> ())
       | _ -> ());
      refresh_unread ()
    | _ -> ()
  in
  let refresh_share_inbox = ref true in
  let sample_calendar () =
    Effect.of_thunk (fun () -> Journal_calendar.Sampler.sample calendar_sampler)
  in
  let apply_network_lifecycle payload =
    match Journal_platform.decode_network_lifecycle payload with
    | Error _ -> Effect.ignore
    | Ok (Backgrounded _) ->
      Diagnostic_log.record diagnostic_log Backgrounded;
      !flush_restart_drafts ();
      calendar_foreground := false;
      unread_context := None;
      cancel_unread ();
      Effect.bind (set_state (fun state -> {state with startup_presentation=
        step_startup_presentation state.startup_presentation (Foreground false)}))
        ~f:(fun () -> send_manager (Graph_service.Set_foreground false))
    | Ok (Foreground_resumed _) ->
      Diagnostic_log.record diagnostic_log Resumed;
      calendar_foreground := true;
      refresh_share_inbox := true;
      Effect.bind (set_state (fun state -> {state with startup_presentation=
        step_startup_presentation state.startup_presentation (Foreground true)}))
      ~f:(fun () -> Effect.bind (sample_calendar ()) ~f:(function
        | Error error ->
          Effect.many
            [ set_state (fun state ->
                { state with graph_error = Some (Calendar_startup_failure error) })
            ; send_manager (Graph_service.Set_foreground true)
            ]
        | Ok calendar ->
          Effect.bind (install_calendar set_state calendar) ~f:(fun () ->
            send_manager (Graph_service.Set_foreground true))))
  in
  let account_install ~revoke claim = Effect.of_thunk(fun()->
    if Account_pure_lifecycle.current !account_lifecycle claim then (
      let verification=Account_pure_lifecycle.verification claim in
      let user_id=if revoke then None else verification.user_id in
      coordination_sdk_seen:=true;coordination_account:=Some user_id;
      Effect.run(Effect.bind(set_root_state(fun state->
        if not(Account_pure_lifecycle.current !account_lifecycle claim)then state else
        let ticket=Journal_startup.Presentation.account_ticket state.startup_presentation in
        {state with account_user_id=Option.bind user_id timeline_account_id;
          startup_presentation=step_startup_presentation state.startup_presentation
          (Account(ticket,if user_id=None then No_user else User))}))
        ~f:(fun()->if Account_pure_lifecycle.current !account_lifecycle claim
          then send_manager(Graph_service.Reconcile_authenticated_user{user_id})else Effect.ignore)))) in
  let run_account_instructions instructions=Effect.many(List.map(function
    |Account_pure_lifecycle.Revoke claim->
      if Account_pure_lifecycle.current !account_lifecycle claim then (cancel_copy();account_install ~revoke:true claim)else Effect.ignore
    |Retire_previous->Effect.of_thunk shutdown_coordination
    |Install claim->account_install ~revoke:false claim)instructions) in
  account_lifecycle_changed:=(fun()->
    if Account_pure_lifecycle.waiting !account_lifecycle && coordination_stopped()
      && Hashtbl.length runtime_owners=0 && Hashtbl.length worker_owners=0
      && Rrbvec.length !retired_runtime_io=0 then (
      let instructions = step_account_lifecycle Previous_retired in
      Journal_pump.enqueue pump(fun()->Effect.run(run_account_instructions instructions))));
  let apply_authenticated_user ?ticket payload =
    let key=Option.value ticket ~default:(Journal_startup.Presentation.account_ticket !state_ref.startup_presentation) in
    if key<>Journal_startup.Presentation.account_ticket !state_ref.startup_presentation
      || Journal_platform.decode_authenticated_scope payload<>Ok(startup_scope !state_ref) then Effect.ignore else
    match Journal_platform.decode_authenticated_user payload with
    |Error _->set_root_state(fun state->{state with startup_presentation=
      step_startup_presentation state.startup_presentation(Account_error key)})
    |Ok user_id->
      coordination_sdk_seen:=true;
      let needs_retirement=Rrbvec.exists(fun host->
        Coordination.shutdown_state(Coordination_host.view host)<>Coordination.Stopped
        && (Coordination.shutdown_state(Coordination_host.view host)<>Coordination.Active
          || match !coordination_host with Some((_,previous,_),active)when active==host->user_id<>Some previous|_->true))
        (all_coordination_hosts()) in
      let instructions =
        step_account_lifecycle (Verified { verification = { ticket = key; user_id }; needs_retirement })
      in
      Effect.bind(run_account_instructions instructions) ~f:(fun()->Effect.of_thunk(fun()->
        Journal_pump.enqueue pump(fun()-> !account_lifecycle_changed())))
  in
  let apply_local_account_binding ticket result =
    let decoded = Result.bind result Journal_platform.decode_local_account_binding in
    let current_sdk_allows =
      not !coordination_sdk_seen || match !coordination_account, decoded with
      | Some (Some current), Ok (Some binding) ->
        binding.user_id = current
        && String.equal binding.managed_sync_origin !managed_sync_origin
      | _ -> false in
    if not current_sdk_allows then Effect.ignore else
    let unavailable () =
      coordination_account := Some None;
      Effect.bind (set_state (fun state -> {state with account_user_id=None;startup_presentation=
        step_startup_presentation state.startup_presentation (Account(ticket,No_local))}))
        ~f:(fun () -> send_manager (Graph_service.Local_account_unavailable (startup_scope !state_ref,No_local_account))) in
    match decoded with
    | Error _ ->
      set_state (fun state -> {state with startup_presentation=
        step_startup_presentation state.startup_presentation (Account_error ticket)})
    | Ok None -> unavailable ()
    | Ok (Some binding) ->
      if String.equal binding.managed_sync_origin !managed_sync_origin
         && ticket = Journal_startup.Presentation.account_ticket !state_ref.startup_presentation
      then Effect.bind (set_state (fun state -> {state with
        account_user_id=timeline_account_id binding.user_id;startup_presentation=
        step_startup_presentation state.startup_presentation (Account(ticket,Local))}))
        ~f:(fun () ->
          let reuse = !reuse_initial_local_account in
          reuse_initial_local_account := false;
          let decision =
            if reuse then
              Worker_session.local_account_reuse session
                ~user_id:binding.user_id
                ~managed_sync_origin:binding.managed_sync_origin
            else Worker_session.Needs_restore
          in
          if not (preserves_active_coordination binding decision) then (
            cancel_copy();
            shutdown_coordination());
          coordination_account := Some (Some binding.user_id);
          match decision with
          | Worker_session.Needs_restore ->
            send_manager (Graph_service.Restore_local_account {user_id=binding.user_id})
          | Worker_session.Reuse_headless_restore
          | Worker_session.Reuse_admitted_resident _ -> Effect.ignore)
      else unavailable ()
  in
  let revoked_online_scope = ref None in
  let apply_platform payload =
    match Journal_platform.decode_online_event payload with
    | Ok (true, scope) ->
      let current = !state_ref in
      let already_permitted =
        scope = startup_scope current
        && !revoked_online_scope <> Some scope
        && Option.exists
             (fun manager ->
                manager.Graph_service.startup.network_phase = Graph_service.Online_by_user)
             current.manager
      in
      if already_permitted
      then
        platform_request (Journal_platform.scoped_online_requested_request scope)
          ~f:(fun _ -> Effect.ignore)
      else send_manager (Graph_service.Request_sign_in scope)
    | Ok (false, scope) ->
      Effect.bind
        (Effect.of_thunk (fun () ->
           if scope = startup_scope !state_ref then revoked_online_scope := Some scope))
        ~f:(fun () -> send_manager (Graph_service.Cancel_online scope))
    | Error _ -> if Journal_platform.is_prepare_to_terminate_event payload
    then Effect.of_thunk(fun()->
      if not !termination_in_flight then (
        !flush_restart_drafts ();
        ignore (step_account_lifecycle Stop);
        let owner=ensure_coordination() in
        termination_in_flight:=true;termination_host_completed:=false;
        termination_requires_host:=Result.is_ok owner;
        cancel_copy();
        pending_termination_start:=Some(fun()->match owner with
          |Error _->shutdown_coordination();Effect.run(send_manager Graph_service.Return_to_graph_picker)
          |Ok host->Effect.run(begin_host_change ~host Wc.Connection_will_stop ~f:(function
            |Error error->termination_in_flight:=false;
              ignore (step_account_lifecycle Resume);
              set_root_state(fun state->{state with local_copy_message=Some (Error (coordinated_error_message error))})
            |Ok()->termination_host_completed:=true;shutdown_coordination();finish_termination())));
        Effect.run(finish_termination())))
    else (
      match Journal_platform.decode_network_lifecycle payload with
      | Ok _ -> apply_network_lifecycle payload
      | Error _ -> apply_authenticated_user payload)
  in
  let managed_startup : unit Effect.t = fun () ->
    let ticket=Journal_startup.Presentation.account_ticket !state_ref.startup_presentation in
    Effect.run (platform_request Journal_platform.local_account_binding_request ~f:(fun binding ->
      if ticket <> Journal_startup.Presentation.account_ticket !state_ref.startup_presentation
      then Effect.ignore else apply_local_account_binding ticket binding))
  in
  let calendar_startup =
    Effect.bind (sample_calendar ()) ~f:(function
      | Error error ->
        set_state (fun state ->
          { state with graph_error = Some (Calendar_startup_failure error) })
      | Ok calendar ->
        Effect.bind (install_calendar set_state calendar) ~f:(fun () -> managed_startup))
  in
  let calendar_tick_effect () : unit Effect.t =
    Effect.bind
      (Effect.of_thunk (fun () ->
         if (not !calendar_foreground) || !termination_in_flight
         then None
         else (
           match Journal_calendar.Sampler.sample calendar_sampler with
           | Error _ -> None
           | Ok calendar ->
             (match !state_ref.calendar with
              | Some previous
                when Journal_calendar.classify_change ~previous calendar
                     = Current_time_changed -> None
              | None | Some _ -> Some calendar))))
      ~f:(function
        | None -> Effect.ignore
        | Some calendar -> install_calendar set_state calendar)
  in
  let feed_key state =
    match state.graph_ready, state.calendar with
    | true, Some calendar ->
      let context = feed_projection_context calendar in
      if
        state.feed_loaded
        && Option.equal
             equal_feed_projection_context
             state.presented_feed_context
             (Some context)
      then None
      else if
        match Journal_timeline_state.pending_request state.timeline with
        | Some (_, Feed { cursor = None }) -> true
        | Some (_, Feed { cursor = Some _ }) | Some (_, Day _) | None -> false
      then None
      else Some context
    | false, _ | true, None -> None
  in
  let prev_feed_key = graph_ref (fun () -> (feed_key initial_state)) in
  let feed_callback key =
    let snapshot = !state_ref in
    match key with
    | None -> Effect.ignore
    | Some context ->
      let generation = snapshot.next_request_generation in
      let criteria = Timeline_filter.applied snapshot.filters in
      let days = Journal_filter_date.resolve_days (Timeline_filter.time criteria) ~today:context.local_day in
      Journal_graph_runtime.set_timeline_filter (!graph_runtime_cell)
        ~tags:(Timeline_filter.tags criteria) ~statuses:(Timeline_filter.statuses criteria) ~days;
      let output =
        submit
          (Journal_graph_request.Load_feed
             { cursor = None; root_limit = initial_feed_root_limit
             ; day_limit = feed_day_limit
             ; request_generation = generation
             })
      in
      let request = Journal_timeline_state.Feed { cursor = None } in
      let prepare =
        set_state (fun state ->
          if state.feed_loaded
          then (
            let cause =
              match state.feed_refresh with
              | Some { cause = Sync_refresh; _ } -> Sync_refresh
              | None | Some _ -> Calendar_refresh
            in
            { state with
              feed_refresh =
                Some
                  { generation
                  ; context
                  ; cause
                  ; graph_generation = current_graph_generation state
                  }
            ; next_request_generation = Int64.succ generation
            })
          else
            { state with
              timeline =
                advance_timeline (reset_timeline state.timeline ~today:context.local_day)
                  (Begin_request { generation; request })
            ; feed_loaded = false
            ; presented_feed_context = None
            ; feed_refresh = None
            ; next_request_generation = Int64.succ generation
            })
      in
      Effect.bind prepare ~f:(fun () ->
        Effect.bind
          (Effect.of_thunk (fun () -> deliver_output output))
          ~f:(fun delivery ->
            set_state_and_effect (fun state ->
              step_root_delivery ~on_error:fail_feed_transport state delivery)))
  in
  let timeline_presentation_key state =
    Option.map (fun m -> startup_scope state,m.Graph_service.startup.graph_generation,m.startup.network_phase) state.manager
  in
  let prev_timeline_presentation_key = graph_ref (fun () -> (timeline_presentation_key initial_state)) in
  let timeline_presentation_callback = function
    | None -> Effect.ignore
    | Some (scope,_,phase) ->
      let request=match phase with
        | Graph_service.Local_only -> Journal_platform.scoped_online_cancelled_request scope
        | Online_after_timeline -> Journal_platform.scoped_timeline_presented_request scope
        | Online_by_user -> Journal_platform.scoped_online_requested_request scope in
      platform_request request ~f:(fun _ -> Effect.ignore)
  in
  let favorites_drain_key state = state.favorites_requests in
  let prev_favorites_drain_key = graph_ref (fun () -> (favorites_drain_key initial_state)) in
  let favorites_drain_callback requests =
    let deliver (request : Journal_graph_request.favorites_request) =
      if request.graph_generation <> !state_ref.graph_state.generation
      then Effect.ignore
      else
        Effect.bind
          (Effect.of_thunk (fun () ->
             deliver_output (submit (Journal_graph_request.Load_favorites request))))
          ~f:(fun delivery -> apply_graph_responses set_state_and_effect delivery.responses)
    in
    Effect.bind
      (set_state (fun state ->
         { state with
           favorites_requests =
             List.filter
               (fun request -> not (List.mem request requests))
               state.favorites_requests
         }))
      ~f:(fun () -> Effect.many (List.map deliver requests))
  in
  let timeline_drain_key state =
    if not (state.graph_ready && state.feed_loaded)
    then None
    else
      Option.map
        (fun request -> state.next_request_generation, request)
        (Journal_timeline_state.next_request state.timeline)
  in
  let prev_timeline_drain_key = graph_ref (fun () -> (timeline_drain_key initial_state)) in
  let timeline_drain_callback = function
    | None -> Effect.ignore
    | Some (generation, request) ->
      set_state_and_effect (fun state ->
        if timeline_drain_key state <> Some (generation, request)
        then state, Effect.ignore
        else
          let timeline = advance_timeline state.timeline (Begin_request { generation; request }) in
          ( { state with timeline; next_request_generation = Int64.succ generation }
          , Effect.bind
              (Effect.of_thunk (fun () ->
                 deliver_output (submit (worker_request generation request))))
              ~f:(fun delivery ->
                set_state_and_effect (fun state ->
                  let state, after_install = apply_delivery_responses state delivery in
                  let state =
                    match delivery.error, request with
                    | Some message, Journal_timeline_state.Day { day; _ } ->
                      { state with
                        timeline =
                          advance_timeline state.timeline
                            (Fail_day_request { generation; day; stale_cursor = false; message })
                      }
                    | _ -> state
                  in
                  state, after_install)) ))
  in
  let send_route_requests effects =
    Effect.many
      (List.map
         (function
           | Journal_routes.Send_graph_request request -> send request
           | Discard_staged_attachment _ -> assert false)
         effects)
  in
  let detail_drain_key state =
    if not state.graph_ready
    then None
    else (
      let scope = Detail_outline.scope state.routes in
      match Journal_routes.initial_load state.routes with
      | Some key -> Some (`Initial (scope, key))
      | None ->
        Option.bind (Journal_routes.detail state.routes) (fun detail ->
          Option.map
            (fun block_id -> `Visible (scope, Journal_detail.session_id detail, block_id))
            (Journal_detail.next_automatic_load detail)))
  in
  let prev_detail_drain_key = graph_ref (fun () -> (detail_drain_key initial_state)) in
  let detail_drain_callback = function
    | None -> Effect.ignore
    | Some (`Initial (scope, key)) ->
      set_state_and_effect (fun state ->
        if state.graph_ready
           && Detail_outline.scope state.routes = scope
           && Journal_routes.initial_load state.routes = Some key
        then (
          let { Journal_routes.next = routes; effects } =
            Journal_routes.step state.routes Load_initial
          in
          { state with routes }, send_route_requests effects)
        else state, Effect.ignore)
    | Some (`Visible (scope, session, block_id)) ->
      set_state_and_effect (fun state ->
        match Journal_routes.detail state.routes with
        | Some detail when state.graph_ready
            && Detail_outline.scope state.routes = scope
            && Journal_detail.session_id detail = session
            && Journal_detail.next_automatic_load detail = Some block_id ->
          let { Journal_detail.next = detail; effects = requests } =
            Journal_detail.step detail Load_next
          in
          ( { state with routes = update_route_detail state.routes detail }
          , Effect.many (List.map send requests) )
        | _ -> state, Effect.ignore)
  in
  let prev_capture_imports_key = graph_ref (fun () -> initial_state.capture_imports) in
  let accepted_import_host generation =
    if not !termination_in_flight then None else
    match current_owner () with
    | Some owner
      when owner.graph_generation = generation
           && !state_ref.graph_state.phase = Logseq_db_worker.Graph_open
           && !state_ref.graph_state.graph_id = Some owner.graph_id ->
      active_coordination_host ()
    | _ -> None
  in
  let rec drain_imports () =
    if Hashtbl.length (!capture_staged_items_cell) > 0 || Queue.is_empty (!capture_import_queue_cell)
    then Effect.ignore
    else (
      let generation, target, staged = Queue.take (!capture_import_queue_cell) in
      let operation = Journal_asset_import.staged_token staged in
      let admitted_host = accepted_import_host generation in
      let failure =
        if
          (not !running)
          || !state_ref.graph_state.generation <> generation
          || (not !state_ref.write_enabled)
          || (!termination_in_flight && Option.is_none admitted_host)
        then Some "The destination is no longer ready for imports."
        else (
          match send_coordinated_import ?admitted_host (Journal_asset_import.to_import staged ~target)
            (generation,operation,None) with
          |Ok()->
            Hashtbl.replace (!capture_staged_items_cell) operation
              {batch={batch_generation=generation;batch_target=Logseq_db_types.Graph_types.Uuid.to_string target;batch_items=[staged]};
               direct_asset=None};
            None
          |Error message->Some message)
      in
      match failure with
      | None -> Effect.ignore
      | Some message ->
        Effect.bind
          (set_state (fun state ->
             let state =
               import_failure_transition
                 state
                 { batch_generation = generation
                 ; batch_target = Logseq_db_types.Graph_types.Uuid.to_string target
                 ; batch_items = [ staged ]
                 }
             in
             if state.graph_state.generation <> generation
             then state
             else
               { state with
                 import_completion = Some (operation, Some message)
               ; timeline_notice = Some (Import_failed message)
               }))
          ~f:(fun () ->
            Effect.bind (drain_imports ()) ~f:(fun () ->
              if !termination_in_flight then finish_termination ()
              else Effect.ignore)))
  in
  drain_capture_imports := drain_imports;
  let capture_imports_callback batch =
    match batch with
    | None -> Effect.ignore
    | Some batch ->
      Effect.bind
        (set_state (fun state ->
           match state.capture_imports with
           | Some pending when pending == batch -> { state with capture_imports = None }
           | _ -> state))
        ~f:(fun () ->
          match Logseq_db_types.Graph_types.Uuid.of_string batch.batch_target with
          | Error _ ->
            Effect.of_thunk (fun () ->
              run_cleanup (cleanup_files batch.batch_items);
              Effect.run (finish_termination ()))
          | Ok target ->
            List.iter
              (fun staged ->
                 Queue.add (batch.batch_generation, target, staged) (!capture_import_queue_cell))
              batch.batch_items;
            drain_imports ())
  in
  let prev_upload_key = graph_ref (fun () -> (upload_context initial_state)) in
  let upload_callback () =
    Effect.run
      (set_state (fun state ->
         { state with
           uploads = Journal_uploads.sync state.uploads (upload_context state)
         }))
  in
  let prev_media_key = graph_ref (fun () -> (media_key initial_state)) in
  let media_callback () =
    Effect.run
      (Effect.bind
         (Effect.of_thunk (fun () -> sync_media !state_ref))
         ~f:(fun () -> flush_media set_state))
  in
  let schedule_after span thunk =
    let owner=current_owner () in
    let thunk ()=run_owned owner (fun () -> Effect.of_thunk thunk) in
    ignore
      (Thread.create
         (fun () ->
            if span > 0. then Unix.sleepf span;
            if !running then Journal_pump.enqueue pump thunk)
         ())
  in
  schedule_insertion_recovery:=(fun root recovery->
    schedule_after recovery.Journal_graph_mutation_confirmation.Pure_insertion.delay(fun()->
      let output=Journal_graph_runtime.resume_insertion_recovery (!graph_runtime_cell) ~root recovery in
      let delivery=deliver_output output in
      Effect.run(apply_graph_responses set_state_and_effect delivery.responses)));
  let startup_loading_key state =
    let presentation = state.startup_presentation in
    if Journal_startup.Presentation.initial_attempt presentation then None
    else Option.map (fun key -> key, Journal_startup.Presentation.loading_delay presentation)
      (Journal_startup.Presentation.loading_request presentation)
  in
  let prev_startup_loading_key = ref None in
  let arm_startup_loading_timer (key,delay) =
    let started = Mtime_clock.counter () in
    schedule_after delay (fun () -> Effect.run (set_root_state (fun state ->
      let elapsed = Mtime.Span.to_float_ns (Mtime_clock.count started) *. 1e-9 in
      let next = step_startup_presentation state.startup_presentation (Elapsed(key,elapsed)) in
      if next == state.startup_presentation then state else {state with startup_presentation=next})))
  in
  let detail_loading_key state =
    state.graph_state.generation, Journal_routes.loading_requests state.routes
  in
  let prev_detail_loading_key = graph_ref (fun () -> (detail_loading_key initial_state)) in
  let arm_detail_loading_timer graph_generation entry_id request_generation =
    let started = Mtime_clock.counter () in
    schedule_after 0.1 (fun () ->
      Effect.run (set_state (fun state ->
        if state.graph_state.generation <> graph_generation then state
           else (
          let elapsed = Mtime.Span.to_float_ns (Mtime_clock.count started) *. 1e-9 in
          let routes = route_state state.routes
            (Observe_loading_delay { entry_id; request_generation; elapsed }) in
             if routes == state.routes then state else { state with routes }))))
  in
  let sync_error_timer_generation = graph_ref (fun () -> 0) in
  let arm_sync_error_timer sequence =
    incr sync_error_timer_generation;
    let generation = !sync_error_timer_generation in
    schedule_after sync_error_card_lifetime (fun () ->
      if !sync_error_timer_generation = generation then
        Effect.run (set_state (fun state -> match state.sync_error with
          | Some {sequence=current;_} when Int64.equal current sequence -> {state with sync_error=None}
          | None | Some _ -> state)))
  in
  let prev_sync_error_key =
    graph_ref (fun () -> Option.map (fun notice -> notice.sequence) initial_state.sync_error)
  in
  let read_picker : type value. owner:Graph_service.timeline_scope option -> label:string -> maximum_items:int ->
      value Wc.query -> ((value, string) result -> unit) -> unit =
    fun ~owner ~label ~maximum_items query finish ->
      let unavailable = "Could not load " ^ label ^ "." in
      let failed error = finish (Error (Coordination_host.reply_error_message
        ~fallback:unavailable error)) in
      match owner, ensure_coordination () with
      | Some owner, Ok host ->
        (match Coordination_host.plan_query_when_available host ~owner ~maximum_items
          ~maximum_bytes:Worker_pure_data.maximum_response_bytes query with
         | Error _ -> finish (Error unavailable)
         | Ok ticket -> Coordination_host.watch_read host ticket ~f:(fun origin reply ->
           run_owned (Some owner) (fun () -> Effect.of_thunk (fun () ->
             match origin, reply with
             | Some (session, _), Wc.Answered (Ok value)
               when Coordination_host.validate_session ~owner host session = Ok () -> finish (Ok value)
             | _, Wc.Answered (Ok _) -> finish (Error ("The graph changed. Reload " ^ label ^ "."))
             | _ -> failed reply))))
      | _ -> finish (Error "The graph is not ready.")
  in
  let load_capture_bots state =
    let generation = state.next_request_generation in
    let owner = timeline_scope state in
    let current state =
      (match state.modal with
       | Capture_sheet | Status_sheet "capture-draft" -> true
       | _ -> false)
      && Option.exists (fun menu -> menu.generation = generation) state.capture_bot_menu
    in
    let publish choices =
      Effect.run (set_state (fun state ->
        if current state
        then { state with capture_bot_menu = Some { generation; choices = Some choices } }
        else state))
    in
    let rec load after collected =
      if current !state_ref then
        read_picker ~owner ~label:"bots" ~maximum_items:200 (Wc.Bot_pages after)
          (function
            | Error message -> publish (Error message)
            | Ok { items; next } ->
              let collected = Rrbvec.append collected (Rrbvec.of_list items) in
              match next with
              | None -> publish (Ok collected)
              | Some after -> load (Some after) collected)
    in
    let pending =
      { state with
        capture_bot_menu = Some { generation; choices = None }
      ; next_request_generation = Int64.succ generation
      }
    in
    pending, Effect.of_thunk (fun () -> load None Rrbvec.empty)
  in
  let search_filter_tags ~owner picker ~after ~debounce =
    let current state = state.modal = Filters_sheet
      && state.filter_tag_picker.sheet_epoch = picker.sheet_epoch
      && state.filter_tag_picker.search_epoch = picker.search_epoch in
    let run () = run_owned owner (fun () -> Effect.of_thunk (fun () ->
      if current !state_ref then
        read_picker ~owner ~label:"tags" ~maximum_items:24 (Wc.Tag_search { prefix = picker.prefix; after })
          (fun result -> Effect.run (set_state (fun state ->
            if not (current state) then state else
            let page = match result with Ok page -> Tag_results page | Error message -> Tag_failed message in
            { state with filter_tag_picker = { state.filter_tag_picker with page } }))))) in
    Effect.of_thunk (fun () -> if debounce then schedule_after 0.15 run else run ())
  in
  let resolve_filter_tag_labels ~owner ~sheet_epoch tags =
    let rec resolve = function
      | [] -> ()
      | uuid :: rest ->
        let state = !state_ref in
        if state.modal = Filters_sheet && state.filter_tag_picker.sheet_epoch = sheet_epoch then
          read_picker ~owner ~label:"tag" ~maximum_items:1 (Wc.Page { uuid; revision = None }) (fun result ->
            (match result with
             | Ok (Worker_pure_data.V2_present_page { page; _ }) when not page.recycled ->
               Effect.run (set_state (fun state ->
                 let picker = state.filter_tag_picker in
                 if state.modal <> Filters_sheet || picker.sheet_epoch <> sheet_epoch then state else
                 let labels = (uuid, page.title) :: List.remove_assoc uuid picker.labels in
                 { state with filter_tag_picker = { picker with labels } }))
             | Ok _ -> Effect.run (set_state (fun state ->
                 let picker = state.filter_tag_picker in
                 if state.modal <> Filters_sheet || picker.sheet_epoch <> sheet_epoch then state else
                 { state with filter_tag_picker = { picker with labels = List.remove_assoc uuid picker.labels } }))
             | Error _ -> ());
            resolve rest)
    in
    Effect.of_thunk (fun () -> resolve tags)
  in
  let handle_dispatch payload =
    let snapshot = !state_ref in
    let update f = set_state f in
    let with_request next request =
      Effect.many [ update (fun _ -> next); send request ]
    in
    let with_direct_request next request =
      set_state_and_effect(fun _ -> next,send request)
    in
    let open_block ~cancel_scroll block_id =
      let target = Journal_routes.prepare_open snapshot.routes ~block_id in
      set_state_and_effect (fun state ->
        let generation = state.next_request_generation in
        let { Journal_routes.next = routes; effects } =
          Journal_routes.step state.routes (Open_detail (target, generation))
        in
        if effects = []
        then state, Effect.ignore
        else
          ( { state with
              routes
            ; timeline =
                (if cancel_scroll
                 then advance_timeline state.timeline Cancel_scroll
                 else state.timeline)
            ; next_request_generation = Int64.succ generation
            }
          , send_route_requests effects ))
    in
    let open_code_block (block : Journal_model.t) =
      let block_id = Journal_model.id block in
      let target = Journal_routes.prepare_open snapshot.routes ~block_id in
      let text = Journal_model.source block in
      let language = Journal_header.code_language block in
      set_state_and_effect (fun state ->
        let { Journal_routes.next = routes; _ } =
          Journal_routes.step state.routes (Open_code_detail (target, text, language))
        in
        if routes == state.routes
        then state, Effect.ignore
        else
          ( { state with
              routes
            ; timeline = advance_timeline state.timeline Cancel_scroll
            }
          , Effect.ignore ))
    in
    let open_favorite membership_id =
      match
        Rrbvec.find_opt
          (fun (item : Worker_pure_data.favorite_item) ->
             Logseq_db_types.Graph_types.Uuid.to_string item.membership_uuid
             = membership_id)
          (Journal_routes.Favorites.items snapshot.favorites)
      with
      | Some item -> open_block ~cancel_scroll:false (Journal_routes.favorite_block_id item)
      | None -> Effect.ignore
    in
    let detail_scope = Detail_outline.scope snapshot.routes in
    let detail_owner = Option.map owner_key (timeline_scope snapshot) in
    let is_current_detail state =
      Detail_outline.scope state.routes = detail_scope
      && Option.map owner_key (timeline_scope state) = detail_owner
      && Option.map owner_key !visible_owner = detail_owner
    in
    let detail_event event =
      set_state_and_effect (fun state ->
        match Journal_routes.active_entry_id state.routes, Journal_routes.detail state.routes with
        | Some entry_id, Some previous when is_current_detail state ->
          let { Journal_detail.next; effects } = Journal_detail.step previous event in
          let state =
            if next == previous
            then state
            else { state with routes = update_route_detail ~entry_id state.routes next }
          in
          state, Effect.many (List.map send effects)
        | _ -> state, Effect.ignore)
    in
    let with_live_detail_save revision f =
      set_state_and_effect (fun state ->
        match Journal_routes.active_entry_id state.routes, Journal_routes.detail state.routes with
        | Some entry_id, Some detail
          when is_current_detail state
               && state.modal = Append_sheet
               && state.write_enabled
               && state.pending_delete = None
               && state.pending_status = None
               && Journal_detail.composer_revision detail = revision ->
          f state entry_id detail
        | _ -> state, Effect.ignore)
    in
    let update_draft ~toggle source =
      if
        (not snapshot.write_enabled)
        || snapshot.pending_delete <> None
        || snapshot.pending_status <> None
      then Effect.ignore
      else
        update (fun state ->
          match Journal_routes.detail state.routes with
          | Some detail when is_current_detail state ->
            let detail = (Journal_detail.step detail (Edit_child_source source)).next in
            let selecting =
              toggle
              && Option.fold
                   ~none:true
                   ~some:(fun capture ->
                     Journal_capture.task_state capture = Journal_model.No_status)
                   (Journal_detail.child_capture detail)
            in
            let detail =
              match toggle, state.task_catalog.default_status with
              | true, Some uuid ->
                (Journal_detail.step detail
                   (Toggle_child_task
                      (Journal_model.Status (Logseq_db_types.Graph_types.Uuid.to_string uuid)))).next
              | true, None when not selecting ->
                (Journal_detail.step detail (Toggle_child_task Journal_model.Default_status)).next
              | _ -> detail
            in
            { state with
              routes = update_route_detail state.routes detail
            ; modal =
                (if selecting && state.task_catalog.default_status = None
                 then Status_sheet "append-draft"
                 else state.modal)
            }
          | _ -> state)
    in
    let admit_direct_capture source =
      match
        ( snapshot.write_enabled
        , snapshot.pending_delete
        , snapshot.pending_status
        , snapshot.calendar )
      with
      | false, _, _, _
      | true, Some _, _, _
      | true, None, Some _, _
      | true, None, None, None -> Effect.ignore
      | true, None, None, Some _ ->
        let capture =
          match snapshot.direct_capture with
          | None ->
            Journal_capture.initial { session_number = snapshot.next_local_sequence; source }
            |> Result.get_ok
          | Some capture -> (Journal_capture.step capture (Replace_source source)).next
        in
        (match Journal_capture.phase capture with
         | Saving -> Effect.ignore
         | Failed _ ->
           let capture, retry = Journal_capture.retry_attempt capture in
           (match retry with
            | Some (Journal_capture.Retry_capture request) ->
              with_direct_request
                (step_root snapshot (Capture_admitted capture))
                request
            | Some (Journal_capture.Retry_asset import) ->
              (match Journal_capture.pending_attachments capture with
               | staged :: _ ->
                 set_state_and_effect (fun state ->
                   let state = step_root state (Capture_admitted capture) in
                   let generation = state.graph_state.generation in
                   ( state
                   , retry_or_send_asset_import ~owner:None ~generation ~staged import ))
               | [] -> Effect.ignore)
            | None -> Effect.ignore)
         | Editing ->
           if not (Journal_capture.can_save capture)
           then Effect.ignore
           else (
             match asset_preflight_error capture with
             | Some message ->
               update (fun state ->
                 set_composer_error state Timeline_composer
                   (Some (Local_capture_failure message)))
             | None ->
             match Journal_calendar.Sampler.sample calendar_sampler with
             | Error error ->
               update (fun state ->
                 { state with
                   capture_error =
                     Some (Local_capture_failure (Journal_calendar.error_message error))
                 ; capture_error_owner = Some Timeline_composer
                 })
             | Ok calendar ->
               Journal_graph_runtime.set_calendar (!graph_runtime_cell) calendar;
               let creation_time =
                 match Journal_capture.shared_draft capture with
                 | Some (_, time) -> time
                 | None -> Journal_time.of_calendar calendar |> Result.get_ok
               in
               let number = snapshot.next_local_sequence in
               if Journal_capture.asset_only capture then
                 let capture =
                   Journal_capture.admit_asset_save capture ~creation_time
                 in
                 (match
                    ( Journal_capture.asset_import capture
                    , Journal_capture.pending_attachments capture )
                  with
                  | Some import, staged :: _ ->
                    set_state_and_effect (fun state ->
                      let state =
                        step_root
                          { state with
                            calendar = Some calendar
                          ; next_local_sequence = Int64.succ number
                          }
                          (Capture_admitted capture)
                      in
                      let generation = state.graph_state.generation in
                      ( state
                      , retry_or_send_asset_import ~owner:None ~generation ~staged import ))
                  | _ -> Effect.ignore)
               else
                 let admission =
                   with_block_identity
                     ~creation_time
                     ~f:(fun block_id ->
                       Journal_capture.admit_save
                         capture
                         ~mutation_id:(fresh_identity ())
                         ~block_id:(Logseq_db_types.Graph_types.Uuid.to_string block_id)
                         ~sibling_order:(sibling_order number)
                         ~calendar_generation:(Journal_calendar.generation calendar)
                         ~creation_time)
                     ()
                 in
                 (match admission with
                  | Error message ->
                    update (fun state ->
                      { state with
                        direct_capture = Some capture
                      ; capture_error = Some (Local_capture_failure message)
                      ; capture_error_owner = Some Timeline_composer
                      })
                  | Ok (_, None) -> Effect.ignore
                  | Ok (capture, Some request) ->
                    with_direct_request
                      (step_root
                         { snapshot with
                           calendar = Some calendar
                         ; next_local_sequence = Int64.succ number
                         }
                         (Capture_admitted capture))
                      request)))
    in
    let payload =
      match payload with
      | Detail_action (owner, action) ->
        if owner = Detail_outline.scope snapshot.routes
        then action
        else Native_payload Unit
      | action -> action
    in
    match payload with
    | Startup_retry ->
      ignore (step_account_lifecycle Invalidate);
      Effect.bind (update (fun state -> {state with startup_presentation=
        step_startup_presentation state.startup_presentation Retry})) ~f:(fun () -> managed_startup)
    | Open_settings ->
      update (fun state -> { state with asset_settings_open = true })
    | Open_feature_demos ->
      update (fun state ->
        if state.modal = No_modal
           && not state.asset_settings_open
           && Journal_routes.route state.routes = Timeline
           && Journal_routes.destination state.routes = Journals
        then { state with modal = Feature_demos }
        else state)
    | Close_feature_demos ->
      update (fun state ->
        if state.modal = Feature_demos then { state with modal = No_modal } else state)
    | Asset_settings text ->
      (match Journal_asset_settings.decode text with
       | None -> Effect.ignore
       | Some Dismissed ->
         update (fun state -> { state with asset_settings_open = false })
       | Some (Days settings) ->
         Effect.bind (Effect.of_thunk (fun () ->
           if !asset_settings <> Some settings
           then (
             asset_settings := Some settings;
             let current = !state_ref in
             if current.graph_state.phase = Graph_open
             then
               refresh_assets
                 ~graph_generation:current.graph_state.generation
                 current.calendar))) ~f:(fun()->flush_media set_state))
    | Retry_attachment_upload (generation, operation) ->
      Effect.of_thunk (fun () ->
        let state = !state_ref in
        let uploads = Journal_uploads.sync state.uploads (upload_context state) in
        if state.modal = Diagnostics && state.graph_state.generation = generation
           && Journal_uploads.can_retry uploads operation
        then (
          let report state message = report_ui_error state ~operation:"retryUpload" ~phase:"worker" ~message in
          let fail message = set_state (fun state -> report state message) () in
          match coordinated_asset_context () with
          | None -> fail "The upload owner is not ready. Try again after the graph is ready."
          | Some (owner, host, session) ->
            let upload =
              Coordination.session_asset_notices (Coordination_host.view host) session
              |> List.find_map (fun notice ->
                match Wc.asset_notice_data notice with
                | Graph_service.Upload_status value when Wc.Uuid.equal value.operation operation ->
                  Wc.upload_operation notice
                | _ -> None)
            in
            (match upload with
             | None -> fail "The current upload status is still loading. Try again after it refreshes."
             | Some upload ->
               (match Coordination_host.request host session (Wc.Retry_upload upload) with
                | Error error -> fail (coordinated_error_message error)
                | Ok ticket ->
                  Coordination_host.watch host ticket ~f:(function
                    | Wc.Answered (Ok ()) | Answered (Error Revoked_session)
                    | Interrupted Cancelled | Interrupted Worker_stopped -> ()
                    | _ ->
                      if runtime_owner_is_live !state_ref owner then
                        run_owned (Some owner) (fun () ->
                          set_state (fun state ->
                            report state "The upload retry did not finish. Check its status and retry the same attachment.")))))))
    | Native_payload (Ui.Event.Payload.Confirmation_response response) ->
      set_state_and_effect (fun state ->
        match state.modal with
        | Cache_reset_confirmation graph_id
          when response.token = state.confirmation_sequence ->
          (match response.result with
           | Action "delete" ->
             (match state.manager with
              | Some manager when local_copy_removable graph_id manager
                  && state.local_copy_deleting = None ->
                let request : Graph_service.local_copy_request =
                  { graph_id; account_generation = manager.startup.account_generation }
                in
                ( { state with
                    modal = No_modal
                  ; local_copy_deleting = Some request
                  ; local_copy_message = None
                  }
                , Effect.bind(Effect.of_thunk cancel_local_copy_checks) ~f:(fun()->
                    start_copy_removal request ~f:(fun result->
                      Effect.bind(set_root_state(fun state->
                        if state.local_copy_deleting<>Some request then state else
                        let state={state with local_copy_deleting=None} in
                        match result with
                        |Error error->{state with local_copy_message=Some (Error (coordinated_error_message error))}
                        |Ok()->{(discard_graph_copy_draft state graph_id)with
                          local_copies=Local_copies.add(Logseq_db_types.Graph_types.Uuid.to_string graph_id)
                            (Ok Graph_service.Not_downloaded)state.local_copies;local_copy_message=None})) ~f:finish_termination)) )
              | _ -> { state with modal = No_modal }, Effect.ignore)
           | Action "cancel" | Dismissed -> { state with modal = No_modal }, Effect.ignore
           | Action _ -> state, Effect.ignore)
        | _ -> state, Effect.ignore)
    | Native_payload (Ui.Event.Payload.Text_edit edit) ->
      update (fun state ->
        match state.modal, state.manager with
        | Capture_sheet, _ -> step_root state (Capture_native_edit edit)
        | Append_sheet, _ ->
          (match Journal_routes.detail state.routes with
           | None -> state
           | Some detail ->
             let next = (Journal_detail.step detail (Edit_child edit)).next in
             if next == detail
             then state
             else { state with routes = update_route_detail state.routes next })
        | _, Some { startup = { awaiting_e2ee_password = true; _ }; _ }
        | _, Some { startup = { failure = Some During_e2ee; _ }; _ }
          when not (Unlock_presentation.pending state.unlock) ->
          let e2ee_password = (Journal_capture.step state.e2ee_password (Native_edit edit)).next in
          if e2ee_password == state.e2ee_password
          then state
          else { state with e2ee_password }
        | _ -> state)
    | Capture_submit ->
      (match snapshot.modal, snapshot.direct_capture with
       | Capture_sheet, Some capture ->
         admit_direct_capture (Journal_capture.source capture)
       | _ -> Effect.ignore)
    | Select_journals ->
      update (fun state -> step_root state (Select Journal_routes.Journals))
    | Timeline_jump_down ->
      update (fun state ->
        let timeline = advance_timeline state.timeline Request_jump_down in
        if timeline == state.timeline then state else { state with timeline })
    | Select_favorites ->
      update (fun state -> step_root state (Select Journal_routes.Favorites))
    | Favorites_retry -> update (fun state -> favorites_event state Retry)
    | Native_payload
        (Ui.Event.Payload.Int64_pair { first = first_index; second = last_exclusive })
      when Journal_routes.route snapshot.routes = Timeline
           && Journal_routes.destination snapshot.routes = Journal_routes.Favorites ->
      let total = Rrbvec.length snapshot.favorites_media_roots in
      let bounded value =
        Int64.to_int (Int64.min (Int64.of_int total) (Int64.max 0L value))
      in
      let first_index = bounded first_index in
      let last_exclusive = max first_index (bounded last_exclusive) in
      update (fun state ->
        favorites_event state (Visible { first_index; last_exclusive }))
    | Native_payload (Ui.Event.Payload.Visible_range _)
      when Journal_routes.destination snapshot.routes = Journal_routes.Favorites ->
      Effect.ignore
    | Native_payload (Ui.Event.Payload.Visible_range range) ->
      let total = Int64.of_int (Journal_timeline_state.retained_slot_count snapshot.timeline) in
      let bounded value = Int64.to_int (Int64.min total (Int64.max 0L value)) in
      let first = bounded range.first_index in
      let last = bounded range.last_exclusive in
      let rec collect index roots =
        if index >= last
        then roots
        else (
          let roots =
            match Journal_timeline_state.retained_slot snapshot.timeline index with
            | Some (Top_level entry) ->
              Journal_model.id entry.block
              :: List.rev_append
                   (List.map
                      (fun (child : Journal_graph_projection.child_summary) ->
                         child.block_id)
                      entry.child_summaries)
                   roots
            | _ -> roots
          in
          collect (index + 1) roots)
      in
      Journal_media_runtime.retain_visible_roots
        ~owner:(media_presentation_scope snapshot ~detail:false)
        (!media_runtime_cell)
        (collect first []);
      let observe timeline =
        let total_count = Journal_timeline_state.retained_slot_count timeline in
        let bounded value =
          value |> Int64.max 0L |> Int64.min (Int64.of_int total_count) |> Int64.to_int
        in
        let first_index = bounded range.first_index in
        let last_exclusive = bounded range.last_exclusive in
        advance_timeline timeline (Observe_visible_range { first_index; last_exclusive })
      in
      Effect.bind (flush_media set_state) ~f:(fun () ->
        if
          Journal_routes.route snapshot.routes <> Timeline
          || observe snapshot.timeline = snapshot.timeline
        then Effect.ignore
        else update (fun state -> { state with timeline = observe state.timeline }))
    | Native_payload (Ui.Event.Payload.Navigation_path_changed []) -> update back_state
    | Native_payload (Ui.Event.Payload.Bool false) ->
      update (fun state ->
        match state.modal with
        | Diagnostics | Loading_logs _ | Logs _ ->
          { state with
            modal = No_modal
          ; admission_refresh = (Admission_refresh.step state.admission_refresh Closed).next
          }
        | No_modal | Feature_demos -> state
        | Capture_sheet -> step_root state Capture_closed
        | Capture_bots_sheet _ ->
          { state with
            modal =
              (match state.direct_capture with
               | Some _ -> Capture_sheet
               | None -> No_modal)
          }
        | Filters_sheet -> cancel_filters state
        | Append_sheet | Status_sheet _ | Error_info | Cache_reset_confirmation _ ->
          { state with modal = No_modal })
    | Media_range (owner, first, last)
      when List.mem owner (media_presentation_scopes snapshot) ->
      Effect.bind
        (Effect.of_thunk (fun () ->
           sync_media snapshot;
           Option.iter
             (fun rows ->
                let total = List.length rows in
                let bounded value =
                  Int64.to_int (Int64.min (Int64.of_int total) (Int64.max 0L value))
                in
                let first = bounded first in
                let last = max first (bounded last) in
                let roots =
                  List.filter_map
                    Fun.id
                    (List.mapi
                       (fun index root ->
                          if index >= first && index < last then root else None)
                       rows)
                in
                Journal_media_runtime.retain_visible_roots ~owner (!media_runtime_cell) roots)
             (List.assoc_opt owner (media_detail_roots snapshot))))
        ~f:(fun () -> flush_media set_state)
    | Media (owner, event) when List.mem owner (media_presentation_scopes snapshot) ->
      let source_active =
        owner
        = media_presentation_scope
            snapshot
            ~detail:(Journal_routes.route snapshot.routes <> Timeline)
      in
      let allowed_root =
        Option.fold
          ~none:true
          ~some:(fun rows -> List.mem (Some event.Journal_media_view.root) rows)
          (List.assoc_opt owner (media_detail_roots snapshot))
      in
      Effect.bind
        (Effect.of_thunk (fun () ->
           sync_media snapshot;
           if event.visible && not allowed_root
           then ()
           else (
             match event.action with
             | Root ->
               Journal_media_runtime.root_visible
                 ~owner
                 !media_runtime_cell
                 ~root:event.root
                 event.visible
             | Asset ->
               Journal_media_runtime.asset_visible
                 ~owner
                 !media_runtime_cell
                 ~root:event.root
                 ~asset:event.asset
                 event.visible
             | Preview ->
               Journal_media_runtime.preview_visible
                 !media_runtime_cell
                 ~owner
                 ~slot:event.slot
                 ~root:event.root
                 ~asset:event.asset
                 event.visible
             | _ when event.visible && not source_active -> ()
             | Retry ->
               Journal_media_runtime.retry
                 ~owner
                 !media_runtime_cell
                 ~root:event.root
                 ~asset:event.asset
             | Next -> Journal_media_runtime.next !media_runtime_cell ~root:event.root)))
        ~f:(fun () ->
          Effect.bind (flush_media set_state) ~f:(fun () ->
            if
              event.action = Journal_media_view.Retry
              && ((not event.visible) || (source_active && allowed_root))
            then retry_media_change_application ()
            else Effect.ignore))
    | Import_asset value ->
      let import_payload = value in
      if Journal_asset_import.is_dismissal import_payload
      then Effect.ignore
      else (
        match Journal_routes.detail snapshot.routes with
        | None -> Effect.ignore
        | Some detail ->
          let target =
            Logseq_db_types.Graph_types.Uuid.of_string
              (Journal_model.id (Journal_detail.root detail))
          in
          let source =
            Result.bind target (fun target ->
              Journal_asset_import.decode ~target import_payload)
          in
          (match source with
           | Error _ -> Effect.ignore
           | Ok source ->
             let operation =
               Logseq_db_types.Graph_types.Uuid.to_string source.operation
             in
             let graph_generation = snapshot.graph_state.generation in
             Effect.bind
               (Effect.of_thunk (fun () ->
                  if not snapshot.write_enabled
                  then Some "The destination is not ready for imports"
                  else (
                    let owner=Option.map(fun id->id,Journal_routes.detail_request_generation snapshot.routes)
                      (Journal_routes.active_entry_id snapshot.routes) in
                    match send_coordinated_import source(graph_generation,operation,owner) with
                    |Ok()->None
                    |Error message->Some message)))
               ~f:(function
                 | None -> Effect.ignore
                 | Some message ->
                   update (fun state ->
                     { state with import_completion = Some (operation, Some message) }))))
    | Graph_swipe_prepare ->
      (match next_resident_owner snapshot with
       | None->Effect.ignore
       | Some owner ->
         landed_owner:=None;preview_owner:=Some(owner_key owner);
         Effect.bind (update(fun state->{state with graph_preview=Some(Logseq_db_types.Graph_types.Uuid.to_string owner.graph_id)}))
           ~f:(fun ()->Effect.of_thunk(fun ()->run_owned (Some owner) (fun ()->Effect.of_thunk(fun ()->
             ignore(dispatch_worker Graph_service.Get_graph_state : Worker.send_result))))))
    | Graph_swipe_commit ->
      (match next_resident_owner snapshot with
       | Some owner when snapshot.graph_preview=Some(Logseq_db_types.Graph_types.Uuid.to_string owner.graph_id) ->
         landed_owner:=Some(owner_key owner);
         Effect.bind (update(fun state->{state with graph_preview_revision=state.graph_preview_revision+1}))
           ~f:(fun ()->send_manager(Graph_service.Focus_resident_graph owner.graph_id))
       | _->update(fun state->{state with graph_preview=None}))
    | Graph_swipe_cancel ->
      landed_owner:=None;preview_owner:=None;update(fun state->{state with graph_preview=None})
    | Cancel_resident_replacement -> update (fun state->{state with resident_replacement=None})
    | Remove_resident value ->
      (match Wc.Uuid.of_string value with
       |Error _->Effect.ignore
       |Ok graph->
         Effect.bind(set_root_state(fun state->{state with
           graph_picker_open=(if Option.exists(fun(m:Graph_service.snapshot)->m.selected_graph=Some graph)state.manager
             then false else state.graph_picker_open);
           resident_replacement=None;local_copy_message=None}))
           ~f:(fun()->begin_host_change(Wc.Graph_will_close graph) ~f:(fun result->
             set_root_state(fun state->{state with
               graph_picker_open=(if Result.is_error result then true else state.graph_picker_open);
               local_copy_message=match result with
                 |Ok()->state.local_copy_message
                 |Error error->Some (Error (coordinated_error_message error))}))))
    | Move_resident (index,direction) ->
      let ids=Option.fold ~none:[] ~some:(fun (m:Graph_service.snapshot)->m.resident_graphs) snapshot.manager in
      let target=index+direction in
      if target<0 || target>=List.length ids then Effect.ignore else
      let moved=List.mapi (fun i id-> if i=index then List.nth ids target else if i=target then List.nth ids index else id) ids in
      send_manager (Graph_service.Configure_resident_graphs moved)
    | Replace_resident previous ->
      (match snapshot.resident_replacement,Wc.Uuid.of_string previous with
       |Some replacement,Ok old_graph->
         (match Wc.Uuid.of_string replacement with
          |Error _->Effect.ignore
          |Ok graph_id->
            let original=Option.fold ~none:[] ~some:(fun(m:Graph_service.snapshot)->m.resident_graphs)snapshot.manager in
            let index=List.find_index((=)old_graph)original |> Option.value ~default:0 in
            Effect.bind(set_root_state(fun state->{state with graph_picker_open=false;local_copy_message=None}))
              ~f:(fun()->begin_host_change(Wc.Graph_will_close old_graph) ~f:(function
                |Error error->set_root_state(fun state->{state with graph_picker_open=true;
                    local_copy_message=Some (Error (coordinated_error_message error))})
                |Ok()->
                  let current= !state_ref in
                  if current.resident_replacement<>Some replacement then Effect.ignore else
                  let kept=Option.fold ~none:[] ~some:(fun(m:Graph_service.snapshot)->
                    List.filter((<>)old_graph)m.resident_graphs)current.manager in
                  if List.length kept>=3 && not(List.mem graph_id kept) then
                    set_root_state(fun state->{state with local_copy_message=None;resident_replacement=None})
                  else
                    let rec insert index = function
                      |rest when index=0->graph_id::rest
                      |[]->[graph_id]
                      |head::rest->head::insert(index-1)rest in
                    let ids=if List.mem graph_id kept then kept else insert index kept in
                    Effect.bind(set_root_state(fun state->{state with resident_replacement=None;
                      startup_presentation=step_startup_presentation state.startup_presentation Begin_operation;
                      graph_picker_open=false;local_copy_message=None})) ~f:(fun()->
                      Effect.bind(send_manager(Graph_service.Configure_resident_graphs ids))
                        ~f:(fun()->send_manager(Graph_service.Focus_resident_graph graph_id))))))
       |_->Effect.ignore)
    | Select_graph value when residency_navigation_blocked() ->
      Effect.of_thunk(fun()->pending_resident_selection:=
        Some((startup_scope !state_ref).account_generation,value))
    | Select_graph value ->
      (match Logseq_db_types.Graph_types.Uuid.of_string value with
       | Error _->Effect.ignore
       | Ok graph_id ->
         let ids=Option.fold ~none:[] ~some:(fun (m:Graph_service.snapshot)->
           if m.resident_graphs=[] then Option.to_list m.selected_graph else m.resident_graphs) snapshot.manager in
         let retry_local=Option.fold ~none:false ~some:(fun (m:Graph_service.snapshot)->
           m.selected_graph=Some graph_id &&
           Option.fold ~none:false ~some:(fun (error:Journal_startup.startup_error)->
             error.recovery=Some Journal_startup.Retry_graph_open)
             (Journal_startup.derive ~snapshot:m ~graph:snapshot.graph_state).error) snapshot.manager in
         if retry_local then
           Effect.bind (update (fun state->{state with startup_presentation=step_startup_presentation state.startup_presentation Begin_operation;
           graph_picker_open=false;resident_replacement=None;
             local_copy_check=None;local_copy_message=None;modal=No_modal}))
             ~f:(fun ()->send_manager (Graph_service.Select_graph graph_id))
         else if not (List.mem graph_id ids) && List.length ids>=3 then
           update (fun state->{state with resident_replacement=Some value})
         else Effect.bind (update (fun state->{state with startup_presentation=step_startup_presentation state.startup_presentation Begin_operation;
           graph_picker_open=false;resident_replacement=None;
           local_copy_check=None;local_copy_message=None;modal=No_modal})) ~f:(fun ()->
             let configured=if List.mem graph_id ids then ids else ids @ [graph_id] in
             Effect.bind (send_manager (Graph_service.Configure_resident_graphs configured))
               ~f:(fun ()->send_manager (Graph_service.Focus_resident_graph graph_id))))
    | Refresh_catalog ->
      Effect.bind (update (fun state -> { state with local_copy_message = None }))
        ~f:(fun () ->
          let already_online=Option.fold ~none:false ~some:(fun m -> m.Graph_service.startup.network_phase<>Local_only) snapshot.manager in
          Effect.bind (send_manager (Graph_service.Refresh_catalog (startup_scope snapshot))) ~f:(fun () ->
            if already_online then platform_request (Journal_platform.scoped_online_requested_request (startup_scope snapshot)) ~f:(fun _->Effect.ignore) else Effect.ignore))
    | Begin_online_recovery ->
      (match timeline_scope snapshot with None->Effect.ignore | Some scope ->
        let already_online=Option.fold ~none:false ~some:(fun m -> m.Graph_service.startup.network_phase<>Local_only) snapshot.manager in
        Effect.bind (send_manager (Graph_service.Begin_online_recovery scope)) ~f:(fun () ->
          if already_online then platform_request (Journal_platform.scoped_online_requested_request (startup_scope snapshot)) ~f:(fun _->Effect.ignore) else Effect.ignore))
    | Open_capture
      when snapshot.write_enabled
           && snapshot.pending_delete = None
           && snapshot.pending_status = None ->
      set_state_and_effect (fun state -> load_capture_bots (step_root state Capture_opened))
    | Close_composer -> update (fun state -> step_root state Capture_closed)
    | Capture_reuse_draft ->
      update (fun state -> step_root state Capture_reused)
    | Reload_capture_bots when snapshot.modal = Capture_sheet && snapshot.write_enabled ->
      set_state_and_effect load_capture_bots
    | Open_capture_bots when snapshot.modal = Capture_sheet ->
      update (fun state ->
        match state.modal, state.direct_capture, state.capture_bot_menu with
        | Capture_sheet, Some _, Some { choices = Some (Ok pages); _ }
          when Rrbvec.length pages > Journal_composer_view.bot_page_size ->
          { state with modal = Capture_bots_sheet 0 }
        | _ -> state)
    | Close_capture_bots ->
      update (fun state ->
        match state.modal with
        | Capture_bots_sheet _ ->
          { state with
            modal =
              (match state.direct_capture with
               | Some _ -> Capture_sheet
               | None -> No_modal)
          }
        | _ -> state)
    | Capture_bots_page page ->
      update (fun state ->
        match state.modal, state.capture_bot_menu with
        | Capture_bots_sheet _, Some { choices = Some (Ok pages); _ }
          when Rrbvec.length pages > Journal_composer_view.bot_page_size ->
          { state with
            modal = Capture_bots_sheet (Journal_composer_view.clamp_bot_page pages page)
          }
        | _ -> state)
    | Pick_capture_bot page
      when snapshot.write_enabled
           && (match snapshot.modal with
               | Capture_sheet | Capture_bots_sheet _ -> true
               | _ -> false) ->
      update (fun state ->
        match state.direct_capture with
        | Some capture ->
          let accepted, canonical =
            match state.modal, state.capture_bot_menu with
            | Capture_sheet, _ ->
              let bots =
                Option.bind state.capture_bot_menu (fun menu -> menu.choices)
              in
              (match Journal_composer_view.resolve_bot_choice ~bots page with
               | Some canonical -> true, canonical
               | None -> false, None)
            | Capture_bots_sheet sheet_page, Some { choices = Some (Ok pages); _ }
              when Rrbvec.length pages > Journal_composer_view.bot_page_size ->
              let visible =
                Journal_composer_view.bot_page_options pages ~page:sheet_page
              in
              (match page with
               | None -> true, None
               | Some selected ->
                 (match
                    List.find_opt
                      (fun (candidate : Journal_composer_view.bot_page) ->
                         candidate.uuid = selected.uuid)
                      visible
                  with
                  | Some canonical -> true, Some canonical
                  | None -> false, None))
            | _ -> false, None
          in
          if not accepted
          then state
          else (
            match state.modal with
            | Capture_bots_sheet _ ->
              if
                Journal_capture.phase capture = Saving
                || Journal_capture.retry_identity_locked capture
              then state
              else
                { state with
                  direct_capture = Some (Journal_capture.select_bot capture canonical)
                ; modal = Capture_sheet
                }
            | _ ->
              let next = Journal_capture.select_bot capture canonical in
              if next == capture then state else { state with direct_capture = Some next })
        | _ -> state)
    | Capture_attach value ->
      update (fun state ->
        match current_composer_owner state with
        | Some owner
          when state.write_enabled
               && Option.is_none state.pending_delete
               && Option.is_none state.pending_status
               && (not (composer_saving state owner))
               && Option.fold
                    ~none:false
                    ~some:Journal_capture.can_attach
                    (composer_capture state owner) ->
          step_root state (Capture_picker_requested value)
        | _ -> state)
    | Capture_edit_attachment token ->
      update (fun state ->
        match capture_edit_target state token with
        | Some _ -> step_root state (Capture_attachment_edit token)
        | None -> state)
    | Capture_asset value ->
      (match value with
       | Journal_asset_import.Dismissed -> Effect.ignore
       | Journal_asset_import.Picker_dismissed request_id ->
         update (fun state ->
           if request_id = Some state.capture_pick_request
           then { state with capture_picker_armed = false }
           else state)
       | Journal_asset_import.Unavailable message ->
         update (fun state ->
           if not state.capture_picker_armed then state
           else set_composer_error
             (report_ui_error {state with capture_picker_armed=false}
                ~operation:"selectAttachment" ~phase:"native")
             (picker_owner state)
             (Some (Local_capture_failure message)))
       | Journal_asset_import.Removed token ->
         set_state_and_effect (fun state ->
           with_cleanup (fun ~discard ->
             match current_composer_owner state with
             | Some owner when not (composer_saving state owner) ->
               map_composer_capture state owner ~f:(fun capture ->
                 if Journal_capture.retry_identity_locked capture then capture else (
                   List.iter
                     (fun staged ->
                        if String.equal (Journal_asset_import.staged_token staged) token
                        then discard staged)
                     (Journal_capture.pending_attachments capture);
                   (Journal_capture.step capture (Remove_attachment token)).next))
             | _ -> state)
           |> defer_root_cleanup)
       | Journal_asset_import.Picked_batch (items, request_id, error) ->
         set_state_and_effect (root_event (Capture_assets_picked (items, request_id, error)))
       | Journal_asset_import.Picked (staged, request_id) ->
         set_state_and_effect (root_event (Capture_asset_picked (staged, request_id)))
       | Journal_asset_import.Edited { token; staged; request_id } ->
         set_state_and_effect
           (fun state ->
              root_event
                (Capture_attachment_edited { request_id; token; staged })
                state)
       | Journal_asset_import.Edit_dismissed request_id ->
         update (fun state ->
           step_root state (Capture_attachment_edit_closed request_id)))
    | (Capture_task_on | Capture_task_off) as action ->
      update (fun state ->
        step_root state (Capture_task_intent (action = Capture_task_on)))
    | Open_append
      when snapshot.write_enabled
           && snapshot.pending_delete = None
           && snapshot.pending_status = None ->
      update (fun state ->
        match Journal_routes.detail state.routes with
        | None -> state
        | Some detail ->
          let detail =
            if Journal_detail.child_capture detail = None
            then (Journal_detail.step detail (Edit_child_source "")).next
            else detail
          in
          { state with
            modal = Append_sheet
          ; routes = update_route_detail state.routes detail
          })
    | Close_status ->
      update (fun state ->
        match state.modal with
        | Status_sheet "capture-draft" -> { state with modal = Capture_sheet }
        | Status_sheet "append-draft" -> { state with modal = Append_sheet }
        | Status_sheet _ -> { state with modal = No_modal }
        | _ -> state)
    | Open_filters ->
      let owner = current_owner () in
      set_state_and_effect (fun state ->
        if state.modal <> No_modal || not state.graph_ready || Journal_routes.destination state.routes <> Journals
        then state, Effect.ignore else
        let closed = (Timeline_filter.step state.filters Cancel).next in
        let filters = (Timeline_filter.step closed Open_sheet).next in
        incr filter_sheet_epoch;
        let sheet_epoch = !filter_sheet_epoch in
        let selected = Timeline_filter.tags (Timeline_filter.applied filters) in
        let labels = List.filter (fun (id, _) -> List.mem id selected) state.filter_tag_picker.labels in
        let picker = { sheet_epoch; search_epoch = 0; prefix = ""; labels; page = Tag_loading } in
        { state with modal = Filters_sheet; filter_tag_picker = picker; filters; filter_error = None },
        Effect.many [ search_filter_tags ~owner picker ~after:None ~debounce:false
                    ; resolve_filter_tag_labels ~owner ~sheet_epoch selected ])
    | Edit_filters edit ->
      update (fun state ->
        if state.modal = Filters_sheet then
          { state with filters = (Timeline_filter.step state.filters (Edit edit)).next; filter_error = None }
        else state)
    | (Edit_filter_tag_text _ | More_filter_tags | Retry_filter_tags) as action ->
      let owner = current_owner () in
      set_state_and_effect (fun state ->
        let picker = state.filter_tag_picker in
        let request = match action, picker.page with
          | Edit_filter_tag_text prefix, _ when prefix <> picker.prefix -> Some (prefix, None, true)
          | More_filter_tags, Tag_results { next = Some after; _ } -> Some (picker.prefix, Some after, false)
          | Retry_filter_tags, Tag_failed _ -> Some (picker.prefix, None, false)
          | _ -> None in
        match state.modal, request with
        | Filters_sheet, Some (prefix, after, debounce) ->
          let picker = { picker with prefix; search_epoch = picker.search_epoch + 1; page = Tag_loading } in
          { state with filter_tag_picker = picker }, search_filter_tags ~owner picker ~after ~debounce
        | _ -> state, Effect.ignore)
    | Pick_filter_tag tag ->
      update (fun state ->
        match state.modal, Timeline_filter.sheet state.filters, state.filter_tag_picker.page with
        | Filters_sheet, Some draft, Tag_results { items; _ }
          when List.mem tag items && not (List.mem tag.uuid (Timeline_filter.draft_tags draft)) ->
          let picker = state.filter_tag_picker in
          let labels = (tag.uuid, tag.title) :: List.remove_assoc tag.uuid picker.labels in
          { state with filter_tag_picker = { picker with labels };
            filters = (Timeline_filter.step state.filters (Edit (Toggle_tag tag.uuid))).next }
        | _ -> state)
    | Close_filters sheet_epoch ->
      update (fun state ->
        if state.modal = Filters_sheet && state.filter_tag_picker.sheet_epoch = sheet_epoch
        then cancel_filters state
        else state)
    | Reset_filter_error epoch ->
      update (fun state ->
        if state.modal = Filters_sheet && state.filter_tag_picker.sheet_epoch = epoch
        then { state with filter_error = None } else state)
    | Submit_filters (epoch, command) ->
      update (fun state ->
        let open Timeline_filter in
        let valid_owner = match command with
          | Apply | Save_as _ | Delete _ -> state.modal = Filters_sheet && state.filter_tag_picker.sheet_epoch = epoch
          | Select _ | Clear -> state.modal = No_modal && state.graph_state.generation = epoch
              && Journal_routes.destination state.routes = Journals in
        if not valid_owner || not state.graph_ready || not state.filters_restored then state else
        let report message =
          if state.modal = Filters_sheet then
            { state with filter_error = Some message }
          else show_sync_error state (Non_worker_sync_failure message) in
        match state.graph_state.graph_id, state.calendar, step state.filters (Submit command) with
        | Some graph_id, Some calendar, { next = filters; effects = [Submitted (Ok replacement)] } ->
          let today = Journal_calendar.local_day calendar in
          (match Journal_filter_date.resolve_days (time (applied filters)) ~today with
           | exception Invalid_argument reason -> report reason
           | _ ->
             if not (Option.fold ~none:true ~some:(save_filters graph_id) replacement)
             then report "Could not update saved Timeline filters. Restart the app to reload saved filters. If you have filters saved for 64 graphs, remove filters from another graph before adding more."
             else
               let modal = match command with Delete _ -> Filters_sheet | _ -> No_modal in
               let next = { state with modal; filters; filter_error = None } in
               if applied filters = applied state.filters then next else
               { next with feed_loaded = false; feed_refresh = None
               ; timeline = reset_timeline state.timeline ~today
               ; timeline_structure_revision = state.timeline_structure_revision + 1
               ; presented_feed_context = None })
        | _, _, { effects = [Submitted (Error error)]; _ } ->
          report (match error with
            | Invalid_time Invalid_count -> "Enter a valid positive count."
            | Invalid_preferences Empty_name -> "Enter a filter name."
            | Invalid_preferences Duplicate_name -> "A filter with this name already exists."
            | Invalid_preferences Name_too_long -> "Use a shorter, valid filter name."
            | Invalid_preferences Too_many_filters -> "You can save up to five filters per graph."
            | Invalid_preferences Too_many_selections -> "Select at most 100 tags and 100 statuses."
            | Invalid_preferences Unknown_selection | Unknown_name -> "This saved filter is unavailable."
            | No_open_sheet -> "The filter sheet is no longer open.")
        | _ -> state)
    | Open_diagnostics ->
      set_state_and_effect (fun state ->
        let graph : Admission_refresh.graph_status =
          { graph_generation = state.graph_state.generation
          ; graph_open = (state.graph_state.phase = Graph_open)
          }
        in
        let transition =
          Admission_refresh.step state.admission_refresh
            (if state.modal = Diagnostics then Refresh_requested graph else Opened graph)
        in
        ( { state with modal = Diagnostics; admission_refresh = transition.next }
        , run_admission_effects set_state_and_effect transition.effects ))
    | Load_logs query ->
      set_root_state_and_effect (fun state ->
        match state.modal with
        | Diagnostics | Logs _ ->
          let request = state.next_request_generation in
          let read () =
            Diagnostic_log.load diagnostic_log query (fun result ->
              Journal_pump.enqueue pump (fun () ->
                Effect.run (set_root_state (fun current ->
                  if current.modal = Loading_logs request
                  then { current with modal = Logs result }
                  else current))))
          in
          { state with modal = Loading_logs request; next_request_generation = Int64.succ request },
          Effect.of_thunk read
        | _ -> state, Effect.ignore)
    | Back_to_diagnostics ->
      set_root_state (fun state ->
        match state.modal with
        | Loading_logs _ | Logs _ -> { state with modal = Diagnostics }
        | _ -> state)
    | Close_diagnostics ->
      update (fun state ->
        { state with
          modal = No_modal
        ; admission_refresh = (Admission_refresh.step state.admission_refresh Closed).next
        })
    | Open_error_info ->
      update (fun state ->
        if
          state.worker_errors = []
          && Option.is_none
               (Option.bind state.manager (fun manager -> manager.last_error))
          && Option.is_none (operation_failure state.timeline_notice)
        then state
        else { state with modal = Error_info })
    | Dismiss_operation_error ->
      update (fun state -> explicit_finish_cleanup (with_cleanup (fun ~discard ->
        match state.timeline_notice with
        | Some (Delete_failed _ | Delete_changed _ | Status_failed _ | Copy_failed _ | Import_failed _) ->
          discard_import_batches ~discard state.failed_capture_imports;
          { state with timeline_notice = None; failed_capture_imports = [] }
        | None | Some(Status_pending _|Delete_pending _) -> state)))
    | Close_error_info -> update (fun state -> { state with modal = No_modal })
    | Switch_graph ->
      cancel_copy ();
      update (fun state -> { state with graph_picker_open = true; modal = No_modal })
    | Graph_picker_visible (first, last) ->
      Effect.bind
        (Effect.of_thunk (fun () ->
          let state = !state_ref in
          Option.iter (fun (manager : Graph_service.snapshot) ->
            visible_copy_range := Some (manager.startup.account_generation, first, last);
            queue_visible_copies state) (visible_copy_owner state)))
        ~f:drain_visible_copies
    | Close_graph_picker ->
      pending_resident_selection:=None;
      cancel_local_copy_checks ();
      let cancel_removal = cancel_pending_copy_removal () in
      update (fun state -> { (cancel_removal state) with graph_picker_open = false; modal = No_modal
        ; local_copy_check = None; local_copy_message = None })
    | Request_graph_local_cache_reset value ->
      set_state_and_effect (fun state ->
        match state.manager, Logseq_db_types.Graph_types.Uuid.of_string value with
        | Some manager, Ok graph_id
          when manager.startup.authenticated
            && manager.selected_graph <> Some graph_id
            && state.local_copy_check = None && state.local_copy_deleting = None
            && List.exists (fun (graph : Graph_service.graph) -> graph.graph_id = graph_id) manager.catalog ->
          let request : Graph_service.local_copy_request =
            { graph_id; account_generation = manager.startup.account_generation }
          in
          ( { state with local_copy_check = Some request; local_copy_message = None }
          , local_copy_request request )
        | _ -> state, Effect.ignore)
    | Sign_out ->
      pending_resident_selection:=None;
      let cancel_removal = cancel_pending_copy_removal () in
      ignore (step_account_lifecycle Invalidate);
      Effect.bind (set_root_state cancel_removal) ~f:(fun () ->
      begin_host_change Wc.Account_will_change ~f:(function
        |Error error->set_root_state(fun state->{state with local_copy_message=Some (Error (coordinated_error_message error))})
        |Ok()->
          coordination_sdk_seen:=true;coordination_account:=Some None;
          pending_startup_commands:=[];Hashtbl.clear pending_scope_refreshes;
          cancel_copy();retire_graph_scope();started_graph_generation:=None;
          sign_out_in_flight:=true;
          Effect.bind(set_root_state_and_effect(fun state->
            let state, after_install = root_event Account_cleared state in
            {state with startup_presentation=step_startup_presentation state.startup_presentation Signed_out},
            after_install))
            ~f:(fun()->Effect.bind(send_manager(Graph_service.Reconcile_authenticated_user{user_id=None}))
              ~f:(fun()->shutdown_coordination();Effect.ignore))))
    | Submit_e2ee_password (challenge, editor) ->
      set_state_and_effect (fun state ->
        if not (ID.Text_input.Session_id.equal editor (Journal_capture.session_id state.e2ee_password))
        then state, Effect.ignore
        else
          let password = Journal_capture.source state.e2ee_password in
          let submission =
            Unlock_presentation.step state.unlock (Password_submitted (challenge, password)) in
          let interpret = function
            | Unlock_presentation.Send_password (challenge, password) ->
              Effect.of_thunk (fun () ->
                unlock_log "phase=submit pending=true challenge_advertised=%b failure=%s"
                  (Option.exists
                     (fun manager -> manager.Graph_service.startup.awaiting_e2ee_password)
                     state.manager)
                  (unlock_failure
                     (Option.bind state.manager (fun manager -> manager.Graph_service.startup.failure)));
                Effect.run (send_manager (Graph_service.Submit_e2ee_password (challenge, password))))
          in
          match submission.effects with
          | [] -> state, Effect.ignore
          | effects ->
            ( { state with
                unlock = submission.next
              ; e2ee_password =
                  Journal_capture.initial { session_number = state.next_local_sequence; source = "" }
                  |> Result.get_ok
              ; next_local_sequence = Int64.succ state.next_local_sequence
              }
            , Effect.many (List.map interpret effects) ))
    | Request_local_cache_reset ->
      update (fun state -> { state with graph_picker_open = true; modal = No_modal })
    | Timeline_retry value ->
      (match int_of_string_opt value with
       | None -> Effect.ignore
       | Some day ->
         update (fun state ->
           { state with timeline = advance_timeline state.timeline (Retry_day { day }) }))
    | Detail_open value -> open_block ~cancel_scroll:true value
    | Detail_open_code value ->
      (match Journal_routes.detail snapshot.routes with
       | Some detail ->
         (match Journal_detail.find_block detail ~block_id:value with
          | Some block -> open_code_block block
          | None -> Effect.ignore)
       | None -> Effect.ignore)
    | Detail_visible_range (first, last) ->
      detail_event (Observe_visible_range (first, last))
    | Detail_bottom_changed value -> detail_event (Observe_bottom value)
    | Detail_jump_bottom -> detail_event Request_bottom
    | Detail_more value -> detail_event (Load_more value)
    | Detail_toggle_bot_reply value -> detail_event (Toggle_bot_reply value)
    | Detail_task_intent value -> update_draft ~toggle:true value
    | Detail_retry ->
      set_state_and_effect (fun state ->
        if not (is_current_detail state) || Option.is_some (Journal_routes.detail state.routes)
        then state, Effect.ignore
        else
          let entry_id = Journal_routes.active_entry_id state.routes in
          let generation = state.next_request_generation in
          let { Journal_routes.next = routes; effects } =
            Journal_routes.step state.routes
              (Retry_detail { entry_id; request_generation = generation })
          in
          if effects = []
          then state, Effect.ignore
          else
            ( { state with routes; next_request_generation = Int64.succ generation }
            , send_route_requests effects ))
    | Detail_retry_child revision ->
      with_live_detail_save revision (fun state entry_id detail ->
         let detail, retry = Journal_detail.retry_attempt detail in
         match retry with
         | Some (Journal_detail.Retry_request request) ->
           ( { state with
               routes = update_route_detail ~entry_id state.routes detail
             ; next_local_sequence = Int64.succ state.next_local_sequence
             }
           , send request )
         | Some (Journal_detail.Retry_import import) ->
           let staged =
             Option.map Journal_capture.pending_attachments
               (Journal_detail.child_capture detail)
             |> Option.value ~default:[]
           in
           (match staged with
            | staged :: _ ->
              let owner =
                Some (entry_id, Journal_routes.detail_request_generation state.routes)
              in
              ( { state with
                  routes = update_route_detail ~entry_id state.routes detail
                ; capture_error = None
                ; capture_error_owner = None
                }
              , retry_or_send_asset_import ~owner
                  ~generation:state.graph_state.generation ~staged import )
            | [] -> state, Effect.ignore)
         | None -> state, Effect.ignore)
    | Detail_reuse_draft revision ->
      with_live_detail_save revision (fun state entry_id detail ->
         if not (Journal_detail.can_reuse_child_draft detail) then state, Effect.ignore
         else
           let detail =
             (Journal_detail.step detail Journal_detail.Reuse_child_draft).next
           in
           let owner =
             Detail_composer
               (entry_id, Journal_routes.detail_request_generation state.routes)
           in
           ( set_composer_error
               { state with routes = update_route_detail ~entry_id state.routes detail }
               owner
               None
           , Effect.ignore ))
    | Detail_submit revision ->
      with_live_detail_save revision (fun state entry_id detail ->
        match state.calendar, Journal_detail.child_capture detail with
        | Some _, Some capture ->
          let owner = Detail_composer (entry_id, Journal_routes.detail_request_generation state.routes) in
          let fail message =
            set_composer_error state owner (Some (Local_capture_failure message)), Effect.ignore
          in
          (match asset_preflight_error capture with
           | Some message -> fail message
           | None ->
          let source = Journal_capture.source capture in
          let detail = (Journal_detail.step detail (Edit_child_source source)).next in
          let number = state.next_local_sequence in
          let install detail =
            { state with routes = update_route_detail ~entry_id state.routes detail }
          in
          let send_admitted state request =
            ( { state with
                capture_error = None
              ; capture_error_owner = None
              ; next_local_sequence = Int64.succ number
              }
            , send request )
          in
          (match Journal_detail.retry_attempt detail with
           | detail, Some (Journal_detail.Retry_request request) ->
             send_admitted (install detail) request
           | detail, Some (Journal_detail.Retry_import import) ->
             (match
                Option.map Journal_capture.pending_attachments
                  (Journal_detail.child_capture detail)
                |> Option.value ~default:[]
              with
              | staged :: _ ->
                let owner_key =
                  Some (entry_id, Journal_routes.detail_request_generation state.routes)
                in
                ( { (install detail) with
                    capture_error = None
                  ; capture_error_owner = None
                  }
                , retry_or_send_asset_import ~owner:owner_key
                    ~generation:state.graph_state.generation ~staged import )
              | [] -> install detail, Effect.ignore)
           | detail, None ->
             (match Journal_detail.asset_import detail with
              | Some _ when Journal_detail.mode detail = Journal_detail.Saving_child ->
                state, Effect.ignore
              | _ ->
                (match Journal_calendar.Sampler.sample calendar_sampler with
                 | Error error -> fail (Journal_calendar.error_message error)
                 | Ok calendar ->
                   let creation_time = Journal_time.of_calendar calendar |> Result.get_ok in
                   if Journal_capture.asset_only capture then
                     let detail, _, _ =
                       Journal_detail.admit_asset_child detail
                     in
                     (match
                        ( Journal_detail.asset_import detail
                        , Option.map Journal_capture.pending_attachments
                            (Journal_detail.child_capture detail)
                          |> Option.value ~default:[] )
                      with
                      | Some import, staged :: _ ->
                        let owner_key =
                          Some (entry_id, Journal_routes.detail_request_generation state.routes)
                        in
                        ( { (install detail) with
                            calendar = Some calendar
                          ; capture_error = None
                          ; capture_error_owner = None
                          ; next_local_sequence = Int64.succ number
                          }
                        , retry_or_send_asset_import ~owner:owner_key
                            ~generation:state.graph_state.generation ~staged import )
                      | _ -> install detail, Effect.ignore)
                   else
                     let admission =
                       with_block_identity
                         ~creation_time
                         ~f:(fun block_id ->
                           Journal_detail.admit_child detail
                             ~mutation_id:(fresh_identity ())
                             ~calendar_generation:(Journal_calendar.generation calendar)
                             ~block_id:(Logseq_db_types.Graph_types.Uuid.to_string block_id)
                             ~sibling_order:(sibling_order number)
                             ~creation_time)
                         ()
                     in
                     (match admission with
                      | Error message -> fail message
                      | Ok (detail, None) -> install detail, Effect.ignore
                      | Ok (detail, Some request) ->
                        send_admitted { (install detail) with calendar = Some calendar } request)))))
        | _ -> state, Effect.ignore)
    | Timeline_status value ->
      let block_id = value in
      (match
         ( snapshot.write_enabled
         , snapshot.pending_delete
         , snapshot.pending_status
         , block_in_timeline snapshot.timeline block_id )
       with
       | true, None, None, Some _ ->
         update (fun state ->
           { state with modal = Status_sheet block_id; task_status_page = 0 })
       | false, _, _, _
       | true, Some _, _, _
       | true, None, Some _, _
       | true, None, None, None -> Effect.ignore)
    | Status_catalog_retry ->
      with_request snapshot Journal_graph_request.Load_task_statuses
    | Status_catalog_page page ->
      update (fun state -> { state with task_status_page = max 0 page })
    | Status_sheet_select value ->
      let tag = value in
      let task_state = List.assoc_opt tag (status_sheet_options snapshot) in
      (match
         ( snapshot.modal
         , snapshot.write_enabled
         , snapshot.pending_delete
         , snapshot.pending_status
         , task_state )
       with
       | Status_sheet "capture-draft", true, None, None, Some task_state ->
         update (fun state ->
           { state with
             modal = Capture_sheet
           ; direct_capture =
               Option.map
                 (fun capture -> (Journal_capture.step capture (Set_task_state task_state)).next)
                 state.direct_capture
           })
       | Status_sheet "append-draft", true, None, None, Some task_state ->
         update (fun state ->
           match state.modal, Journal_routes.detail state.routes with
           | Status_sheet "append-draft", Some detail when is_current_detail state ->
             { state with
               modal = Append_sheet
             ; routes = update_route_detail
                 state.routes (Journal_detail.step detail (Set_child_task task_state)).next
             }
           | _ -> state)
       | Status_sheet block_id, true, None, None, Some task_state ->
         (match block_in_timeline snapshot.timeline block_id with
          | None -> update (fun state -> { state with modal = No_modal })
          | Some block when Journal_model.task_state block = task_state -> Effect.ignore
          | Some block ->
            let pending_status =
              { mutation_id = fresh_identity ()
              ; block_id
              ; expected_revision = Journal_model.revision block
              ; task_state
              ; settled_intent=None
              }
            in
            let request =
              Journal_graph_request.Set_task_state
                { mutation_id = pending_status.mutation_id
                ; block_id
                ; expected_revision = pending_status.expected_revision
                ; task_state
                }
            in
            with_request
              { snapshot with
                modal = No_modal
              ; pending_status = Some pending_status
              ; timeline_notice = None
              }
              request)
       | No_modal, _, _, _, _
       | Filters_sheet, _, _, _, _
       | Capture_sheet, _, _, _, _
       | Capture_bots_sheet _, _, _, _, _
       | Append_sheet, _, _, _, _
       | (Diagnostics | Loading_logs _ | Logs _), _, _, _, _
       | Error_info, _, _, _, _
       | Feature_demos, _, _, _, _
       | Cache_reset_confirmation _, _, _, _, _
       | Status_sheet _, false, _, _, _
       | Status_sheet _, true, Some _, _, _
       | Status_sheet _, true, None, Some _, _
       | Status_sheet _, true, None, None, None -> Effect.ignore)
    | Timeline_delete block_id | Detail_delete block_id ->
      cancel_copy ();
      let block =
        match Journal_routes.detail snapshot.routes with
        | Some detail -> Journal_detail.find_block detail ~block_id
        | None -> block_in_timeline snapshot.timeline block_id
      in
      (match
         snapshot.write_enabled, snapshot.pending_delete, snapshot.pending_status, block
       with
       | true, None, None, Some block ->
         let saving =
           Option.fold
             ~none:false
             ~some:(fun detail -> Journal_detail.mode detail = Saving_child)
             (Journal_routes.detail snapshot.routes)
         in
         if saving
         then Effect.ignore
         else (
           let request : Journal_graph_projection.delete_subtree =
             { mutation_id = fresh_identity ()
             ; block_id
             ; expected_revision = Journal_model.revision block
             }
           in
           with_direct_request
             { snapshot with pending_delete = Some
                 {mutation_id=request.mutation_id;block_id=request.block_id;settled_intent=None};
               timeline_notice = None }
             (Journal_graph_request.Delete_subtree request))
       | _ -> Effect.ignore)
    | Copy_block (format, block_id) ->
      let exists =
        match Journal_routes.detail snapshot.routes with
        | Some detail -> Option.is_some (Journal_detail.find_block detail ~block_id)
        | None -> Option.is_some (block_in_timeline snapshot.timeline block_id)
      in
      if exists && snapshot.graph_ready then begin_copy format block_id else Effect.ignore
    | Copy_code ->
      (match Journal_routes.code_detail snapshot.routes with
       | Some (text, _) when snapshot.graph_ready -> begin_copy_code text
       | _ -> Effect.ignore)
    | Favorite_copy (format, membership_id) when snapshot.graph_ready ->
      (match
         Rrbvec.find_opt
           (fun (item : Worker_pure_data.favorite_item) ->
              Logseq_db_types.Graph_types.Uuid.to_string item.membership_uuid
              = membership_id)
           (Journal_routes.Favorites.items snapshot.favorites)
       with
       | Some item ->
         (match (Journal_graph_projection.favorite item).target with
          | Block id -> begin_copy format id
          | Page _ -> Effect.ignore)
       | None -> Effect.ignore)
    | Timeline_open_block value -> open_block ~cancel_scroll:true value
    | Timeline_open_code value ->
      (match block_in_timeline snapshot.timeline value with
       | Some block -> open_code_block block
       | None -> Effect.ignore)
    | Favorite_open_block value -> open_favorite value
    | _ -> Effect.ignore
  in
  let ()=resume_resident_selection:=(fun()->
    if residency_navigation_blocked()then Effect.ignore else
    let pending= !pending_resident_selection in pending_resident_selection:=None;
    match pending with
    |Some(account,value)when (startup_scope !state_ref).account_generation=account
      && not !termination_in_flight && not !sign_out_in_flight
      && not (Option.exists (fun (request : Graph_service.local_copy_request) ->
        Wc.Uuid.to_string request.graph_id = value) !state_ref.local_copy_deleting) ->
      handle_dispatch(Select_graph value)
    |_->Effect.ignore)in
  let send command = Effect.run (handle_dispatch command) in
  let dispatch =
    { send
    ; native =
        Ui.Event.Handler.create ~name:"journal-dispatch" (fun payload ->
          send (Native_payload payload))
    }
  in
  let prev_detail_observation_routes=graph_ref(fun()->None) in
  let run_edge_callbacks ~visible model =
    if Option.exists(fun owner->not(runtime_owner_is_live model owner))(timeline_scope model)
    then model else (
    (if not(Option.fold ~none:false ~some:(fun previous->previous==model.routes)!prev_detail_observation_routes) then (
      prev_detail_observation_routes:=Some model.routes;
      !detail_observations_changed()));
    (let key = feed_key model in
     if not (Option.equal equal_feed_projection_context !prev_feed_key key)
     then (
       prev_feed_key := key;
       Effect.run (feed_callback key)));
    (let key = timeline_presentation_key model in
     if not (Option.equal ( = ) !prev_timeline_presentation_key key)
     then (
       prev_timeline_presentation_key := key;
       Effect.run (timeline_presentation_callback key)));
    (let key = favorites_drain_key model in
     if not (!prev_favorites_drain_key = key)
     then (
       prev_favorites_drain_key := key;
       Effect.run (favorites_drain_callback key)));
    (let key = timeline_drain_key model in
     if
       not
         (Option.equal
            (fun (left_generation, left_request) (right_generation, right_request) ->
               Int64.equal left_generation right_generation
               && left_request = right_request)
            !prev_timeline_drain_key
            key)
     then (
       prev_timeline_drain_key := key;
       Effect.run (timeline_drain_callback key)));
    (let key = startup_loading_key model in
     if visible && key <> !prev_startup_loading_key then (
       prev_startup_loading_key := key;
       Option.iter arm_startup_loading_timer key));
    (let generation, requests = detail_loading_key model in
     let previous_generation, previous_requests = !prev_detail_loading_key in
     prev_detail_loading_key := generation, requests;
     List.iter
       (fun (entry_id, request_generation) ->
          if generation <> previous_generation
             || not (List.mem (entry_id, request_generation) previous_requests)
          then arm_detail_loading_timer generation entry_id request_generation)
       requests);
    (let key = detail_drain_key model in
     if not (!prev_detail_drain_key = key)
     then (
       prev_detail_drain_key := key;
       Effect.run (detail_drain_callback key)));
    (let key = upload_context model in
     if not (!prev_upload_key = key)
     then (
       prev_upload_key := key;
       upload_callback ()));
    (let key = media_key model in
     if not (!prev_media_key = key)
     then (
       prev_media_key := key;
       media_callback ()));
    (let owners = media_presentation_scopes model in
     if !prev_media_owners <> owners
     then (
       prev_media_owners := owners;
       Journal_media_runtime.retain_owners (!media_runtime_cell) owners;
       Effect.run (flush_media set_state)));
    if !prev_detail_media_routes != model.routes
    then (
      prev_detail_media_routes := model.routes;
      let roots = media_detail_roots model in
      if !prev_detail_media_roots <> roots
      then (
        prev_detail_media_roots := roots;
        List.iter
          (fun (owner, rows) ->
             Journal_media_runtime.retain_visible_roots
               ~owner
               (!media_runtime_cell)
               (List.filter_map Fun.id rows))
          roots;
        Effect.run (flush_media set_state)));
    (let key = model.capture_imports in
     if not (Option.equal ( == ) !prev_capture_imports_key key)
     then (
       prev_capture_imports_key := key;
       Effect.run (capture_imports_callback key)));
    (let key = Option.map (fun notice -> notice.sequence) model.sync_error in
     if not (Option.equal Int64.equal !prev_sync_error_key key)
     then (
       prev_sync_error_key := key;
       match key with
       | None -> incr sync_error_timer_generation
       | Some sequence -> arm_sync_error_timer sequence));
    model)
  in
  let graph_model root (owner:Graph_service.timeline_scope) =
    let key = resident_key owner.graph_id owner.graph_generation in
    if model_key root=Some(owner_key owner) then root else
    let saved=match Graph_drafts.find_opt key root.resident_states with
      | Some saved -> saved
      | None ->
        let graph_key=Logseq_db_types.Graph_types.Uuid.to_string owner.graph_id in
        let graph_drafts=match Graph_drafts.find_opt graph_key root.graph_drafts with
          | Some draft->Graph_drafts.singleton graph_key draft
          | None->Graph_drafts.empty in
        step_root {initial_state with graph_drafts}
          (Graph_focused {generation=owner.graph_generation;graph_id=owner.graph_id}) in
    let manager=match saved.manager,root.manager with
      | Some saved,Some shared -> Some {saved with catalog=shared.catalog;resident_graphs=shared.resident_graphs;resident_scopes=shared.resident_scopes;
          startup={saved.startup with authenticated=shared.startup.authenticated;account_generation=shared.startup.account_generation}}
      | None,Some shared -> Some {shared with selected_graph=Some owner.graph_id;
          startup={shared.startup with graph_generation=owner.graph_generation;presentation_generation=owner.startup.presentation_generation}}
      | saved,None -> saved in
    {saved with resident_states=Graph_drafts.empty;manager;account_user_id=root.account_user_id;
      graph_catalog=root.graph_catalog;
      local_copies=root.local_copies;local_copy_check=root.local_copy_check;
      local_copy_deleting=root.local_copy_deleting;local_copy_message=root.local_copy_message;
      calendar=root.calendar;environment=root.environment} in
  let before_transition_effect = ref (fun (_ : state) (_ : state) -> Ok ()) in
  let process_transition ~visible model transition =
    Option.iter activate_runtime (timeline_scope model);
    let before = model in
    let model,eff=transition model in
    let switched = visible &&
      (before.graph_state.graph_id <> model.graph_state.graph_id
       || before.graph_state.generation <> model.graph_state.generation) in
    let model = restore_filters ~switched model in
    match !before_transition_effect before model with
    | Error cause ->
      let message = "Nothing was submitted. " ^ cause in
      let state = report_ui_error before ~operation:"saveDraft" ~phase:"localStorage" ~message in
      show_sync_error state (Non_worker_sync_failure message)
    | Ok () ->
    Option.iter activate_runtime (timeline_scope model);
    let retirement = if model_key before = model_key model
      && before.graph_state.graph_id = model.graph_state.graph_id
      && before.graph_state.generation = model.graph_state.generation
      && Option.exists (fun (owner:Graph_service.timeline_scope) ->
        before.graph_state.graph_id = Some owner.graph_id
        && before.graph_state.generation = owner.graph_generation) (timeline_scope before) then
      Journal_graph_runtime.retire_timeline (!graph_runtime_cell)
        ~before:before.timeline ~after:model.timeline
      else Journal_graph_runtime.{requests=[];responses=[]} in
    let eff = if retirement.requests=[] && retirement.responses=[] then eff else Effect.many
      [ Effect.of_thunk (fun () ->
          let delivery = deliver_output retirement in
          if delivery.responses<>[] then
            Effect.run (apply_graph_responses set_state_and_effect delivery.responses))
      ; eff ] in
    let previous= !processing_owner in
    processing_owner:=timeline_scope model;
    if visible then (
      visible_owner:=timeline_scope model;
      if model.graph_preview=None then preview_owner:=None);
    let model=track_capture_session model in
    state_ref:=model;
    Option.iter (fun calendar->Journal_graph_runtime.set_calendar (!graph_runtime_cell) calendar) model.calendar;
    Effect.run eff;
    state_ref:=model;
    if switched && model.graph_state.phase = Graph_open
       && Option.is_some !started_graph_generation
    then (
      refresh_assets ~graph_generation:model.graph_state.generation model.calendar;
      Effect.run (flush_media set_state));
    if visible then Option.iter (fun owner ->
      let key=owner_key owner in
      match Hashtbl.find_opt pending_change_notices key with
      | None->() | Some(notice,build)->Hashtbl.remove pending_change_notices key;Effect.run(build notice)) (timeline_scope model);
    let model=sync_startup_presentation model |> run_edge_callbacks ~visible |> prune_resident_models in
    let model=if visible then prepare_presentation model else model in
    if visible then sync_unread model;
    state_ref:=model;save_runtime ();processing_owner:=previous;
    if visible then (retire_absent_runtimes model;drain_retired_runtimes ();
      Journal_pump.enqueue pump(fun()-> !account_lifecycle_changed()));model in
  let record_changes before after =
    let record graph_id = Diagnostic_log.record ?graph_id diagnostic_log in
    let before =
      match after.graph_state.graph_id with
      | Some id when before.graph_state.graph_id <> Some id
                     || before.graph_state.generation <> after.graph_state.generation ->
        Graph_drafts.find_opt (resident_key id after.graph_state.generation) before.resident_states
        |> Option.value ~default:before
      | _ -> before
    in
    if before.graph_state.phase <> after.graph_state.phase
       || before.graph_state.generation <> after.graph_state.generation
    then (
      let graph_id =
        match after.graph_state.graph_id, after.graph_state.phase with
        | None, Graph_closed -> before.graph_state.graph_id
        | id, _ -> id
      in
      record graph_id (Graph after.graph_state.phase));
    if before.manager != after.manager || before.graph_state != after.graph_state then (
      let graph_id = current_graph_generation after in
      let startup_phase state =
        Option.map
          (fun snapshot -> (Journal_startup.derive ~snapshot ~graph:state.graph_state).phase)
          state.manager
      in
      let sync_phase state =
        Option.map (fun (snapshot : Graph_service.snapshot) -> snapshot.sync_phase) state.manager
      in
      let sync = sync_phase after in
      let startup = startup_phase after in
      if sync_phase before <> sync then
        Option.iter (fun phase ->
          let owner =
            match graph_id, phase with
            | None, Graph_service.Offline -> current_graph_generation before
            | _ -> graph_id
          in
          record owner (Sync phase)) sync;
      if startup_phase before <> startup then
        Option.iter (fun phase ->
          let owner =
            match phase with
            | Journal_startup.Deleting_local | Failed when local_deletion_active after ->
              Option.map (fun (request : Graph_service.local_copy_request) -> request.graph_id)
                after.local_copy_deleting
            | _ -> graph_id
          in
          record owner (Startup phase)) startup);
    if before.next_worker_error_sequence < after.next_worker_error_sequence then
      List.iter (fun (entry : worker_error_occurrence) ->
        if entry.sequence >= before.next_worker_error_sequence then
          let module Error = Logseq_db_worker.Error in
          record entry.graph_id
            (Worker_error ((Error.trace entry.error).origin.component, Error.code entry.error)))
        after.worker_errors
  in
  let update model = function
    | Graph_update (owner,_) when not(runtime_owner_is_live model owner) -> model
    | Graph_update (owner,transition) ->
      let visible=model_key model=Some(owner_key owner) in
      let key_owner=resident_key owner.graph_id owner.graph_generation in
      let model=if visible then model
        else retire_resident_graph_drafts model owner.graph_id key_owner in
      let working=graph_model model owner in
      let next=process_transition ~visible working transition in
      if not visible then record_changes working next;
      let model=if visible then next
        else let key = resident_key owner.graph_id owner.graph_generation in
          {model with resident_states=Graph_drafts.add key {next with resident_states=Graph_drafts.empty;graph_drafts=Graph_drafts.empty} model.resident_states;
            graph_drafts=Graph_drafts.remove (Logseq_db_types.Graph_types.Uuid.to_string owner.graph_id) model.graph_drafts;
            graph_preview_revision=(if model.graph_preview=Some(Logseq_db_types.Graph_types.Uuid.to_string owner.graph_id)
              then model.graph_preview_revision+1 else model.graph_preview_revision)} in
      Option.iter activate_runtime (timeline_scope model);state_ref:=model;model
    | Update transition -> process_transition ~visible:true model transition
    | Platform_response (tag, result) ->
      let current = Journal_platform_requests.resolve platform_requests ~response_tag:tag result in
      (match result with
       | Error "native.platform.cancelled" when current -> model
       | Error reason when current -> report_ui_error model ~operation:"platformRequest" ~phase:"native"
           ~message:(Journal_bridge.platform_failure_message reason)
       | Ok _ | Error _ -> model)
    | Environment_changed snapshot ->
      prepare_presentation (sync_startup_presentation { model with environment = snapshot })
  in
  let module Draft_store = Journal_platform.Draft_store in
  let draft_store : (Journal_platform.local_account_binding * Draft_store.t) option ref = ref None in
  let draft_account : (string * Journal_platform.local_account_binding) option ref = ref None in
  let draft_writer : Draft_store.Writer.t option ref = ref None in
  let draft_epoch = ref 0 in
  let last_draft_state : state option ref = ref None in
  let draft_storage_blocked = ref false in
  let draft_storage_error = ref None in
  let draft_failure state cause =
    if !draft_storage_error=Some cause then state else (
      draft_storage_error:=Some cause;
      report_ui_error state ~operation:"recoverDraft" ~phase:"localStorage"
        ~message:("Restart recovery is unavailable. " ^ cause)) in
  let restore_restart_drafts state drafts =
    let grouped=List.fold_left(fun grouped (draft:Draft_store.draft)->
      let capture,append=Option.value(Graph_drafts.find_opt draft.graph grouped) ~default:(None,[]) in
      let value=match draft.parent with None->Some draft.capture,append
        |Some parent->capture,(parent,draft.capture)::append in
      Graph_drafts.add draft.graph value grouped)Graph_drafts.empty drafts in
    let recovered=Graph_drafts.map(fun(capture_draft,append)->
      {capture_draft;append_drafts=Journal_routes.recover_captures append})grouped in
    let prior=state.graph_drafts in
    let graph_drafts=Graph_drafts.union(fun _ existing _->Some existing)prior recovered in
    let state={state with graph_drafts} in
    let state=match state.graph_state.graph_id with
      |None->state
      |Some graph_id->
        let key=Logseq_db_types.Graph_types.Uuid.to_string graph_id in
        match Graph_drafts.find_opt key state.graph_drafts with
        |None->state
        |Some recovered->
          {state with draft_graph=Some graph_id;
            direct_capture=(match state.direct_capture with Some _ as existing->existing|None->recovered.capture_draft);
            routes=route_state state.routes (Restore_drafts recovered.append_drafts);
            graph_drafts=Graph_drafts.remove key state.graph_drafts} in
    let resident_states,graph_drafts=
      Graph_drafts.fold(fun resident_key resident (resident_states,graph_drafts)->
        match resident.draft_graph with
        | None->Graph_drafts.add resident_key resident resident_states,graph_drafts
        | Some graph_id->
          let graph_key=Logseq_db_types.Graph_types.Uuid.to_string graph_id in
          match Graph_drafts.find_opt graph_key graph_drafts with
          | Some recovered when not(Graph_drafts.mem graph_key prior)->
            let resident=
              {resident with
                direct_capture=(match resident.direct_capture with Some _ as existing->existing|None->recovered.capture_draft);
                routes=route_state resident.routes (Restore_drafts recovered.append_drafts)} in
            Graph_drafts.add resident_key resident resident_states,Graph_drafts.remove graph_key graph_drafts
          | _->Graph_drafts.add resident_key resident resident_states,graph_drafts)
        state.resident_states (Graph_drafts.empty,state.graph_drafts) in
    {state with resident_states;graph_drafts} in
  let draft_snapshot state =
    let model_draft model=
      {capture_draft=model.direct_capture;
       append_drafts=Journal_routes.retain_drafts ~interrupted:false model.routes} in
    let saved=Graph_drafts.fold(fun _ resident saved->
      match resident.draft_graph with
      |None->saved
      |Some graph_id->Graph_drafts.add(Logseq_db_types.Graph_types.Uuid.to_string graph_id)(model_draft resident)saved)
      state.resident_states state.graph_drafts in
    let saved=match state.draft_graph with
      |None->saved
      |Some graph_id->Graph_drafts.add(Logseq_db_types.Graph_types.Uuid.to_string graph_id)(model_draft state)saved in
    Graph_drafts.fold(fun graph draft items->
      let items=match draft.capture_draft with None->items
        |Some capture->Draft_store.{graph;parent=None;capture}::items in
      List.fold_left(fun items (parent,capture)->Draft_store.{graph;parent=Some parent;capture}::items)
        items(Journal_routes.recovery_captures draft.append_drafts))saved []
    |> List.filter(fun(draft:Draft_store.draft)->capture_has_draft draft.capture) in
  let same_draft_state left right =
    left.graph_state.graph_id=right.graph_state.graph_id
    && left.draft_graph=right.draft_graph
    && left.direct_capture==right.direct_capture && left.routes==right.routes
    && left.graph_drafts==right.graph_drafts && left.resident_states==right.resident_states in
  let checkpoint_drafts state =
    let state=match !draft_account with
      |Some(directory,binding) when !coordination_account=Some None
          || (match !coordination_account with Some(Some user)->user<>binding.user_id|None|Some None->false)->
        incr draft_epoch;
        Option.iter(fun writer->ignore(Draft_store.Writer.close writer)) !draft_writer;
        draft_writer:=None;
        let store=Draft_store.create ~directory ~binding in
        (match Draft_store.clear store with
        |Error cause->draft_storage_blocked:=true;draft_failure state cause
        |Ok()->draft_account:=None;draft_store:=None;last_draft_state:=None;draft_storage_blocked:=false;
          draft_storage_error:=None;state)
      |None|Some _->state in
    (match !draft_account,!draft_support_directory,!coordination_account with
    |None,Some directory,Some(Some user_id)->
      draft_account:=Some(directory,{user_id;managed_sync_origin= !managed_sync_origin})
    |_->());
    let state=match !draft_store,!draft_support_directory,state.manager with
      |None,Some directory,Some manager
          when manager.startup.local_access=Local_available
            && manager.selected_graph=state.graph_state.graph_id
            && Option.is_some manager.selected_graph
            && not !draft_storage_blocked
            && not(Account_pure_lifecycle.waiting !account_lifecycle)->
        (match !coordination_account with None|Some None->state |Some(Some user_id)->
          let binding:Journal_platform.local_account_binding=
            {user_id;managed_sync_origin= !managed_sync_origin} in
          let store=Draft_store.create ~directory ~binding in
          draft_store:=Some(binding,store);
          match Draft_store.load store with
          |Error cause->draft_storage_blocked:=true;draft_failure state cause
          |Ok drafts->
            let epoch= !draft_epoch in
            let on_complete = function
              |Ok ()->()
              |Error cause->Journal_pump.enqueue pump (fun()->
                if epoch= !draft_epoch then
                  send_action(Update(fun state->draft_failure state cause,Effect.ignore))) in
            let on_cleanup_warning cause=Journal_pump.enqueue pump (fun()->
              if epoch= !draft_epoch then
                send_action(Update(fun state->
                  let state=report_ui_error state ~operation:"cleanupDraft" ~phase:"localStorage"
                    ~message:cause in
                  show_sync_error state (Non_worker_sync_failure cause),Effect.ignore))) in
            draft_writer:=Some(Draft_store.Writer.create ~on_complete ~on_cleanup_warning store);
            restore_restart_drafts state drafts)
      |_->state in
    match !draft_writer with
    |None->state
    |Some writer when not !draft_storage_blocked->
      if Option.fold ~none:false ~some:(same_draft_state state)!last_draft_state then state else
      (match Draft_store.Writer.enqueue writer (fun()->draft_snapshot state) with
      |Error cause->draft_failure state cause
      |Ok()->last_draft_state:=Some state;state)
    |Some _->state in
  let flush_drafts () =
    match !draft_writer with
    |None->Error "Draft recovery has not been opened for this account."
    |Some _ when !draft_storage_blocked->Error "Draft recovery is blocked for this account."
    |Some writer->Draft_store.Writer.flush writer in
  flush_restart_drafts := (fun()->
    match !draft_writer with
    |None->()
    |Some _->match flush_drafts () with
      |Ok()->()
      |Error cause->send_action(Update(fun state->draft_failure state cause,Effect.ignore)));
  let reconcile_shares =
    let module Inbox = Journal_platform.Share_inbox in
    let destination = ref None in
    let pending = ref [] in
    let error = ref None in
    let failed = ref false in
    let report_error message =
      error := Some message;
      failed := true in
    let capture_available state =
      state.write_enabled
      && not state.graph_picker_open
      && not state.asset_settings_open
      && not state.capture_picker_armed
      && (state.modal = No_modal || state.modal = Capture_sheet) in
    let present_capture state =
      let state =
        if Journal_routes.destination state.routes = Journals then state
        else select_destination state Journals in
      { state with routes = route_state state.routes Pop_to_root; modal = Capture_sheet } in
    let ensure_capture_bots state =
      if Option.is_some state.capture_bot_menu then state
      else
        let state, load = load_capture_bots state in
        Journal_pump.enqueue pump (fun () -> Effect.run load);
        state in
    let empty_draft capture =
      Journal_capture.phase capture = Editing
      && not (Journal_capture.can_save capture)
      && Journal_capture.task_state capture = No_status
      && Option.is_none (Journal_capture.bot_page capture)
      && not (Journal_capture.retry_identity_locked capture) in
    fun state ->
      match share_inbox with
      | None -> state
      | Some root ->
        let scope =
          match !coordination_account, state.graph_state.graph_id, state.manager with
          | Some (Some user_id), Some graph, Some manager
            when manager.selected_graph = Some graph
              && manager.startup.local_access = Local_available
              && not (Account_pure_lifecycle.waiting !account_lifecycle) ->
            let binding : Journal_platform.local_account_binding =
              { user_id; managed_sync_origin = !managed_sync_origin } in
            Some (Inbox.destination ~binding ~graph:(Logseq_db_types.Graph_types.Uuid.to_string graph))
          | _ -> None in
        if !refresh_share_inbox || !destination <> Some scope then (
          refresh_share_inbox := false;
          destination := Some scope;
          pending := [];
          error := None;
          failed := false;
          (match Inbox.publish root scope with
           | Ok () -> ()
           | Error _ -> report_error "Journal couldn’t update the share destination.");
          match scope with
          | None -> ()
          | Some scope ->
            (match Inbox.pending root with
             | Error _ -> report_error "Journal couldn’t read pending shares."
             | Ok (items, invalid) ->
               pending := List.filter (Inbox.for_destination scope) items;
               if invalid then error := Some "Journal couldn’t read a shared draft."));
        let acknowledge item =
          match Inbox.acknowledge root item with
          | Ok () -> pending := List.filter (fun next -> Inbox.id next <> Inbox.id item) !pending
          | Error _ -> report_error "Journal couldn’t clear the prepared share." in
        let state =
          match !pending, !draft_writer with
          | item :: _, Some _ when !calendar_foreground && not !failed && not !draft_storage_blocked ->
            let resumed = Option.fold ~none:false ~some:(fun capture ->
              match Journal_capture.shared_draft capture with
              | Some (id, _) -> id = Inbox.id item
              | None -> false) state.direct_capture in
            if resumed then (
              (match flush_drafts () with
               | Ok () -> acknowledge item
               | Error _ -> report_error "Journal couldn’t recover the prepared share.");
              if capture_available state then present_capture state |> ensure_capture_bots else state)
            else if capture_available state && Option.fold ~none:true ~some:empty_draft state.direct_capture then (
              match Inbox.stage root item ~session_number:state.next_local_sequence with
              | Error _ ->
                report_error "Journal couldn’t prepare the shared draft.";
                state
              | Ok capture ->
                let prepared =
                  { state with direct_capture = Some capture
                  ; capture_error = None; capture_error_owner = None; capture_bot_menu = None }
                  |> present_capture |> track_capture_session |> checkpoint_drafts in
                (match flush_drafts () with
                 | Ok () ->
                   acknowledge item;
                   ensure_capture_bots prepared
                 | Error _ ->
                   List.iter Journal_asset_import.discard_staged_file
                     (Journal_capture.pending_attachments capture);
                   last_draft_state := None;
                   report_error "Journal couldn’t save the shared draft locally.";
                   state))
            else state
          | _ -> state in
        { state with pending_shares = List.length !pending; share_error = !error }
  in
  before_transition_effect := (fun before next->
    let previous=draft_snapshot before in
    let submitting=List.exists(fun(draft:Draft_store.draft)->
      Journal_capture.phase draft.capture=Saving
      && not(List.exists(fun(old:Draft_store.draft)->old.graph=draft.graph
        && old.parent=draft.parent && Journal_capture.phase old.capture=Saving)previous))
      (draft_snapshot next) in
    if not submitting then Ok() else (
      let root= !state_ref in
      let snapshot=if root.graph_state.graph_id=next.graph_state.graph_id then next else
        let key=match model_key next with Some key->key|None->"" in
        {root with resident_states=Graph_drafts.add key next root.resident_states} in
      ignore(checkpoint_drafts snapshot);
      match !draft_writer with
      |None->Error "A durable draft lock could not be created for this account."
      |Some writer when not !draft_storage_blocked->
        (match Draft_store.Writer.enqueue writer (fun()->draft_snapshot snapshot) with
        |Error cause->Error cause |Ok()->flush_drafts())
      |Some _->Error "Draft recovery is blocked for this account."));
  let update_without_checkpoint = update in
  let update state action =
    let next=update_without_checkpoint state action |> checkpoint_drafts |> reconcile_shares in
    record_changes state next;
    state_ref:=next;
    (match !visible_copy_range, visible_copy_owner next with
     | None, _ -> ()
     | Some (generation, _, _), Some manager when generation = manager.startup.account_generation ->
       (match visible_copy_owner state with
        | Some previous when previous.startup.authenticated && not manager.startup.authenticated ->
          cancel_automatic_copy_checks ();
          Queue.clear visible_copy_queue
        | Some previous when manager.startup.authenticated
            && (not previous.startup.authenticated || previous.catalog != manager.catalog) ->
          queue_visible_copies next;
          Effect.run (drain_visible_copies ())
        | _ -> ())
     | Some _, _ ->
       clear_visible_copy_range ();
       cancel_automatic_copy_checks ());
    next in
  let same_actions left right =
    left.write_enabled = right.write_enabled
    && Option.is_some left.pending_delete = Option.is_some right.pending_delete
    && Option.is_some left.pending_status = Option.is_some right.pending_status
  in
  let capture_saving state =
    Option.fold
      ~none:false
      ~some:(fun capture -> Journal_capture.phase capture = Saving)
      state.direct_capture
  in
  let equal_capture_presentation left right =
    left.direct_capture == right.direct_capture
    && left.pending_shares = right.pending_shares
    && left.share_error = right.share_error
    && left.capture_bot_menu == right.capture_bot_menu
    && current_composer_owner left = current_composer_owner right
    && (let owner = current_composer_owner left in
        match owner with
        | None -> true
        | Some owner ->
          composer_capture left owner == composer_capture right owner
          && composer_saving left owner = composer_saving right owner)
    && left.modal = right.modal
    && Option.bind(Journal_routes.detail left.routes)Journal_detail.child_error
       = Option.bind(Journal_routes.detail right.routes)Journal_detail.child_error
    && left.graph_state.generation = right.graph_state.generation
    && left.write_enabled = right.write_enabled
    && left.capture_error == right.capture_error
    && left.capture_error_owner = right.capture_error_owner
    && left.capture_picker_armed = right.capture_picker_armed
    && left.capture_pick_owner = right.capture_pick_owner
    && left.capture_pick_request = right.capture_pick_request
    && left.capture_pick_source = right.capture_pick_source
    && left.capture_edit_request = right.capture_edit_request
    && (Option.is_some left.pending_delete = Option.is_some right.pending_delete)
    && (Option.is_some left.pending_status = Option.is_some right.pending_status)
    && left.import_completion = right.import_completion
    && left.environment.platform = right.environment.platform
  in
  let equal_calendar_projection left right =
    Option.equal
      (fun left right ->
         Journal_calendar.local_day left = Journal_calendar.local_day right
         && Journal_calendar.equal_projection_fingerprint
           (Journal_calendar.projection_fingerprint left)
           (Journal_calendar.projection_fingerprint right))
      left.calendar
      right.calendar
  in
  let equal_root_presentation left right =
    let picker state = state.graph_picker_open || Option.fold ~none:false
      ~some:(fun manager -> manager.Graph_service.startup.awaiting_selection) state.manager in
    if picker left || picker right then
      picker left = picker right && left.graph_picker_open = right.graph_picker_open
      && left.resident_replacement=right.resident_replacement
      && Option.map (fun (m:Graph_service.snapshot)->m.resident_graphs) left.manager
         = Option.map (fun (m:Graph_service.snapshot)->m.resident_graphs) right.manager
      &&
      match left.manager, right.manager with
          | Some left, Some right -> left.catalog == right.catalog
            && left.selected_graph = right.selected_graph
            && left.startup.account_generation = right.startup.account_generation
            && left.startup.authenticated = right.startup.authenticated
            && left.startup.catalog_loading = right.startup.catalog_loading
            && left.last_error = right.last_error
            && left.last_error_attention = right.last_error_attention
      | _ -> false
    else if (not left.graph_ready) || not right.graph_ready
         || Unlock_presentation.challenge_ready left.unlock
         || Unlock_presentation.challenge_ready right.unlock
    then left == right
    else
      Journal_startup.Presentation.equal_presentation left.startup_presentation right.startup_presentation
      && left.graph_state.generation = right.graph_state.generation
      && left.environment.platform = right.environment.platform
      && Journal_routes.destination left.routes = Journal_routes.destination right.routes
      && same_actions left right
      && left.reference_sources == right.reference_sources
      && left.account_user_id = right.account_user_id
      && left.task_catalog.definitions == right.task_catalog.definitions
      && Timeline_filter.applied left.filters = Timeline_filter.applied right.filters
      && Timeline_filter.entry left.filters = Timeline_filter.entry right.filters
      && left.feed_loaded = right.feed_loaded
      && left.graph_error == right.graph_error
      && (Option.is_none left.graph_error
          || error_info_available left = error_info_available right)
      && equal_calendar_projection left right
      &&
      match Journal_routes.destination left.routes with
      | Journals -> left.timeline_structure_revision = right.timeline_structure_revision
      | Favorites ->
        let module F = Journal_routes.Favorites in
        F.revision left.favorites = F.revision right.favorites
        && F.loading left.favorites = F.loading right.favorites
        && F.error left.favorites = F.error right.favorites
        && F.initialized left.favorites = F.initialized right.favorites
        && F.has_more left.favorites = F.has_more right.favorites
  in
  let equal_detail_presentation left right =
    left.graph_state.generation = right.graph_state.generation
    && (left.modal = Append_sheet) = (right.modal = Append_sheet)
    && Journal_routes.route left.routes = Journal_routes.route right.routes
    && Journal_routes.loading_indicator left.routes = Journal_routes.loading_indicator right.routes
    && Journal_routes.detail_request_generation left.routes
       = Journal_routes.detail_request_generation right.routes
    && Option.equal
         Journal_detail.equal_presentation
         (Journal_routes.detail left.routes)
         (Journal_routes.detail right.routes)
    && Journal_routes.code_detail left.routes = Journal_routes.code_detail right.routes
    && same_actions left right
    && left.reference_sources == right.reference_sources
    && left.task_catalog.definitions == right.task_catalog.definitions
    && left.import_completion = right.import_completion
    && left.graph_ready = right.graph_ready
    && left.detail_copy_feedback = right.detail_copy_feedback
    && operation_failure left.timeline_notice = operation_failure right.timeline_notice
  in
  let equal_modal_presentation left right =
    match left.modal, right.modal with
    | (No_modal, No_modal) | (Feature_demos, Feature_demos) -> true
    | (Loading_logs _ | Logs _), _ -> left.modal == right.modal
    | Capture_sheet, Capture_sheet -> equal_capture_presentation left right
    | Capture_bots_sheet left_page, Capture_bots_sheet right_page ->
      left_page = right_page && equal_capture_presentation left right
    | Append_sheet, Append_sheet ->
      equal_capture_presentation left right
      && Journal_routes.active_entry_id left.routes
         = Journal_routes.active_entry_id right.routes
      && Option.equal
           (fun left right ->
              Journal_detail.child_capture left == Journal_detail.child_capture right
              && Journal_detail.mode left = Journal_detail.mode right)
           (Journal_routes.detail left.routes)
           (Journal_routes.detail right.routes)
      && Journal_routes.detail_request_generation left.routes
         = Journal_routes.detail_request_generation right.routes
      && left.write_enabled = right.write_enabled
      && left.capture_error == right.capture_error
      && left.capture_error_owner = right.capture_error_owner
    | _ -> left == right
  in
  let equal_host_shell left right =
    left.graph_state.generation=right.graph_state.generation
    && left.graph_state.graph_id=right.graph_state.graph_id
    && Option.map (fun (manager:Graph_service.snapshot)->manager.startup.account_generation) left.manager
       = Option.map (fun (manager:Graph_service.snapshot)->manager.startup.account_generation) right.manager
    && left.environment.platform=right.environment.platform
  in
  let body_view ~graph_host ~timeline_store ~media_store ~set_state model_signal header_signal state dispatch timeline_scroll_completed =
    let region name ~equal build =
      V.of_lui
        (Lui_elements.stack
           ~key:("region:" ^ name ^ ":" ^ string_of_int state.graph_state.generation)
           [ Lui_elements.dyn
               ~equal
               (fun current ->
                  on_view_region name;
                  Journal_view.mount (V.column [ build current ]))
               model_signal
           ])
    in
    let capture_saving state =
      match state.direct_capture with
      | Some capture -> Journal_capture.phase capture = Journal_capture.Saving
      | None -> false
    in
    let row_actions_enabled state =
      state.write_enabled
      && Option.is_none state.pending_delete
      && Option.is_none state.pending_status
    in
    let capture_assets ?owner state =
      let owner =
        Option.value
          owner
          ~default:
            (Option.value (current_composer_owner state) ~default:(picker_owner state))
      in
      let outer_dispatch = dispatch in
      let on_event payload =
        match Journal_asset_import.decode_event payload with
        | Ok event -> dispatch.send (Capture_asset event)
        | Error source -> Effect.run (set_state (fun state ->
            report_decode_error state ~operation:"decodeAttachmentSelection" source))
      in
      let on_edit token =
        match owner with
        | Timeline_composer -> outer_dispatch.send (Capture_edit_attachment token)
        | Detail_composer _ -> ()
      in
      let dispatch =
        match owner with
        | Timeline_composer -> dispatch
        | Detail_composer _ ->
          let scope = Detail_outline.scope state.routes in
          { dispatch with
            send = (fun action -> dispatch.send (Detail_action (scope, action)))
          }
      in
      { request =
          Journal_asset_import.staged_request
            ~id:
              (if state.capture_picker_armed && state.capture_pick_owner = Some owner
               then state.capture_pick_request
               else 0)
            ~source:state.capture_pick_source
            ~max_selections:
              (Journal_capture.attachment_limit
               - Option.fold
                   ~none:0
                   ~some:(fun capture ->
                     List.length (Journal_capture.pending_attachments capture))
                   (composer_capture state owner))
            ()
      ; completion = state.import_completion
      ; on_attach = (fun source -> dispatch.send (Capture_attach source))
      ; on_event
      ; on_remove =
          (fun token ->
            dispatch.send (Capture_asset (Journal_asset_import.Removed token)))
      ; on_edit
      }
    in
    let append_composer state ~render =
      Option.bind (Journal_routes.detail state.routes) (fun detail ->
        let scope = Detail_outline.scope state.routes in
        let revision = Journal_detail.composer_revision detail in
        Option.map
          (fun (props : Journal_composer_view.props) ->
             render
               ~props
               ~on_edit:dispatch
               ~on_toggle:
                 (Ui.Event.Handler.create (function
                    | Ui.Event.Payload.Bool selected
                      when selected
                           <> (Journal_capture.task_state props.capture
                               <> Journal_model.No_status) ->
                      dispatch.send
                        (Detail_action
                           ( scope
                           , Detail_task_intent (Journal_capture.source props.capture) ))
                    | _ -> ()))
               ~on_save:
                 (bind_action
                    dispatch
                    (Detail_action
                       ( scope
                       , if props.retry
                         then Detail_retry_child revision
                         else Detail_submit revision )))
               ~on_retry:
                 (bind_action dispatch (Detail_action (scope, Detail_retry_child revision)))
               ~on_reuse:
                 (bind_action
                    dispatch
                    (Detail_action (scope, Detail_reuse_draft revision)))
               ~assets:
                 (Some (capture_assets state)))
          (append_composer_props
             ~enabled:state.write_enabled
             ~composer_error:
               (Option.map capture_failure_message
                  (Option.bind (current_composer_owner state) (composer_error state)))
             ~camera:(Some (state.environment.platform = "ios"))
             state.routes))
    in
    let capture_composer state ~render =
      Option.map
        (fun (props : Journal_composer_view.props) ->
           render
             ~props
             ~on_edit:dispatch
             ~on_toggle:
               (Ui.Event.Handler.create (function
                  | Ui.Event.Payload.Bool selected ->
                    dispatch.send
                      (if selected then Capture_task_on else Capture_task_off)
                  | _ -> ()))
             ~on_save:(bind_action dispatch Capture_submit)
             ~on_retry:(bind_action dispatch Capture_submit)
             ~on_reuse:(bind_action dispatch Capture_reuse_draft)
             ~assets:
               (Some (capture_assets state)))
        (capture_composer_props
           ~enabled:state.write_enabled
           ~bots:(Option.bind state.capture_bot_menu (fun menu -> menu.choices))
           ~camera:(Some (state.environment.platform = "ios"))
           state)
    in
    let floating_capture state =
      match state.modal with
      | Capture_sheet when state.environment.platform = "ios" ->
        Option.map
          (fun content ->
             let extra =
               match Option.bind state.direct_capture Journal_capture.shared_draft with
               | None -> []
               | Some (_, time) ->
                 let day = Journal_time.local_day time in
                 [V.feedback_banner ~message:(Printf.sprintf "Journal date: %04d-%02d-%02d"
                   (day / 10000) (day / 100 mod 100) (day mod 100)) ()] in
             let share_status =
               match state.share_error, state.pending_shares with
               | Some message, _ -> [V.feedback_banner ~kind:`error ~message ()]
               | None, 0 -> []
               | None, count -> [V.feedback_banner ~message:(Printf.sprintf
                   "%d pending %s" count (if count = 1 then "share" else "shares")) ()] in
             let content = match extra, share_status with
               | [], [] -> content
               | _ -> V.column ~spacing:0. (extra @ share_status @ [content]) in
             V.of_lui
               (Journal_lui_native.mount ~key:"journal-capture-presentation"
                  ~payload:{|{"mode":"capture-presentation"}|}
                  ~children:[ Journal_view.mount content ]
                  Journal_lui_native.chrome_identifier))
          (capture_composer state ~render:composer_content)
      | Append_sheet when state.environment.platform = "ios" ->
        append_composer state ~render:composer_content
      | _ -> None
    in
    let floating_capture =
      region "capture" ~equal:equal_capture_presentation (fun current ->
        if
          current.environment.platform = "ios"
          && (current.modal = Capture_sheet || current.modal = Append_sheet)
        then
          V.stack
            [ V.tap_area ~on_press:(bind_action dispatch Close_composer) ()
              |> V.with_test_id (Ui.Test_id.string "journal-composer-dismiss")
            ; V.column
                ~spacing:0.
                [ V.spacer ()
                ; Option.value (floating_capture current) ~default:(V.empty ())
                ]
            ]
        else V.empty ())
    in
    let render_graph_timeline ~interactive ~header_signal ~store ~media_store ~dispatch state =
          timeline_page
            ~status_name:(task_status_name state)
            ~account_user_id:state.account_user_id
            ~header_signal
            ~timeline_store:(Some store)
            ~on_region:on_view_region
            ~render_source:(render_source state)
            ~render_title:(render_title state)
            ~render_row_media:(fun ~title ~root ~image_children child ->
              on_view_region "timeline-row";
              row_media_label
                ~store:media_store
                ~on_region:on_view_region
                state
                dispatch
                ~title
                ~root
                ~image_children
                child)
            ~platform:state.environment.platform
            ~graph_generation:state.graph_state.generation
            ~on_scroll_completed:timeline_scroll_completed
            ~destination:(Journal_routes.destination state.routes)
            ~favorites:state.favorites
            ~on_select_destination:
              (Ui.Event.Handler.create ~name:"select-root-destination" (function
                 | Ui.Event.Payload.Int64 0L -> dispatch.send Select_journals
                 | Int64 1L -> dispatch.send Select_favorites
                 | _ -> ()))
            ~on_favorites_visible_range:
              (Ui.Event.Handler.create ~name:"favorites-visible-range" (function
                 | Ui.Event.Payload.Visible_range range ->
                   Ui.Event.Handler.Private.invoke
                     dispatch.native
                     (Int64_pair
                        { first = range.first_index; second = range.last_exclusive })
                 | _ -> ()))
            ~on_favorites_retry:(bind_action dispatch Favorites_retry)
            ~timeline_state:state.timeline
            ~current_day:(Option.map Journal_calendar.local_day state.calendar)
            ~loading:(not state.feed_loaded)
            ~graph_error:(Option.map graph_error_message state.graph_error)
            ~sync_error:
              (Option.map
                 (fun notice -> sync_failure_message notice.failure)
                 state.sync_error)
            ~sync_phase:
              (Option.map
                 (fun (manager : Graph_service.snapshot) -> manager.sync_phase)
                 state.manager)
            ~day_presentation:(presentation_for_day state)
            ~capture_enabled:
              (state.write_enabled
               && Option.is_none state.pending_delete
               && Option.is_none state.pending_status
               && not (capture_saving state))
            ~on_capture_event:dispatch
            ~capture_expanded:None
            ~on_scroll_down:(Some (bind_action dispatch Timeline_jump_down))
            ~on_visible_range:dispatch.native
            ~on_retry_day:(prefix_action dispatch (fun value -> Timeline_retry value))
            ~on_open_block:
              (prefix_action dispatch (fun value -> Timeline_open_block value))
            ~on_open_code:
              (prefix_action dispatch (fun value -> Timeline_open_code value))
            ~on_open_favorite:
              (prefix_action dispatch (fun value -> Favorite_open_block value))
            ~delete_enabled:state.write_enabled
            ~actions_enabled:(row_actions_enabled state)
            ~interaction_enabled:interactive
            ~on_status:(prefix_action dispatch (fun value -> Timeline_status value))
            ~on_delete:(prefix_action dispatch (fun value -> Timeline_delete value))
            ~on_copy:(prefix_action dispatch (fun id -> Copy_block (Subtree, id)))
            ~on_copy_reference:(prefix_action dispatch (fun id -> Copy_block (Block_reference, id)))
            ~on_copy_favorite:(prefix_action dispatch (fun id -> Favorite_copy (Subtree, id)))
            ~on_copy_favorite_reference:
              (prefix_action dispatch (fun id -> Favorite_copy (Block_reference, id)))
            ~error_info_available:
              (error_info_available state)
            ~on_error_info:(bind_action dispatch Open_error_info)
            ~account_menu_available:true
            ~filters:state.filters
            ~on_account_action:dispatch
            ~cache_reset_available:(local_deletion_available state)
    in
    let root =
      region "root" ~equal:equal_root_presentation (fun state ->
        if not graph_host then manager_page ~picker_signal:model_signal state dispatch else
        render_graph_timeline ~interactive:true ~header_signal:(Some header_signal)
          ~store:timeline_store ~media_store ~dispatch state
        |> fun content -> V.of_lui (Lui_elements.stack ~grow:1.
            ~on_appear:(fun _ -> Option.iter (fun scope ->
              if model_key !state_ref=Some(owner_key scope) then (
                if not !startup_timeline_presented then (
                  startup_timeline_presented := true;
                  log_startup_stage ~stage:"app.timeline_presented" ());
                Effect.run (send_manager (Graph_service.Acknowledge_timeline_presented scope)))) (timeline_scope state))
            [Ui.mount content]))
    in
    let capture_adapter =
      region "capture-import" ~equal:equal_capture_presentation (fun current ->
        let owner =
          if current.capture_picker_armed
          then picker_owner current
          else
            Option.value (current_composer_owner current) ~default:(picker_owner current)
        in
        match composer_capture current owner with
        | None -> V.empty ()
        | Some capture ->
          let assets =
            capture_assets ~owner current
          in
          let edit =
            match owner with
            | Timeline_composer -> active_capture_edit_request current
            | Detail_composer _ -> None
          in
          Journal_asset_import.view
            ~key:(Ui.Key.string "journal-capture-asset-import")
            ~enabled:
              (current.write_enabled
               && (not (composer_saving current owner))
               && Journal_capture.can_attach capture)
            ~completion:assets.completion
            ?edit
            ~request:assets.request
            ~pending:(Journal_capture.pending_attachments capture)
            ~on_select:assets.on_event
            (V.Body.static (V.empty ())))
    in
    let feedback =
      region
        "feedback"
        ~equal:(fun left right ->
          left.timeline_notice = right.timeline_notice
          && left.pending_shares = right.pending_shares
          && left.share_error = right.share_error
          && left.failed_capture_imports == right.failed_capture_imports)
        (fun current ->
           let root =
             match current.share_error, current.pending_shares with
             | None, 0 -> root
             | error, count ->
               let banner = match error with
                 | Some message -> V.feedback_banner ~kind:`error ~message ()
                 | None -> V.feedback_banner ~message:(Printf.sprintf
                     "%d pending %s" count (if count = 1 then "share" else "shares")) () in
               V.column ~spacing:0. [banner; root] in
           operation_feedback ~scope:"root" ~state:current dispatch (V.Body.static root))
    in
    let navigator =
      V.of_lui (Lui_elements.scoped (fun context ->
        let mapped =
          Signal.map (fun current -> Journal_routes.path current.routes) model_signal
        in
        let path_signal = Signal.cutoff ( == ) mapped in
        Signal.on_dispose context.Lui_ui.ui_scope (fun () ->
          Signal.dispose_signal path_signal;
          Signal.dispose_signal mapped);
        Lui_navigation.navigation_stack
          ~key:"journal-navigator"
          ~path_signal
          ~on_path_change:(fun path ->
            Effect.run
              (set_state (fun current ->
                 if current.graph_state.generation <> state.graph_state.generation
                 then current
                 else (
                   let routes = route_state current.routes (Native_path_changed path) in
                   if routes == current.routes
                   then current
                   else { current with routes; modal = No_modal }))))
          ~root:
            (Lui_elements.column ~grow:1.0 [ Journal_view.mount feedback ])
          ~destination:(fun entry ->
            let initial =
              Option.value
                (Journal_routes.at_entry state.routes ~entry_id:entry.id)
                ~default:state.routes
            in
            let last = ref { state with routes = initial } in
            let projected =
              Signal.map
                (fun current ->
                   match Journal_routes.at_entry current.routes ~entry_id:entry.id with
                   | None -> !last
                   | Some routes ->
                     let focused = { current with routes } in
                     last := focused;
                     focused)
                model_signal
            in
            let local : Lui_elements.t =
              Lui_elements.scoped (fun context ->
              Signal.on_dispose context.Lui_ui.ui_scope (fun () ->
                Signal.dispose_signal projected);
              Lui_elements.stack
                [ Lui_elements.dyn
                    ~equal:equal_detail_presentation
                    (fun focused ->
                       on_view_region "detail";
                       let completion =
                         Ui.Event.Handler.create (fun payload ->
                           match V.Native_list.completion_of_payload payload with
                           | None -> ()
                           | Some completion ->
                             Effect.run
                               (set_state (fun current ->
                                  match
                                    Journal_routes.at_entry
                                      current.routes
                                      ~entry_id:entry.id
                                  with
                                  | Some owner
                                    when current.graph_state.generation
                                         = focused.graph_state.generation
                                         && Journal_routes.detail_request_generation owner
                                            = Journal_routes.detail_request_generation
                                                focused.routes ->
                                    (match Journal_routes.detail owner with
                                     | None -> current
                                     | Some detail ->
                                       { current with
                                         routes =
                                           update_route_detail
                                             current.routes
                                             ~entry_id:entry.id
                                             (Journal_detail.complete_reveal
                                                detail
                                                ~token:completion.token
                                                ~outcome:completion.outcome)
                                       })
                                  | _ -> current)))
                       in
                       (match Journal_routes.code_detail focused.routes with
                        | Some (text, language) ->
                          let scope = Detail_outline.scope focused.routes in
                          Journal_view.mount
                            (code_reader_page
                               ~platform:focused.environment.platform
                               ~copy_enabled:focused.graph_ready
                               ~copy_feedback:
                                 (Option.bind focused.detail_copy_feedback (copy_feedback_text scope))
                               ~on_copy:(Ui.Event.Handler.create (fun _ -> dispatch.send Copy_code))
                               ~text ~language
                             |> operation_feedback
                                  ~scope:("detail:" ^ entry.id)
                                  ~state:focused
                                  dispatch)
                        | None ->
                          Journal_view.mount
                            (detail_page
                               ~media_store
                               ~on_region:on_view_region
                               ~state:focused
                               ~on_scroll_completed:completion
                               dispatch
                             |> operation_feedback
                                  ~scope:("detail:" ^ entry.id)
                                  ~state:focused
                                  dispatch)))
                    projected
                ])
            in
            Lui_elements.column ~grow:1.0 [ local ])
          ()))
    in
    let modal state =
      let tokens =
        Journal_visual_tokens.resolve
          ~brightness:state.environment.brightness
          ~high_contrast:state.environment.high_contrast
      in
      match state.modal with
      | No_modal | Feature_demos -> None
      | Filters_sheet -> None
      | Capture_sheet ->
        if state.environment.platform = "ios"
        then None
        else
          capture_composer
            state
            ~render:(composer_page ~on_close:(bind_action dispatch Close_composer))
      | Capture_bots_sheet page ->
        let bots = Option.bind state.capture_bot_menu (fun menu -> menu.choices) in
        Option.map
          (fun (props : Journal_composer_view.props) ->
             Journal_composer_view.bot_sheet props ~page ~on_action:(function
               | Select_bot selected -> dispatch.send (Pick_capture_bot selected)
               | Bot_page page -> dispatch.send (Capture_bots_page page)
               | Close_bots -> dispatch.send Close_capture_bots
               | Reload_bots -> dispatch.send Reload_capture_bots
               | _ -> ()))
          (capture_composer_props ~enabled:state.write_enabled ~bots
             ~camera:(Some (state.environment.platform = "ios"))
             state)
      | Append_sheet ->
        append_composer
          state
          ~render:(composer_page ~on_close:(bind_action dispatch Close_composer))
      | Status_sheet id ->
        let current =
          match id with
          | "capture-draft" -> Option.map Journal_capture.task_state state.direct_capture
          | "append-draft" ->
            Option.bind (Journal_routes.detail state.routes) (fun detail ->
              Option.map Journal_capture.task_state (Journal_detail.child_capture detail))
          | _ -> Option.map Journal_model.task_state (block_in_timeline state.timeline id)
        in
        Option.map
          (fun current -> status_sheet_page ~state ~tokens ~current ~id dispatch)
          current
      | Cache_reset_confirmation _ -> None
      | (Loading_logs _ | Logs _) as modal ->
        let result = match modal with Logs page -> Some page | _ -> None in
        Some (Journal_diagnostics_view.logs result
                ~on_load:(fun query -> dispatch.send (Load_logs query))
                ~on_back:(fun () -> dispatch.send Back_to_diagnostics)
                ~on_close:(bind_action dispatch Close_diagnostics))
      | Diagnostics ->
        let offline =
          match state.asset_offline with
          | Some (generation, recent, favorites)
            when state.graph_state.phase = Graph_open && state.graph_state.generation = generation ->
            Some (recent, favorites)
          | _ -> None
        in
        let diagnostics = match state.manager_attention with
          | None -> state.diagnostics
          | Some message ->
            let groups = Option.fold ~none:[] ~some:(fun d -> d.Graph_service.groups) state.diagnostics in
            Some {Graph_service.groups = {title="Needs attention"; entries=["Reason", message]} :: groups}
        in
        Some
          (diagnostics_page
             ~errors:state.worker_errors
             ~snapshot:state.manager
             ~graph:state.graph_state
             ~admission:(Admission_refresh.observation state.admission_refresh)
             ~offline
             ~uploads:(Journal_uploads.rows (Journal_uploads.sync state.uploads (upload_context state)))
             diagnostics
             dispatch)
      | Error_info ->
        Some
          (error_info_page
             ~sync_error:state.manager_attention
             ~operation_failure:
               (operation_failure
                  state.timeline_notice)
             (newest_first_worker_errors state)
             dispatch)
    in
    let modal_title = function
      | No_modal | Feature_demos -> ""
      | Filters_sheet -> "Filters"
      | Capture_sheet -> "Capture"
      | Capture_bots_sheet _ -> "Choose a bot"
      | Append_sheet -> "Append"
      | Status_sheet _ -> "Set status"
      | Cache_reset_confirmation _ -> "Delete local graph copy?"
      | Diagnostics | Loading_logs _ | Logs _ -> "Diagnostics"
      | Error_info -> "Error info"
    in
    let modal =
      region "modal" ~equal:equal_modal_presentation (fun current ->
        let content =
          if
            (current.modal = Capture_sheet || current.modal = Append_sheet)
            && current.environment.platform = "ios"
          then None
          else modal current
        in
        V.Sheet.create
          ~key:(Ui.Key.string "journal-sheet")
          ~title:(modal_title current.modal)
          ~presented:(Option.is_some content)
          ~on_presented_changed:dispatch.native
          ~interactive_dismiss:true
          ~sizing:Form
          ~detents:[ Large ]
          ~content:(Option.value content ~default:(V.empty ()))
          (V.empty ()))
    in
    let confirmations =
      region
        "confirmation"
        ~equal:(fun left right ->
          left.modal = right.modal
          && left.confirmation_sequence = right.confirmation_sequence)
        (fun current ->
           Cache_confirmation.local_cache
             ~graph_name:(match current.modal, current.manager with
               | Cache_reset_confirmation id, Some manager ->
                 (match List.find_opt (fun (graph : Graph_service.graph) -> graph.graph_id = id) manager.catalog with
                  | Some graph -> graph.name | None -> "this graph")
               | _ -> "this graph")
             ~token:
               (match current.modal with
                | Cache_reset_confirmation _ -> Some current.confirmation_sequence
                | _ -> None)
             dispatch
             (V.empty ()))
    in
    let settings =
      region
        "settings"
        ~equal:(fun left right -> left.asset_settings_open = right.asset_settings_open)
        (fun current ->
           Journal_asset_settings.view
             ~presented:current.asset_settings_open
             ~on_event:(fun value -> dispatch.send (Asset_settings value))
             (V.empty ()))
    in
    let body =
      V.stack
        [ navigator
        ; floating_capture
        ; capture_adapter
        ; modal
        ; confirmations
        ; settings
        ]
    in
    let body = V.of_lui (Lui_elements.scoped (fun context ->
      let presentation = Signal.map (fun current ->
        match current.modal, Timeline_filter.sheet current.filters with
        | Filters_sheet, Some draft -> filters_page current dispatch draft
        | _ -> {|{"mode":"filter-overlay"}|}, Fun.const ()) model_signal in
      let payload = Signal.map fst presentation in
      Signal.on_dispose context.Lui_ui.ui_scope (fun () ->
        Signal.dispose_signal payload;
        Signal.dispose_signal presentation);
      Journal_lui_native.mount ~key:"journal-filter-overlay"
        ~payload:(Signal.sample payload) ~payload_signal:payload
        ~children:[ Journal_view.mount body ]
        ~on_event:(fun event -> snd (Signal.sample presentation) event)
        Journal_lui_native.chrome_identifier)) in
    let body = V.of_lui (Lui_elements.scoped (fun context ->
      let payload = Signal.map (fun current ->
        if current.modal = Feature_demos
        then {|{"mode":"feature-demos","visible":true}|}
        else {|{"mode":"feature-demos","visible":false}|}) model_signal in
      Signal.on_dispose context.Lui_ui.ui_scope (fun () -> Signal.dispose_signal payload);
      Journal_lui_native.mount ~key:"journal-feature-demos"
        ~payload:(Signal.sample payload) ~payload_signal:payload
        ~children:[ Journal_view.mount body ]
        ~on_event:(fun event ->
          if event.Journal_lui_native.payload = "dismissed" then dispatch.send Close_feature_demos)
        Journal_lui_native.chrome_identifier)) in
    V.Body.theme ~data:(application_theme ()) (V.Body.static body)
  in
  let show_graphs state =
    not state.graph_picker_open &&
    match Journal_startup.Presentation.screen state.startup_presentation with
    | Timeline -> true
    | Waiting | Interaction _ | Account_failure -> false
  in
  let live_owners state = match state.manager with
    | None -> []
    | Some manager when manager.resident_graphs=[] -> Option.to_list (timeline_scope state)
    | Some manager -> List.filter_map (fun id->
        List.find_opt (fun (scope:Graph_service.asset_scope)->scope.graph_id=id
          && scope.account.account_generation=manager.startup.account_generation) manager.resident_scopes
        |> Option.map timeline_owner_of_scope) manager.resident_graphs
  in
  let header state =
    { Journal_header.sync_phase=Option.map (fun (m:Graph_service.snapshot)->m.sync_phase) state.manager
    ; sync_error=Option.map (fun notice->sync_failure_message notice.failure) state.sync_error
    ; error_available=error_info_available state
    ; local_deletion_available=local_deletion_available state
    ; capture_enabled=state.write_enabled && state.pending_delete=None && state.pending_status=None && not(capture_saving state)
    ; composer_open=(state.modal = Capture_sheet || state.modal = Append_sheet)
    ; scroll_visible=Journal_timeline_state.jump_down_available state.timeline }
  in
  let view context model_signal _send =
    let materialized=ref [] in
    let owners=Signal.state context.Lui_ui.ui_scheduler [] in
    let payload=Signal.state context.ui_scheduler "{}" in
    let refreshers=Hashtbl.create 3 in
    let name_catalog = ref None and name_residents = ref [] in
    let resident_names = Hashtbl.create 3 in
    let refresh_resident_names state =
      match state.manager with
      | Some manager ->
        let same_catalog = match !name_catalog with
          | Some previous -> previous == state.graph_catalog | None -> false in
        if not same_catalog || !name_residents <> manager.resident_graphs then (
          name_catalog := Some state.graph_catalog;
          name_residents := manager.resident_graphs;
          Hashtbl.clear resident_names;
          Rrbvec.to_seq state.graph_catalog |> Seq.iter (fun (graph:Graph_service.graph) ->
            if List.mem graph.graph_id manager.resident_graphs then
              Hashtbl.replace resident_names graph.graph_id graph.name))
      | None -> name_catalog := None; name_residents := []; Hashtbl.clear resident_names
    in
    let resident_name (owner : Graph_service.timeline_scope option) =
      match Option.bind owner (fun owner -> Hashtbl.find_opt resident_names owner.graph_id) with
      | Some name -> `String name
      | None -> `Null
    in
    let root ()=Signal.sample model_signal in
    let host_model state owner =
      let model=graph_model state owner in
      {model with graph_picker_open=false;resident_replacement=None;graph_preview=None;graph_preview_revision=0} in
    let eligible state owner =
      show_graphs state && (presentation_owner ()=Some(owner_key owner)
        || (!preview_owner=Some(owner_key owner) && state.graph_preview<>None)) in
    let with_runtime owner build =
      let restore=snapshot_cells () and previous= !active_runtime in
      activate_runtime owner;
      Fun.protect ~finally:(fun ()->save_runtime ();List.iter (fun restore->restore ()) restore;active_runtime:=previous) build in
    let refresh state =
      if state.graph_preview=None then (preview_owner:=None;landed_owner:=None);
      presentation_enabled:=show_graphs state;
      let live=live_owners state in
      let selected=model_key state in
      let wanted owner = List.mem (owner_key owner) !materialized
        || (selected=Some(owner_key owner) && show_graphs state)
        || (!preview_owner=Some(owner_key owner) && state.graph_preview<>None) in
      let next=List.filter wanted live in
      materialized:=List.map owner_key next;
      Signal.set owners next;
      List.iter (fun owner ->
        match Hashtbl.find_opt refreshers (owner_key owner) with
        | None->()
        | Some refresh->refresh state) next;
      refresh_resident_names state;
      let target = next_resident_owner state in
      let json=Yojson.Safe.to_string (`Assoc
        ["mode",`String "graph-pages";"visible",`Bool(show_graphs state)
        ;"enabled",`Bool(graph_switch_enabled state)
        ;"pageID",(match selected with Some id->`String id | None->`Null)
        ;"targetID",(match state.graph_preview with Some id->`String id | None->`Null)
        ;"targetPageID",(match target with Some owner->`String(owner_key owner) | None->`Null)
        ;"sourceGraphName",resident_name (timeline_scope state)
        ;"targetGraphName",resident_name target
        ;"residentPageIDs",`List(List.map(fun owner->`String(owner_key owner))live)
        ;"slotOwners",`List(List.map(fun owner->`String(owner_key owner))next)
        ;"loadingPageIDs",`List(List.filter_map(fun owner->let model=host_model state owner in
            if not model.feed_loaded || Option.is_some model.graph_error
            then Some(`String(owner_key owner)) else None)next)]) in
      if Signal.sample (Signal.value payload)<>json then Signal.set payload json
    in
    let host owner_source = Lui_elements.scoped (fun host_context ->
      let owner=Signal.sample owner_source in
      let key=owner_key owner in
      let initial=host_model (root ()) owner in
      let timeline_store,media_store=with_runtime owner (fun ()-> !timeline_store_cell,!media_store_cell) in
      let presentation_state=Signal.state host_context.Lui_ui.ui_scheduler initial in
      let source=Signal.value presentation_state in
      let presentation_header=Signal.map header source in
      let hide_presenters state =
        {state with modal=No_modal;asset_settings_open=false;capture_picker_armed=false} in
      let update state =
        let active=eligible state owner in
        let focused=model_key state=Some key && presentation_owner ()=Some key && show_graphs state in
        Journal_media_view.Store.set_interactive media_store focused;
        Journal_media_view.Store.set_active media_store active;
        Journal_timeline.Store.set_active timeline_store active;
        if active then (
          let next=host_model state owner in
          let next=if focused then next else hide_presenters next in
          let timeline_structure_revision=Journal_timeline.Store.synchronize timeline_store next.timeline in
          Signal.set presentation_state {next with timeline_structure_revision})
        else (
          let frozen=Signal.sample source in
          if frozen.modal<>No_modal || frozen.asset_settings_open || frozen.capture_picker_armed then
            Signal.set presentation_state (hide_presenters frozen)) in
      let latest_owner () =
        let state=root () in
        if model_key state=Some key then timeline_scope state
        else List.find_opt (fun candidate->owner_key candidate=key) (live_owners state) in
      let owned_update transition ()=Option.iter (fun owner->run_owned (Some owner)
        (fun ()->set_state transition)) (latest_owner ()) in
      let send action =
        let current=root () in
        let focused=model_key current=Some key && presentation_owner ()=Some key && show_graphs current in
        let permitted = focused || match action with
          | Capture_asset _ | Capture_edit_attachment _ -> true
          | Media (_,event) -> (not event.Journal_media_view.visible)
            || (event.action<>Journal_media_view.Preview && eligible current owner)
          | Native_payload (Ui.Event.Payload.Int64_pair _ | Visible_range _) -> eligible current owner
          | Native_payload (Ui.Event.Payload.Bool false) -> true
          | _->false in
        if permitted then Option.iter (fun scope->
          if runtime_owner_is_live current scope then run_owned (Some scope) (fun ()->handle_dispatch action)) (latest_owner ()) in
      let owned_dispatch={send;native=Ui.Event.Handler.create(fun value->send(Native_payload value))} in
      let scroll=Ui.Event.Handler.create(fun value->
        match V.Native_list.completion_of_payload value with
        | None->() | Some completion -> owned_update (fun state->
          let timeline =
            advance_timeline state.timeline
              (Complete_scroll { token = completion.token; outcome = completion.outcome })
          in
          if timeline==state.timeline then state else {state with timeline}) ()) in
      Hashtbl.replace refreshers key update;
      update (root ());
      Signal.on_dispose host_context.ui_scope (fun ()->
        Hashtbl.remove refreshers key;
        Journal_media_view.Store.set_interactive media_store false;
        Journal_media_view.Store.set_active media_store false;
        Journal_timeline.Store.set_active timeline_store false;
        Signal.dispose_signal presentation_header;
        Signal.dispose_signal source);
      let body=Lui_elements.dyn ~equal:equal_host_shell
        (fun current->Journal_view.mount(body_view ~graph_host:true ~timeline_store ~media_store ~set_state:owned_update
          source presentation_header current owned_dispatch scroll)) source in
      Journal_view.mount (Journal_header.timeline_host ~owner:key (V.of_lui body)))
    in
    refresh (root ());
    let unsubscribe=Signal.subscribe model_signal refresh in
    Signal.on_dispose context.ui_scope (fun ()->
      Signal.dispose_subscription unsubscribe;Hashtbl.clear refreshers;
      Signal.dispose_signal (Signal.value owners);Signal.dispose_signal (Signal.value payload));
    let graph_event raw =
      try
        let open Yojson.Safe.Util in
        let event=Yojson.Safe.from_string raw and state=root () in
        let action=member "action" event |> to_string
        and source=member "source" event |> to_string in
        if model_key state=Some source then (
          if action="presented" then Option.iter (fun scope->
            Effect.run(send_manager(Graph_service.Acknowledge_timeline_presented scope))) (timeline_scope state)
          else if action="choose-graph" && show_graphs state then dispatch.send Switch_graph
          else let target=member "target" event |> to_string in
            match action with
            | "cancel" when !preview_owner=Some target -> dispatch.send Graph_swipe_cancel
            | "prepare" when graph_switch_enabled state
                && Option.map owner_key (next_resident_owner state)=Some target -> dispatch.send Graph_swipe_prepare
            | "commit" when !preview_owner=Some target
                && Option.map owner_key (next_resident_owner state)=Some target ->
              dispatch.send (if graph_switch_enabled state then Graph_swipe_commit else Graph_swipe_cancel)
            | _->())
      with Yojson.Json_error _ | Yojson.Safe.Util.Type_error _ -> () in
    let pages=Journal_header.graph_pages ~payload_signal:(Signal.value payload) ~on_event:graph_event
      ~children:[Lui_elements.keyed ~source:(Signal.value owners) ~key:owner_key ~cmp:String.compare ~mount:host] in
    let global_header=Signal.map header model_signal in
    Signal.on_dispose context.ui_scope (fun ()->Signal.dispose_signal global_header);
    let overlay=Lui_elements.dyn ~equal:(fun left right->
      show_graphs left=show_graphs right && (show_graphs left || equal_host_shell left right))
      (fun current -> if show_graphs current then Lui_elements.stack []
        else Journal_view.mount(body_view ~graph_host:false ~timeline_store:(!timeline_store_cell)
          ~media_store:(!media_store_cell) ~set_state model_signal global_header current dispatch
          (Ui.Event.Handler.create(fun _->())))) model_signal in
    Lui_elements.stack ~key:"journal-persistent-pages"
      [Journal_view.mount pages;overlay]
  in
  let backend =
    { Lui_protocol.backend_profile = Lui_native_bridge.profile platform_code host_code
    ; apply_batch =
        (fun batch ->
          latest_patch := Lui_wire.encode_batch batch;
          true)
    }
  in
  let app =
    Lui_app.create_with_extensions
      ~virtual_rows:(Lui_native_bridge.virtual_rows_supported host_code)
      backend
      Journal_lui_native.registry
      initial_state
      update
      view
  in
  app_cell := Some app;
  prev_startup_loading_key := startup_loading_key initial_state;
  Option.iter arm_startup_loading_timer !prev_startup_loading_key;
  let release_staging () =
    incr draft_epoch;
    Option.iter(fun writer->
      match Draft_store.Writer.close writer with
      |Ok()->()
      |Error cause->Printf.eprintf "journal: draft shutdown flush failed: %s\n%!" cause) !draft_writer;
    draft_writer:=None;
    ignore (finish_cleanup (with_cleanup (fun ~discard -> clear_account_drafts ~discard !state_ref)));
    save_runtime ();
    let all=Hashtbl.to_seq runtime_sessions |> List.of_seq
      |> List.map(fun(key,restore)->key,restore)
      |> fun active -> active @ (Hashtbl.to_seq retired_runtimes |> List.of_seq |> List.map(fun(key,(_,restore))->key,restore)) in
    let previous= !processing_owner in
    List.iter(fun(key,restore)->List.iter(fun restore->restore ()) restore;
      processing_owner:=(match Hashtbl.find_opt runtime_owners key with Some owner->Some owner
        |None->Option.map fst(Hashtbl.find_opt retired_runtimes key));
      Journal_media_runtime.reset (!media_runtime_cell) ~graph_generation:None;
      Journal_asset_runtime.shutdown (!asset_runtime_cell);release_runtime_staging ()) all;
    processing_owner:=previous;
    Hashtbl.clear runtime_sessions;Hashtbl.clear runtime_owners;Hashtbl.clear retired_runtimes
  in
  let fail_platform tag reason supplied_scope =
    Journal_platform_requests.fail platform_requests ~request_tag:tag ~reason ~supplied_scope
  in
  ignore (dispatch_worker Graph_service.Get_graph_state : Worker.send_result);
  let owner_of_scope (scope:Graph_service.asset_scope) : Graph_service.timeline_scope =
    {startup={account_generation=scope.account.account_generation;presentation_generation=scope.account.presentation_generation};
     graph_id=scope.graph_id;graph_generation=scope.graph_generation} in
  coordinated_changefeed_notice:=(fun notice->
      let owner=timeline_owner_of_scope(Wc.changefeed_notice_scope notice) in
      let current notice=runtime_owner_is_live !state_ref owner
        && match !coordination_host with
           |None->false
           |Some(_,host)->Result.is_ok(Coordination_host.validate_session host ~owner notice.Wc.notice_session) in
      let deliver notice=
        if not(current notice) then Effect.ignore
        else (
          invalidate_unread ();
          refresh_unread ();
          Effect.bind
            (Effect.bind (process_change_signal notice.Wc.notice) ~f:drain_startup_commands)
            ~f:(fun()->Effect.bind(flush_media set_state) ~f:(fun()->
              Effect.bind(drain_focus_refresh()) ~f:finish_termination))) in
      if current notice then (
        let key=owner_key owner in
        if model_key !state_ref=Some key then run_owned(Some owner)(fun()->deliver notice)
        else (
          let notice=match Hashtbl.find_opt pending_change_notices key with
            |Some(old,_) when Wc.equal_session old.Wc.notice_session notice.Wc.notice_session->
              (match old.notice,notice.notice with
               |Worker_pure_data.Resync_required _,Worker_pure_data.Changes_available _->old
               |_->notice)
            |_->notice in
          Hashtbl.replace pending_change_notices key (notice,deliver))));
  let post_worker_event event =
    let process_event coordination_consumed () =
      (match (if coordination_consumed then Journal_worker_admission.Unowned_response
        else Journal_worker_admission.receive worker_admission event) with
      | Dropped_envelope -> ()
      | Unowned_response ->
        progress_legacy_host_joins ();
        Journal_asset_runtime.pump (!asset_runtime_cell);
        sync_media !state_ref;
        Journal_media_runtime.pump (!media_runtime_cell);
        Effect.run (Effect.bind (Effect.bind (drain_startup_commands ()) ~f:drain_focus_refresh) ~f:finish_termination)
      | Registered_response | Broadcast ->
      progress_legacy_host_joins ();
      let deliver event=Effect.bind
        (Effect.bind (handle_worker_event event) ~f:drain_startup_commands)
        ~f:(fun()->Effect.bind(flush_media set_state) ~f:(fun()->
          Effect.bind(drain_focus_refresh()) ~f:finish_termination)) in
      match event with
      | Worker.Response {request_id;_} ->
        let owner=Hashtbl.find_opt worker_owners request_id in
        Hashtbl.remove worker_owners request_id;
        (match owner with
         | Some owner when not(runtime_owner_is_live !state_ref owner) ->
           Effect.run(Effect.bind (drain_startup_commands()) ~f:(fun()->
             Effect.bind (drain_focus_refresh()) ~f:finish_termination))
         | _ -> run_owned owner (fun () -> deliver event))
      | Worker.Push ({payload=Graph_service.Graph_states states;_} as envelope) ->
        List.iter (fun (scope,state) -> let owner=owner_of_scope scope in
          run_owned (Some owner) (fun () -> deliver (Worker.Push {envelope with payload=Graph_service.Graph_state_changed state}))) states
      | Worker.Push ({payload=Graph_service.Session_states states;_} as envelope) ->
        List.iter (fun (scope,state) -> let owner=owner_of_scope scope in
          run_owned (Some owner) (fun () -> deliver (Worker.Push {envelope with payload=Graph_service.Client_state_changed state}))) states
      | Worker.Push ({payload=(Graph_service.Asset_notice _ | Asset_notices _) as payload;_} as envelope) ->
        List.iter (fun (scope,notice) ->
          run_owned (Some(owner_of_scope scope)) (fun () ->
            deliver (Worker.Push {envelope with payload=Graph_service.Asset_notice(scope,notice)})))
          (Graph_service.asset_notices payload)
      | Worker.Push { payload = Graph_service.Asset_transfer_progress samples; _ } ->
        List.iter
          (fun (scope, sample) ->
             run_owned (Some (owner_of_scope scope)) (fun () ->
               Journal_media_runtime.transfer_progress (!media_runtime_cell) ~scope sample;
               flush_media_only set_state))
          samples
      | _ -> Effect.run (deliver event))
    in
    if !running
    then
      Journal_pump.enqueue_coordination pump (fun () ->
        let coordination_consumed = route_coordination_event event in
        if !running
        then (
          unread_event event;
          process_event coordination_consumed ();
          progress_legacy_host_joins ();
          !account_lifecycle_changed ()))
  in
  let unsubscribe_worker =
    Worker_session.subscribe session ~wakeup:Journal_bridge.wakeup
      (match defer_host_apply with
       | None -> post_worker_event
       | Some defer ->
         (function
          | Worker.Response { outcome = Completed (Graph_service.Coordination_host_applied _); _ } as event ->
            defer (fun () -> post_worker_event event)
          | event -> post_worker_event event))
  in
  let unsubscribe_worker () =
    cancel_unread ();
    unsubscribe_worker ()
  in
  let context =
    { app; pump; session; diagnostic_log; send_action; apply_platform; fail_platform; running
    ; release_staging; retire_coordination; unsubscribe_worker }
  in
  current_app := Some context;
  ignore
    (Thread.create
       (fun () ->
          while !running do
            Unix.sleepf 60.;
            if !running
            then
              Journal_pump.enqueue pump (fun () -> Effect.run (calendar_tick_effect ()))
          done)
       ());
  Effect.run calendar_startup;
  if not (Lui_app.start app) then failwith "application.mount.failed";
  ignore (Lui_app.flush app);
  context
;;

let create
      ?(on_view_region = fun _ -> ())
      ?(on_platform_request = fun _ -> ())
      ?(allow_test_token_challenges = false)
      ?on_client
      ?defer_host_apply
      ?(calendar_sampler = fun () -> Journal_calendar.Sampler.create ())
      ~service
      ()
  : Journal_bridge.hooks
  =
  let init platform_code host_code payload =
    latest_patch := "";
    Printexc.record_backtrace true;
    let initial_asset_settings, payload = Journal_asset_settings.unwrap_startup payload in
    let filter_preferences, payload = Timeline_filter_preferences.unwrap_startup payload in
    let share_inbox, payload = Journal_platform.Share_inbox.unwrap_startup payload in
    (match Journal_startup.decode (Bytes.of_string payload) with
     | Error error ->
       raise (Journal_bridge.initialization_failure Decode_startup (Journal_startup.Error.to_string error))
     | Ok config ->
       (match Worker_session.acquire Foreground_ui service config with
        | Error source -> raise (Journal_bridge.initialization_failure Start_worker source)
        | Ok session ->
          let (Managed_sync { base_url }) = config.Logseq_db_worker.Config.target in
          managed_sync_origin := base_url;
          draft_support_directory := Some config.application_support_directory;
          let diagnostic_log =
            try Diagnostic_log.create
                ~directory:config.application_support_directory ~clock:Unix.gettimeofday
            with error ->
              Worker_session.release session Foreground_ui;
              raise error
          in
          (try
             Diagnostic_log.record diagnostic_log Started;
             ignore
               (start
                  ~diagnostic_log
                  ~on_view_region
                  ~on_platform_request
                  ~allow_test_token_challenges
                  ~defer_host_apply
                  ~calendar_sampler:(calendar_sampler ())
                  ~filter_preferences
                  ~initial_asset_settings
                  ~share_inbox
                  ~session
                  ~platform_code
                  ~host_code);
             Option.iter (fun observe -> observe (Worker_session.client session)) on_client
           with
           | error ->
             let backtrace=Printexc.get_raw_backtrace () in
             (match !current_app with
              | Some context when context.session == session -> dispose_context context
              | _ ->
                Diagnostic_log.close diagnostic_log;
                Worker_session.release session Foreground_ui);
             Printexc.raise_with_backtrace (Journal_bridge.initialization_exception error) backtrace)));
    !latest_patch
  in
  let dispatch event =
    latest_patch := "";
    (match !current_app with
     | Some { app; send_action; _ } ->
       Ui.with_event_error_handler
         (fun diagnostic -> send_action (Update (fun state ->
           report_view_decode_error state diagnostic, Effect.ignore)))
         (fun () ->
           ignore (Lui_app.dispatch_event app event);
           ignore (Lui_app.flush app))
     | None -> ());
    !latest_patch
  in
  let extension_event node name values =
    latest_patch := "";
    (match !current_app with
     | Some { app; send_action; _ } ->
       Ui.with_event_error_handler
         (fun diagnostic -> send_action (Update (fun state ->
           report_view_decode_error state diagnostic, Effect.ignore)))
         (fun () ->
           (match Lui_runtime.extension_identifier (Lui_app.runtime app) node with
        | Some identifier ->
          (match decode_extension_values values with
          | Error source->send_action(Update(fun state->
              report_decode_error state ~operation:"decodeExtensionEvent" source,Effect.ignore))
          | Ok values->
          let report operation = send_action (Update (fun state ->
            report_ui_error state ~operation ~phase:"native", Effect.ignore)) in
          (match name, Lui_protocol.String_map.find_opt "id" values,
              Lui_protocol.String_map.find_opt "payload" values with
           | "event", Some (IntValue (-1)), Some (StringValue code) ->
             (match Journal_bridge.native_diagnostic code with
              | Some(operation,message) -> send_action (Update(fun state ->
                  report_ui_error state ~operation ~phase:"native" ~message,Effect.ignore))
              | None -> report "decodeNativeEvent")
           | "event", Some (IntValue _), Some (StringValue _) ->
             ignore (Lui_app.dispatch_event app
               (Lui_protocol.ExtensionEvent (node, identifier, name, values)))
           | "event", _, _ -> report "decodeNativeEvent"
           | _ ->
             ignore (Lui_app.dispatch_event app
               (Lui_protocol.ExtensionEvent (node, identifier, name, values)))))
        | None -> ());
           ignore (Lui_app.flush app))
     | None -> ());
    !latest_patch
  in
  let pump () =
    latest_patch := "";
    (match !current_app with
     | Some { app; pump; session; _ } ->
       Journal_pump.drain pump;
       Worker_session.pump session;
       Journal_pump.drain pump;
       ignore (Lui_app.flush app)
     | None -> ());
    !latest_patch
  in
  let platform_event payload =
    match !current_app with
    | Some { pump; send_action; apply_platform; _ } ->
      Journal_pump.enqueue pump (fun () ->
        let bytes = Bytes.of_string payload in
        if Journal_platform.is_environment_event bytes
        then (
          match Journal_platform.decode_environment_event bytes with
          | Ok snapshot -> send_action (Environment_changed snapshot)
          | Error source -> send_action (Update (fun state ->
              report_decode_error state ~operation:"decodeEnvironment" source, Effect.ignore)))
        else Effect.run (apply_platform bytes))
    | None -> ()
  in
  let platform_response payload =
    match !current_app with
    | Some { pump; send_action; _ } ->
      let bytes = Bytes.of_string payload in
      if Bytes.length bytes >= 8
      then (
        let tag = Bytes.get_uint16_le bytes 6 in
        Journal_pump.enqueue pump (fun () ->
          send_action (Platform_response (tag, Ok bytes))))
      else Journal_pump.enqueue pump (fun () ->
        send_action (Update (fun state ->
          report_ui_error state ~operation:"decodePlatformResponse" ~phase:"native", Effect.ignore)))
    | None -> ()
  in
  let platform_failure payload =
    match !current_app with
    | Some { pump; send_action; fail_platform; running; _ } ->
      (match Journal_bridge.decode_platform_failure payload with
       | Some(tag,reason,scope) -> fail_platform tag reason scope
       | None -> Journal_pump.enqueue pump (fun () ->
           if !running then send_action(Update(fun state ->
             report_ui_error state ~operation:"decodePlatformFailure" ~phase:"native",Effect.ignore))))
    | None -> ()
  in
  let dispose () =
    latest_patch := "";
    (match !current_app with
     | Some context -> dispose_context context
     | None -> ());
    !latest_patch
  in
  let root_node () =
    match !current_app with
    | Some { app; _ } -> Lui_app.root_node app
    | None -> 0
  in
  { Journal_bridge.init
  ; dispatch
  ; extension_event
  ; pump
  ; platform_event
  ; platform_response
  ; platform_failure
  ; dispose
  ; root_node
  }
;;

module For_testing = struct
  type detail_action =
    | Append
    | Attach_file
    | Open_block of string
    | Delete_block of string
    | Load_more of string
    | Retry
    | Submit of string
    | Task_intent of string

  let ignore_dispatch native = { native; send = (fun _ -> ()) }

  let timeline_media_row ~routes ~graph_generation entry dispatch =
    let state =
      { initial_state with
        routes
      ; graph_state = { initial_state.graph_state with generation = graph_generation }
      }
    in
    Journal_row.view
      ~render_media:
        (row_media_label
           ~store:(Journal_media_view.Store.create ())
           state
           (ignore_dispatch dispatch))
      entry
  ;;

  let detail_page ~routes ~write_enabled on_action =
    let send = function
      | Detail_action (_, Open_append) -> on_action Append
      | Detail_action (_, Detail_open id) -> on_action (Open_block id)
      | Detail_action (_, Detail_delete id) -> on_action (Delete_block id)
      | Detail_action (_, Detail_more id) -> on_action (Load_more id)
      | Detail_action (_, Detail_retry) -> on_action Retry
      | Detail_action (_, Detail_task_intent source) -> on_action (Task_intent source)
      | _ -> ()
    in
    detail_page
      ~media_store:(Journal_media_view.Store.create ())
      ~state:{ initial_state with routes; write_enabled }
      ~on_scroll_completed:(Ui.Event.Handler.create (fun _ -> ()))
      { send; native = Ui.Event.Handler.create (fun _ -> ()) }
  ;;

  let read_block_entropy = read_block_entropy
  let with_block_identity = with_block_identity

  let favorites_page result =
    let module F = Journal_routes.Favorites in
    let { F.next; effects } = F.step (initial_favorites ~graph_generation:1) (Select true) in
    let { F.next = favorites; _ } = F.step next (F.loaded (List.hd effects) result) in
    let handler = Ui.Event.Handler.create ~name:"root-visual-fixture" (fun _ -> ()) in
    timeline_page
      ~status_name:(task_status_name initial_state)
      ~account_user_id:None
      ~header_signal:None
      ~timeline_store:None
      ~on_region:(fun _ -> ())
      ~render_source:(render_source initial_state)
      ~render_title:(render_title initial_state)
      ~render_row_media:
        (row_media_label
           ~store:(Journal_media_view.Store.create ())
           initial_state
           (ignore_dispatch handler))
      ~platform:"ios"
      ~graph_generation:1
      ~on_scroll_completed:handler
      ~destination:Journal_routes.Favorites
      ~favorites
      ~on_select_destination:handler
      ~on_favorites_visible_range:handler
      ~on_favorites_retry:handler
      ~timeline_state:(initial_timeline ~today:20260908)
      ~current_day:None
      ~loading:false
      ~graph_error:None
      ~sync_error:None
      ~sync_phase:(Some Graph_service.Connecting)
      ~day_presentation:(fun _ -> None)
      ~capture_enabled:false
      ~on_capture_event:(ignore_dispatch handler)
      ~capture_expanded:None
      ~on_scroll_down:None
      ~on_visible_range:handler
      ~on_retry_day:handler
      ~on_open_block:handler
      ~on_open_code:handler
      ~on_open_favorite:handler
      ~delete_enabled:false
      ~actions_enabled:false
      ~interaction_enabled:true
      ~on_status:handler
      ~on_delete:handler
      ~on_copy:handler
      ~on_copy_reference:handler
      ~on_copy_favorite:handler
      ~on_copy_favorite_reference:handler
      ~error_info_available:true
      ~on_error_info:handler
      ~account_menu_available:true
      ~filters:initial_state.filters
      ~on_account_action:(ignore_dispatch handler)
      ~cache_reset_available:false
    |> fun page ->
    V.Navigation_stack.create ~title:"" ~on_path_change:handler ~path:[] page
  ;;

  let app_with_service
        ?on_client
        ?defer_host_apply
        ?on_view_region
        ?on_platform_request
        ?calendar_sampler
        service
    =
    let calendar_sampler = Option.map (fun sampler () -> sampler) calendar_sampler in
    create ?on_client ?defer_host_apply ?on_view_region ?on_platform_request
      ?calendar_sampler ~allow_test_token_challenges:true ~service ()
  ;;
end

let native_hooks = create ~service:Graph_service.service ()
