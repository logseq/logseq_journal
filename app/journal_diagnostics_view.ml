module Ui = Journal_view
module V = Ui.View
module Graph_service = Logseq_db_worker_lui.Logseq_db_worker_lui_service
module Admission_refresh = Journal_admission_refresh
module Presentation = Journal_page_layout

type props =
  { snapshot : Graph_service.snapshot option
  ; graph : Logseq_db_worker.graph_state
  ; admission : Journal_admission_refresh.observation
  ; diagnostics : Graph_service.diagnostics option
  ; application_errors : (string * string) list
  ; offline : (Journal_asset_policy.offline * Journal_asset_policy.offline) option
  ; uploads : Journal_uploads.row list
  }

let diagnostic_rows (diagnostics : Graph_service.diagnostics) =
  List.concat_map
    (fun (group : Graph_service.diagnostic_group) -> group.entries)
    diagnostics.groups
;;

module Log = Journal_diagnostic_log

let sync_phase_name = Log.sync_phase_name
let startup_phase_name = Log.startup_phase_name
let graph_phase_name = Log.graph_phase_name

let phase_rows ~snapshot ~(graph : Logseq_db_worker.graph_state) =
  let sync, startup =
    match snapshot with
    | None -> "Not available", "Not available"
    | Some snapshot ->
      let startup = Journal_startup.derive ~snapshot ~graph in
      sync_phase_name snapshot.sync_phase, startup_phase_name startup.phase
  in
  [ "Sync phase", sync; "Startup phase", startup; "Graph phase", graph_phase_name graph.phase ]
;;

let worker_rows (graph : Logseq_db_worker.graph_state) =
  [ "Worker graph UUID",
    Option.fold ~none:"Not available"
      ~some:Logseq_db_types.Graph_types.Uuid.to_string graph.graph_id
  ; "Worker graph generation", string_of_int graph.generation
  ]
;;

let last_error snapshot =
  Option.bind snapshot (fun (snapshot : Graph_service.snapshot) -> snapshot.last_error)
;;

let diagnostic_phase_rows ~snapshot ~graph =
  phase_rows ~snapshot ~graph
  @ worker_rows graph
  @ Option.fold ~none:[] ~some:(fun message -> [ "Last error", message ]) (last_error snapshot)
;;

let format_bytes bytes =
  let bytes = max 0 bytes in
  let format_scaled divisor suffix =
    if bytes mod divisor = 0
    then Printf.sprintf "%d %s" (bytes / divisor) suffix
    else Printf.sprintf "%.1f %s" (Float.of_int bytes /. Float.of_int divisor) suffix
  in
  if bytes < 1024
  then Printf.sprintf "%d B" bytes
  else if bytes < 1024 * 1024
  then format_scaled 1024 "KB"
  else format_scaled (1024 * 1024) "MB"
;;

let admission_rows observation =
  let values =
    match (observation : Admission_refresh.observation) with
    | Available inspection ->
      [ Printf.sprintf "%d / %d" inspection.active_records inspection.maximum_records
      ; Printf.sprintf
          "%s / %s"
          (format_bytes inspection.active_bytes)
          (format_bytes inspection.maximum_bytes)
      ; format_bytes inspection.protected_wire_bytes
      ; format_bytes inspection.retained_origin_evidence_bytes
      ]
    | Loading -> List.init 4 (fun _ -> "Loading")
    | Unavailable -> List.init 4 (fun _ -> "Not available")
  in
  List.combine
    [ "Outbox records"; "Outbox bytes"; "Protected payload"; "Origin evidence" ]
    values
;;

let download_status (status : Journal_asset_policy.offline) =
  let files = Printf.sprintf "%d of %d attachments available offline" status.ready status.total in
  match status.enumeration with
  | Inactive -> "Waiting for attachment status"
  | Disabled -> "Automatic downloads are off"
  | Enumerating -> files ^ ". Scanning attachments."
  | Paused -> files ^ ". Waiting for capacity."
  | Failed -> files ^ ". Could not discover all attachments."
  | Complete when status.total = 0 -> "No managed attachments in this scope"
  | Complete when status.ready = status.total -> files
  | Complete when status.failed > 0 -> files ^ ". Some downloads need attention."
  | Complete -> files ^ ". Downloads pending."
;;

let secondary value =
  V.text ~style:(Ui.Style.Text_style.create ~foreground:Secondary ()) value
;;

let detail (label, value) =
  V.column ~spacing:4. ~alignment:Leading
    [ secondary label; V.text value |> V.text_selection ~enabled:true ]
;;

let section title rows =
  Presentation.section title [ V.column ~spacing:12. ~alignment:Leading rows ]
;;

let metric (label, value) = Presentation.labeled label (V.text value)

let phases ~snapshot ~(graph : Logseq_db_worker.graph_state) ~on_logs =
  let status =
    match snapshot with
    | None ->
      [ "Sync and startup", "Not available"; "Graph phase", graph_phase_name graph.phase ]
    | Some _ -> phase_rows ~snapshot ~graph
  in
  let logs =
    V.Navigation_link.create
      ~activation_id:"journal-diagnostics-logs"
      ~on_activate:on_logs
      ~label:(V.label ~title:(V.text "Logs") ~icon:(V.symbol ~name:"doc.text" ()) ())
      ()
    |> V.frame ~min_height:44.
    |> V.with_test_id (Ui.Test_id.string "journal-diagnostics-logs")
  in
  Presentation.section "Phases" (List.map metric status @ [ logs ])
;;

let overlay_db admission =
  let rows =
    match (admission : Admission_refresh.observation) with
    | Loading -> [ V.loading ~message:"Checking outbox…" () ]
    | Unavailable -> [ secondary "Outbox status unavailable" ]
    | Available _ -> List.map metric (admission_rows admission)
  in
  section "Overlay DB" rows
;;

let attachment_transfers ~(graph : Logseq_db_worker.graph_state) ~offline ~uploads ~on_retry =
  let downloads =
    match offline with
    | Some (recent, favorites) ->
      [ detail ("Recent journals", download_status recent)
      ; detail ("Favorites", download_status favorites)
      ]
    | None ->
      [ secondary
          (if graph.phase = Graph_open then "Waiting for attachment status" else "Waiting for a graph")
      ]
  in
  let upload_row (row : Journal_uploads.row) =
    let id = Logseq_db_types.Graph_types.Uuid.to_string row.upload_id in
    let status =
      if row.busy
      then V.row ~spacing:8. [ V.progress (); secondary row.message ]
      else secondary row.message
    in
    let retry =
      if row.retry
      then
        [ V.button
            ~on_press:(on_retry row.upload_id)
            ~child:(V.text "Retry")
            ()
          |> V.semantics ~properties:(Ui.Semantics.create ~label:("Retry upload: " ^ row.title) ())
          |> V.with_test_id (Ui.Test_id.string ("journal-upload-retry:" ^ id))
        ]
      else []
    in
    V.column ~spacing:4. ~alignment:Leading (V.text row.title :: status :: retry)
    |> V.with_test_id (Ui.Test_id.string ("journal-upload:" ^ id))
  in
  let uploads =
    match uploads with
    | [] -> []
    | rows -> secondary "Uploads" :: List.map upload_row rows
  in
  section "Attachment transfers" (downloads @ uploads)
;;

let view { snapshot; graph; admission; diagnostics; application_errors; offline; uploads }
      ~on_retry ~on_logs ~on_close =
  let errors, details =
    match diagnostics with
    | None -> [], []
    | Some diagnostics ->
      diagnostics.groups
      |> List.filter (fun (group : Graph_service.diagnostic_group) -> group.entries <> [])
      |> List.partition (fun (group : Graph_service.diagnostic_group) ->
        group.title = "Needs attention" || String.ends_with ~suffix:" errors" group.title)
  in
  let group_section (group : Graph_service.diagnostic_group) =
    section group.title (List.map detail group.entries)
  in
  let latest =
    match last_error snapshot with
    | Some message when not (List.exists (fun (group : Graph_service.diagnostic_group) ->
        List.exists (fun (_, value) -> String.equal value message) group.entries) errors) ->
      [ section "Last error" [ V.text message |> V.text_selection ~enabled:true ] ]
    | _ -> []
  in
  let problems =
    latest
    @ List.map group_section errors
    @ (match application_errors with
       | [] -> []
       | rows -> [ section "Application errors" (List.map detail rows) ])
  in
  Presentation.form
    ([ phases ~snapshot ~graph ~on_logs ]
     @ problems
     @ List.map group_section details
     @ [ overlay_db admission
       ; attachment_transfers ~graph ~offline ~uploads ~on_retry
       ; section "Worker" (List.map detail (worker_rows graph))
       ])
  |> Presentation.dismiss_toolbar
       ~test_id:"journal-diagnostics-close"
       ~on_close
  |> V.Body.with_test_id (Ui.Test_id.string "journal-diagnostics-dialog-page")
;;

let log_day_picker (page : Log.page) ~on_load =
  let choices = List.mapi (fun index day -> Int64.of_int (index + 1), day) page.days in
  let on_select = Ui.Event.Handler.create (function
    | Ui.Event.Payload.Int64 id ->
      Option.iter (fun day -> on_load (Log.Day day)) (List.assoc_opt id choices)
    | _ -> ())
  in
  let items =
    List.map (fun (id, day) ->
      V.Menu.action ~id ~title:day ?icon:(if day = page.day then Some "checkmark.circle" else None) ())
      choices
  in
  V.buttons
    ~actions:
      [ V.buttons_menu_action ~label:("Log date, " ^ page.day) ~icon:"calendar"
          ~text:page.day ~on_select items ]
    ()
  |> V.with_test_id (Ui.Test_id.string "journal-log-date")
;;

let log_entry (entry : Log.entry) =
  let time = String.sub entry.timestamp 11 12 in
  let source = V.text ~style:(Ui.Style.Text_style.create ~font_weight:Semi_bold ()) entry.source in
  let level = if entry.level = "error" then [ V.text "Error" ] else [] in
  let heading = V.row ~spacing:8. (level @ [ source; V.spacer (); secondary time ]) in
  V.column ~alignment:Leading ~spacing:4.
    [ heading; V.text entry.message |> V.text_selection ~enabled:true ]
;;

let logs result ~on_load ~on_back =
  let load query = Ui.Event.Handler.create (fun _ -> on_load query) in
  let refresh =
    match result with
    | Some (Log.Page page) when List.nth_opt page.days 0 <> Some page.day -> Log.Day page.day
    | _ -> Log.Latest
  in
  let content =
    match result with
    | None -> [ V.loading ~message:"Loading logs…" () ]
    | Some Log.Unavailable -> [ V.text "Could not read logs. Tap Refresh to try again." ]
    | Some Log.Empty -> [ V.text "No logs available for the last 7 days." ]
    | Some (Log.Page page) ->
      let notice show message = if show then [ secondary message ] else [] in
      [ V.row [ log_day_picker page ~on_load; V.spacer (); secondary "Last 7 days" ] ]
      @ notice page.incomplete "Some events could not be saved."
      @ notice page.skipped "Some damaged entries were skipped."
      @ notice (page.entries = [] && not page.skipped) "No entries on this date."
      @ List.map log_entry page.entries
      @ (match page.older with
         | None -> []
         | Some query ->
           [ V.button ~on_press:(load query) ~child:(V.text "Older entries") ()
             |> V.with_test_id (Ui.Test_id.string "journal-log-older") ])
  in
  let toolbar_button id placement title icon on_press =
    V.button ~style:Plain ~on_press
      ~child:(V.label ~title:(V.text title) ~icon:(V.symbol ~name:icon ()) ()) ()
    |> V.with_test_id (Ui.Test_id.string id)
    |> V.Toolbar.item ~key:(Ui.Key.string id) ~placement
  in
  Presentation.form content
  |> V.Body.toolbar
       ~items:
         [ toolbar_button "journal-log-back" Cancellation_action "Diagnostics" "chevron.left" on_back
         ; toolbar_button "journal-log-refresh" Primary_action "Refresh" "arrow.clockwise" (load refresh)
         ]
  |> V.Body.with_test_id (Ui.Test_id.string "journal-logs-page")
;;
