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

let phases ~snapshot ~graph =
  match snapshot with
  | None -> "Not available", "Not available"
  | Some (snapshot : Graph_service.snapshot) ->
    let startup = Journal_startup.derive ~snapshot ~graph in
    sync_phase_name snapshot.sync_phase, startup_phase_name startup.phase
;;

let phase_rows ~snapshot ~(graph : Logseq_db_worker.graph_state) =
  let sync, startup = phases ~snapshot ~graph in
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

module Native = struct
  type overview =
    { sync : string
    ; startup : string
    ; graph : string
    ; pending : int option
    ; hasProblems : bool
    ; hasTransfers : bool
    ; uploadCount : int
    }
  [@@deriving to_yojson]

  type logs =
    { day : string option
    ; days : string list
    ; text : string
    ; notices : string list
    ; older : bool
    ; loading : bool
    }
  [@@deriving to_yojson]

  type props =
    { mode : string
    ; overview : overview option
    ; logs : logs option
    }
  [@@deriving to_yojson]

  let chrome =
    Ui.Native_widget.Extension.create
      ~kind_id:(Journal_ids.Native_widget.Kind_id.of_int 2103)
      ~encode_props:(fun props ->
        props_to_yojson props |> Yojson.Safe.to_string |> Bytes.of_string)
      ~decode_event:(fun ~event_id bytes ->
        match Journal_ids.Native_widget.Event_id.to_int event_id, Bytes.to_string bytes with
        | 1, "overview" -> Ok `Overview
        | 1, "logs" -> Ok `Logs
        | 1, "older" -> Ok `Older
        | 1, day when String.length day = 10 -> Ok (`Day day)
        | _ -> Error "Unknown diagnostics event")
      ()
  ;;
end

let page ~overview ~logs ~children ~on_event ~on_close ~on_refresh =
  let button id placement title icon on_press =
    V.button ~style:Plain ~on_press
      ~child:(V.label ~title:(V.text title) ~icon:(V.symbol ~name:icon ()) ()) ()
    |> V.with_test_id (Ui.Test_id.string id)
    |> V.Toolbar.item ~key:(Ui.Key.string id) ~placement
  in
  let id = if Option.is_some logs then "journal-logs-page" else "journal-diagnostics-dialog-page" in
  let close = button "journal-diagnostics-close" Cancellation_action "Close" "xmark" on_close in
  let refresh =
    match on_refresh with
    | None -> []
    | Some action ->
      let id, label =
        if Option.is_some logs then "journal-log-refresh", "Refresh"
        else "journal-outbox-refresh", "Refresh outbox"
      in
      [ button id Primary_action label "arrow.clockwise" action ]
  in
  Ui.Native_widget.widget Native.chrome
    ~props:{ mode = "diagnostics"; overview; logs } ~on_event ~children ()
  |> V.Body.static
  |> V.Body.toolbar ~items:(close :: refresh)
  |> V.Body.with_test_id (Ui.Test_id.string id)
;;

let view { snapshot; graph; admission; diagnostics; application_errors; offline; uploads }
      ~on_retry ~on_logs ~on_refresh ~on_close =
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
  let sync, startup = phases ~snapshot ~graph in
  let pending =
    match admission with
    | Available inspection when inspection.active_records > 0 -> Some inspection.active_records
    | _ -> None
  in
  let overview : Native.overview =
    { sync; startup; graph = graph_phase_name graph.phase; pending
    ; hasProblems = problems <> []
    ; hasTransfers = Option.is_some offline || uploads <> []
    ; uploadCount = List.length uploads
    }
  in
  let details =
    List.map group_section details
    @ [ overlay_db admission; section "Worker" (List.map detail (worker_rows graph)) ]
  in
  let children =
    [ V.column ~spacing:12. ~alignment:Leading problems
    ; attachment_transfers ~graph ~offline ~uploads ~on_retry
    ; V.column ~spacing:12. ~alignment:Leading details
    ]
  in
  let on_refresh = if graph.phase = Graph_open then Some on_refresh else None in
  page ~overview:(Some overview) ~logs:None ~children ~on_close ~on_refresh
    ~on_event:(function `Logs -> on_logs () | _ -> ())
;;

let log_line (entry : Log.entry) =
  Printf.sprintf "%s %-5s %-7s %s"
    (String.sub entry.timestamp 11 8) (String.uppercase_ascii entry.level) entry.source entry.message
;;

let logs result ~on_load ~on_back ~on_close =
  let empty : Native.logs =
    { day = None; days = []; text = ""; notices = []; older = false; loading = false }
  in
  let logs, older =
    match result with
    | None -> { empty with loading = true }, None
    | Some Log.Unavailable ->
      { empty with notices = [ "Could not read logs. Tap Refresh to try again." ] }, None
    | Some Log.Empty -> { empty with notices = [ "No logs available for the last 7 days." ] }, None
    | Some (Log.Page page) ->
      let notice show message = if show then Some message else None in
      let notices = List.filter_map Fun.id
          [ notice page.incomplete "Some events could not be saved."
          ; notice page.skipped "Some damaged entries were skipped."
          ; notice (page.entries = [] && not page.skipped) "No entries on this date."
          ]
      in
      { Native.day = Some page.day; days = page.days; notices; loading = false
      ; text = String.concat "\n" (List.map log_line page.entries)
      ; older = Option.is_some page.older
      }, page.older
  in
  let refresh =
    match logs.day with
    | Some day when List.nth_opt logs.days 0 <> Some day -> Log.Day day
    | _ -> Log.Latest
  in
  let on_event = function
    | `Overview -> on_back ()
    | `Day day when List.mem day logs.days -> on_load (Log.Day day)
    | `Older -> Option.iter on_load older
    | _ -> ()
  in
  page ~overview:None ~logs:(Some logs) ~children:[] ~on_event ~on_close
    ~on_refresh:(Option.map (fun _ -> Ui.Event.Handler.create (fun _ -> on_load refresh)) result)
;;
