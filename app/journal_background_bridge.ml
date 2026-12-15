module Background = Logseq_db_worker_lui.Journal_background
module Cognito = Logseq_db_worker_lui.Journal_cognito_session
module Service = Logseq_db_worker_lui.Logseq_db_worker_lui_service
module Filter = Journal_timeline_filter.Timeline_filter
module Uuid = Logseq_db_types.Graph_types.Uuid

external wakeup : unit -> unit = "journal_ml_background_wakeup"
external log_finished : unit -> unit = "journal_ml_background_log_finished"
external cutoff : unit -> int64 = "journal_ml_unread_cutoff"
external update : string -> unit = "journal_ml_unread_update"

let publish owner since roots =
  let roots = Rrbvec.map (fun id -> `String (Uuid.to_string id)) roots |> Rrbvec.to_list in
  update (Yojson.Safe.to_string (`Assoc
    ["owner", owner; "since", `Intlit (Int64.to_string since); "roots", `List roots]))
;;

let graph_page_key (scope : Service.asset_scope) =
  Journal_ids.graph_page_key ~account:scope.account.account_generation
    ~graph:scope.graph_id ~generation:scope.graph_generation
;;

let unsaved_or_selected_filter = ref None

let set_unread_filter context =
  unsaved_or_selected_filter := Option.map (fun (scope, _, criteria) ->
    graph_page_key scope, criteria) context;
  publish `Null (cutoff ()) Rrbvec.empty
;;

let unread_request (scope : Service.asset_scope) ~today ~criteria =
  let owner = `String (graph_page_key scope) in
  let since_ms = cutoff () in
  if since_ms = 0L then (publish owner since_ms Rrbvec.empty; None)
  else
    let start time = match Journal_filter_date.resolve_days time ~today with
      | Some (day, _) -> day
      | None -> 0 in
    let from_day = max (start (Filter.preset Past_14_days)) (start (Filter.time criteria)) in
    Some (Service.Get_timeline_unread
      { scope; from_day; through_day = today; since_ms
      ; tags = Filter.tags criteria; statuses = Filter.statuses criteria },
      publish owner since_ms)
;;

let background_unread preferences (scope : Service.asset_scope) =
  let saved () =
    let key = String.lowercase_ascii (Uuid.to_string scope.graph_id) in
    match List.assoc_opt key preferences with
    | Some (`String text) ->
      (match Timeline_filter_preferences.decode text with
       | Ok preferences -> Filter.applied (Result.get_ok (Filter.initial preferences))
       | Error _ -> Filter.all)
    | _ -> Filter.all in
  let criteria = match !unsaved_or_selected_filter with
    | Some (key, criteria) when key = graph_page_key scope -> criteria
    | _ -> saved () in
  match Journal_calendar.Sampler.sample (Journal_calendar.Sampler.create ()) with
  | Error _ -> None
  | Ok calendar ->
    let today = Journal_calendar.local_day calendar in
    unread_request scope ~today ~criteria
;;

let controller = ref None

let start payload =
  let _, payload = Journal_asset_settings.unwrap_startup payload in
  let preferences, payload = Timeline_filter_preferences.unwrap_startup payload in
  let _, payload = Journal_platform.Share_inbox.unwrap_startup payload in
  match Journal_startup.decode (Bytes.of_string payload) with
  | Error _ -> -1
  | Ok config ->
    match !controller with
    | Some (previous, _) -> if previous = config then 1 else -2
    | None ->
      match Background.start ~unread:(background_unread preferences)
          ~service:Service.service ~config ~cognito:Cognito.production
          ~load_binding:Cognito.load_background_binding ~wakeup () with
      | Ok background -> controller := Some (config, background); 1
      | Error "worker.session.incompatibleConfiguration" -> -2
      | Error _ -> -3
;;

let deliver task_id =
  Option.exists (fun (_, t) -> Background.deliver t ~task_id) !controller
;;

let wake_delay = function
  | Background.No_wake -> -1
  | After_seconds seconds -> seconds
;;

let expire task_id =
  match Option.bind !controller (fun (_, t) -> Background.expire t ~task_id) with
  | Some wake -> wake_delay wake
  | None -> -2
;;

let recommended_wake_delay () =
  Option.fold ~none:(-1) ~some:(fun (_, t) -> wake_delay (Background.recommended_next_wake t))
    !controller
;;

(* Keep the fixed protocol in journal_background_bridge.h in sync. *)
let reason_code : Background.reason -> int = function
  | Completed -> 1
  | Foreground_active -> 2
  | Authentication_required -> 3
  | Unlock_required -> 4
  | Storage_unavailable -> 5
  | Ineligible -> 6
  | System_expired -> 7
  | Deadline_elapsed -> 8
  | Revoked -> 9
  | Busy -> 10
  | Worker_unavailable -> 11
  | Local_restore_failed -> 12
;;

let background_event task_id code detail executor_start_ms main_delay_ms power_mode thermal
    : Journal_diagnostic_log.background_event option =
  let device : Journal_diagnostic_log.device_state = { low_power = (power_mode = 1); thermal } in
  match code with
  | -1 -> Some (Triggered device)
  | -2 -> Some Revoked
  | -3 ->
    let progress = Option.bind !controller (fun (_, t) -> Background.active_progress t ~task_id) in
    let executor_start_ms = if executor_start_ms < 0 then None else Some executor_start_ms in
    Some (Expired { elapsed_ms = detail; executor_start_ms; main_delay_ms; device; progress })
  | -4 -> Some Busy
  | -5 -> Some Overloaded
  | -6 -> Some Unavailable_executor
  | -7 -> Some Invalid_configuration
  | -8 -> Some Startup_unavailable
  | -9 -> Some Delivery_rejected
  | -10 -> Some (Submitted detail)
  | -11 -> Some (Submission_failed detail)
  | -12 -> Some Registration_failed
  | -13 -> Some No_wake
  | -14 -> Some (Pending_on_return (Some detail, device))
  | -15 -> Some (Pending_on_return (None, device))
  | -16 -> Some (Kept_pending detail)
  | -17 -> Some Previous_wake_date_missing
  | -18 -> Some Refresh_denied
  | -19 -> Some Refresh_restricted
  | code ->
    List.find_opt (fun reason -> reason_code reason = code)
      [ Completed; Foreground_active; Authentication_required; Unlock_required
      ; Storage_unavailable; Ineligible; System_expired; Deadline_elapsed; Revoked
      ; Busy; Worker_unavailable; Local_restore_failed
      ]
    |> Option.map (fun reason ->
      let failure = Option.bind !controller (fun (_, t) -> Background.worker_failure t ~task_id) in
      Journal_diagnostic_log.Outcome (reason, detail, failure))
;;

let record_background =
  let module Log = Journal_diagnostic_log in
  let writer = ref None in
  fun directory task_id code detail executor_start_ms main_delay_ms low_power thermal ->
    match background_event task_id code detail executor_start_ms main_delay_ms low_power thermal with
    | None -> log_finished ()
    | Some event ->
      let log =
        match !writer with
        | Some log -> log
        | None ->
          let log = Log.create ~directory ~clock:Unix.gettimeofday in
          writer := Some log;
          log
      in
      let graph_id =
        Option.bind !controller (fun (_, t) -> Background.target_graph t ~task_id)
      in
      Log.record ~over:log_finished ?graph_id log (Background_sync (task_id, event))
;;

let pump () =
  Option.bind !controller (fun (_, t) ->
    Background.pump t;
    Option.map (fun (outcome : Background.outcome) ->
      outcome.task_id, outcome.success, reason_code outcome.reason, wake_delay outcome.next_wake)
      (Background.take_outcome t))
;;

let register () =
  Callback.register "journal_ocaml_background_log" record_background;
  Callback.register "journal_ocaml_background_start" start;
  Callback.register "journal_ocaml_background_deliver" deliver;
  Callback.register "journal_ocaml_background_expire" expire;
  Callback.register "journal_ocaml_background_wake_delay" recommended_wake_delay;
  Callback.register "journal_ocaml_background_pump" pump
;;
