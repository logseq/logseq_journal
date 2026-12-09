module Graph_service = Logseq_db_worker_lui.Logseq_db_worker_lui_service
module Ui = Journal_view

module Context = struct
  type t =
    | Journals
    | Favorites

  let journals = Journals
  let favorites = Favorites

  let semantics_label = function
    | Journals -> "Journals"
    | Favorites -> "Favorites"
  ;;
end

module V = Ui.View

let test_id id view = V.with_test_id (Ui.Test_id.string id) view

module Json = struct
  type props =
    { mode : string; title : string option [@default None]; connecting : bool option [@default None]; controls : bool option [@default None]
    ; text : string option [@default None]; id : string option [@default None]; level : int option [@default None]
    ; canChoose : bool option [@default None]; loading : bool option [@default None]; initial : bool option [@default None]; active : bool option [@default None]; value : float option [@default None]; message : string option [@default None]
    ; composerOpen : bool option [@default None]; visible : bool option [@default None]; captureAvailable : bool option [@default None] }
  [@@deriving yojson]
end

let props ~mode ?title ?connecting ?controls ?text ?id ?level ?canChoose ?loading ?initial ?active ?value ?message ?composerOpen ?visible ?captureAvailable () : Json.props =
  { mode; title; connecting; controls; text; id; level; canChoose; loading; initial; active; value; message; composerOpen; visible; captureAvailable }
;;

let chrome =
  Ui.Native_widget.Extension.create
    ~kind_id:(Journal_ids.Native_widget.Kind_id.of_int 2103)
    ~encode_props:(fun props -> Json.props_to_yojson props |> Yojson.Safe.to_string |> Bytes.of_string)
    ~decode_event:(fun ~event_id bytes ->
      match Journal_ids.Native_widget.Event_id.to_int event_id, Bytes.to_string bytes with
      | 1, "journals" -> Ok `Journals
      | 1, "favorites" -> Ok `Favorites
      | 1, "choose-graph" -> Ok `Choose_graph
      | 1, "capture" -> Ok `Capture
      | 1, "scroll-down" -> Ok `Scroll_down
      | _ -> Error "Unknown Journal chrome event")
    ()
;;

let feedback_with_visibility ?visible_signal ~key ~top ~visible ~compact ~expanded body =
  V.of_lui
    (Lui_elements.edge_inset
       ~key:(Ui.Key.to_string key) ~edge:(if top then `top else `bottom)
       ~visible ?visible_signal ~gap:0 ~grow:1.0 ~background:"bar"
       [ Lui_elements.stack ~grow:1.0 [ Ui.mount (V.Body.Private.to_widget body) ]
       ; Lui_elements.view_that_fits ~orientation:`horizontal
           (* Empty candidates still need their own node so the native fit
              preference retains compact before expanded. *)
           [ Ui.mount (V.column [ compact ]); Ui.mount (V.column [ expanded ]) ]
       ])
  |> V.Body.static
;;

let feedback ~key ~top ~visible ~compact ~expanded body =
  feedback_with_visibility ~key ~top ~visible ~compact ~expanded body
;;

let graph_picker ~leading ~controls body =
  Ui.Native_widget.widget chrome
    ~key:(Ui.Key.string "graph-picker-chrome")
    ~props:(props ~mode:"graph-picker" ~connecting:false ~controls:true ())
    ~on_event:(fun _ -> ())
    ~children:[V.Body.Private.to_widget body; controls; V.column []; leading] ()
  |> V.Body.static
;;

let date_header ?relative_label ~title () =
  Ui.Native_widget.widget
    chrome
    ~props:(props ~mode:"header" ~title ?text:relative_label ())
    ~on_event:(fun _ -> ())
    ~children:[]
    ()
;;

let startup ?on_choose ~loading ~initial ~active ?value ~message action =
  Ui.Native_widget.widget chrome
    ~key:(Ui.Key.string "journal-startup-surface")
    ~props:(props ~mode:"startup" ~canChoose:(Option.is_some on_choose) ~loading ~initial ~active ~message ?value ())
    ~on_event:(function `Choose_graph -> Option.iter (fun choose -> choose ()) on_choose | _ -> ()) ~children:[V.column [action]] () |> V.Body.static
;;

let capture_control ~enabled ~on_capture =
  V.buttons
    ~actions:
      [ V.buttons_action
          ~label:"Capture"
          ~icon:"square.and.pencil"
          ~on_press:
            (Ui.Event.Handler.create (fun payload ->
               if enabled () then Ui.Event.Handler.Private.invoke on_capture payload))
          ()
      ]
    ()
  |> V.semantics ~properties:(Ui.Semantics.create ~label:"Capture" ())
;;

let bottom_controls ~key ~controls body =
  V.of_lui
    (Lui_elements.edge_inset ~key ~edge:`bottom ~gap:0 ~grow:1.0
       ~padding_horizontal:16 ~padding_vertical:8
       [ Lui_elements.stack ~grow:1.0 [ Ui.mount (V.Body.Private.to_widget body) ]
       ; Ui.mount controls ])
  |> V.Body.static
;;

(* The same wire representation drives bounded previews and unbounded Detail. *)
let title_text ~mode ?id ~level ?max_lines ?(quoted = false) ?on_reference title =
  let fields = ["mode", `String mode; "text", `String (Journal_model.Title.plain title);
    "runs", Journal_model.Title.to_yojson title; "level", `Int level]
    @ Option.to_list (Option.map (fun id -> "id", `String id) id)
    @ Option.to_list (Option.map (fun n -> "maxLines", `Int n) max_lines)
    @ (if quoted then ["quoted", `Bool true] else []) in
  let on_event =
    Option.map (fun open_reference (event : Journal_lui_native.event) ->
      if List.exists (fun (run : Journal_model.Title.run) ->
           run.reference = Some event.payload) title
      then open_reference event.payload) on_reference
  in
  V.of_lui (Journal_lui_native.mount ?key:(Option.map (fun id -> "detail-label:" ^ id) id)
    ~payload:(Yojson.Safe.to_string (`Assoc fields)) ~children:[] ?on_event
    Journal_lui_native.chrome_identifier)
;;

let detail_text ?title ?quoted ?on_reference ~id ~depth text =
  title_text ~mode:"detail-text" ~id ~level:(min 2 depth) ?quoted ?on_reference
    (match title with
     | Some title -> title
     | None -> Journal_model.Title.render ~reference_style:Bracketed text)
;;

let bounded_text ?quoted ?max_lines ~child title =
  title_text ~mode:"bounded-text" ~level:(if child then 1 else 0)
    ~max_lines:(Option.value max_lines ~default:(if child then 2 else 4)) ?quoted title
;;

let code_language block =
  List.find_map
    (fun (property : Logseq_db_types.Graph_types.property_summary) ->
      match property.ident, property.values with
      | "logseq.property.code/lang", [ String_value value ] ->
        let value = String.trim value in
        if value = "" then None else Some value
      | _ -> None)
    (Journal_model.properties block)
;;

let code_block ?on_open block =
  if Journal_model.has_tag block ~name:"code" then
    let language = Option.map (fun value -> "language", `String value) (code_language block) in
    let code =
      `Assoc (("text", `String (Journal_model.source block)) :: Option.to_list language)
    in
    let payload = Yojson.Safe.to_string (`Assoc
      ([ "mode", `String "code-block"; "code", code
       ; "quoted", `Bool (Journal_model.has_tag block ~name:"quote") ]
       @ (match on_open with Some _ -> [ "expandable", `Bool true ] | None -> []))) in
    let on_event =
      Option.map (fun open_code (event : Journal_lui_native.event) ->
        if String.equal event.payload "open" then open_code ()) on_open
    in
    Some (V.of_lui
      (Journal_lui_native.mount ~key:("code-block:" ^ Journal_model.id block)
        ~payload ~children:[] ?on_event Journal_lui_native.chrome_identifier))
  else None
;;

let detail_row ~depth body =
  let depth = max 0 (min 9 depth) in
  (* Keep real depth visible, reducing each step so deep text retains width.
     Typography is independently capped by detail_text. *)
  let inset =
    if depth <= 2 then depth * 16
    else 32 + (min 4 depth - 2) * 8 + max 0 (depth - 4) * 5
  in
  V.of_lui
    (Lui_elements.column ~gap:0 ~cross:`start ~grow:1.0
       ~margin_left:inset ~margin_top:(if depth = 1 then 16 else 4)
       ~margin_bottom:4 [ Ui.mount body ])
;;

let detail
      ?(platform = "")
      ?on_scroll_down
      ?(scroll_visible = true)
      ?(title = "")
      ?(capture_available = true)
      ~capture_enabled
      ~on_capture
      ~copy_enabled
      ~on_copy
      ~copy_feedback
      body
  =
  let capture =
    capture_control ~enabled:(fun () -> capture_enabled) ~on_capture
    |> test_id "journal-detail-capture-open"
  in
  let options =
    V.buttons ~actions:
      [ V.buttons_menu_action ~label:"Block options" ~icon:"ellipsis"
          ~on_select:(Ui.Event.Handler.create (function
            | Ui.Event.Payload.Int64 1L when copy_enabled ->
              Ui.Event.Handler.Private.invoke on_copy Ui.Event.Payload.Unit
            | _ -> ()))
          [ V.Menu.action ~id:1L ~title:"Copy" ~icon:"doc.on.doc" ~enabled:copy_enabled () ] ] ()
  in
  let content =
    Ui.Native_widget.widget
      chrome
      ~key:(Ui.Key.string "journal-detail-header")
      ~props:(props ~mode:"detail" ~title ())
      ~on_event:(fun _ -> ())
      ~children:[ V.Body.Private.to_widget body; options ]
      ()
    |> V.Body.static
  in
  match platform, on_scroll_down with
  | "ios", Some on_scroll_down ->
    let invoke handler = Ui.Event.Handler.Private.invoke handler Ui.Event.Payload.Unit in
    Ui.Native_widget.widget
      chrome
      ~key:(Ui.Key.string "journal-detail-native-bottom-bar")
      ~props:
        (props
           ~mode:"detail-bottom-bar"
           ~controls:capture_enabled
           ~captureAvailable:capture_available
           ~visible:scroll_visible
           ?text:copy_feedback
           ())
      ~on_event:(function
        | `Capture -> if capture_enabled then invoke on_capture
        | `Scroll_down -> invoke on_scroll_down
        | `Journals | `Favorites | `Choose_graph -> ())
      ~children:[ V.Body.Private.to_widget content ]
      ()
    |> V.Body.static
  | _ ->
    bottom_controls
      ~key:"journal-detail-bottom-controls"
      ~controls:(V.row ~spacing:16.
        ((match copy_feedback with
          | None -> V.spacer ()
          | Some message ->
            V.text message |> V.semantics ~properties:(Ui.Semantics.create ~live_region:true ()) )
         :: V.spacer ()
         :: (if capture_available then [ capture ] else [])))
      content
;;

type account_action =
  | Open_settings
  | Open_diagnostics
  | Switch_graph
  | Open_feature_demos
  | Request_local_cache_reset
  | Sign_out

type presentation =
  { sync_phase : Graph_service.sync_phase option
  ; sync_error : string option
  ; error_available : bool
  ; local_deletion_available : bool
  ; capture_enabled : bool
  ; composer_open : bool
  ; scroll_visible : bool
  }

let sync_active = function
  | Some (Graph_service.Connecting | Pulling | Submitting) -> true
  | Some (Offline | Current | Paused | Failed) | None -> false
;;

let view_impl
      ~presentation_signal
      ~key
      ~platform
      ~context
      ~sync_phase
      ~sync_error
      ~on_error_info
      ~on_account_action
      ~local_deletion_available
      ~filter_control
      ~on_journals
      ~on_favorites
      ~on_capture
      ~scroll_visible
      ~on_scroll_down
      ~capture_enabled
      ~capture_expanded
      ~body
  =
  let initial =
    match presentation_signal with
    | Some signal -> Signal.sample signal
    | None ->
      { sync_phase
      ; sync_error
      ; error_available = Option.is_some on_error_info
      ; local_deletion_available
      ; capture_enabled
      ; composer_open = false
      ; scroll_visible
      }
  in
  let dynamic ~equal build =
    match presentation_signal with
    | None -> build initial
    | Some signal ->
      V.of_lui
        (Lui_elements.stack
           [ Lui_elements.dyn
               ~equal
               (fun presentation -> Journal_view.mount (build presentation))
               signal
           ])
  in
  let reactive_widget ?key ?(on_event = fun _ -> ()) ~props_for ~children () =
    match presentation_signal with
    | None ->
      Ui.Native_widget.widget
        chrome
        ?key
        ~props:(props_for initial)
        ~on_event
        ~children
        ()
    | Some source ->
      V.of_lui (Lui_elements.scoped (fun context ->
        let props_signal = Signal.map props_for source in
        Signal.on_dispose context.Lui_ui.ui_scope (fun () ->
          Signal.dispose_signal props_signal);
        Journal_view.mount
          (Ui.Native_widget.widget
             chrome
             ?key
             ~props:(props_for initial)
             ~props_signal
             ~on_event
             ~children
             ())))
  in
  let cluster_for presentation =
    let _ = presentation.local_deletion_available in
    let on_error_info = if presentation.error_available then on_error_info else None in
    let account_action =
      Option.map
        (fun dispatch ->
           let actions =
             [ ( 5L
               , "Settings"
               , "gearshape"
               , Open_settings
               , V.Button_role.Normal )
             ; 1L, "Diagnostics", "stethoscope", Open_diagnostics, V.Button_role.Normal
             ; ( 2L
               , "Switch graph"
               , "arrow.triangle.2.circlepath"
               , Switch_graph
               , V.Button_role.Normal )
             ]
             @ (match context with
                | Context.Journals ->
                  [ 6L, "Feature Demos", "play.rectangle", Open_feature_demos, V.Button_role.Normal ]
                | Context.Favorites -> [])
             @ [ ( 4L
                 , "Sign out"
                 , "rectangle.portrait.and.arrow.right"
                 , Sign_out
                 , V.Button_role.Normal )
               ]
           in
           V.buttons_menu_action
             ~label:"Options"
             ~icon:(Journal_symbols.name Journal_symbols.Account)
             ~on_select:
               (Ui.Event.Handler.create (function
                  | Ui.Event.Payload.Int64 id ->
                    List.find_opt (fun (candidate, _, _, _, _) -> candidate = id) actions
                    |> Option.iter (fun (_, _, _, action, _) -> dispatch action)
                  | _ -> ()))
             (List.map
                (fun (id, title, symbol, _, role) ->
                   V.Menu.action ~id ~role ~title ~icon:symbol ())
                actions))
        on_account_action
    in
    let error_action =
      Option.map
        (fun on_press ->
           V.buttons_action
             ~label:"Error info"
             ~icon:(Journal_symbols.name Journal_symbols.Error)
             ~on_press
             ())
        on_error_info
    in
    (* The error and account chrome controls fuse into one capsule: error leads
     so the account menu stays the trailing glyph. *)
    let cluster =
      match Option.to_list error_action @ Option.to_list account_action with
      | [] -> None
      | actions ->
        let view = V.buttons ~actions () in
        let view =
          if Option.is_some error_action
          then
            view
            |> V.help ~message:"Inspect application errors"
            |> test_id "journal-error-info-button"
          else view
        in
        let view =
          if Option.is_some account_action
          then
            view
            |> V.semantics
                 ~properties:
                   (Ui.Semantics.create
                      ~label:"Options"
                      ~hint:
                        (match context with
                         | Context.Journals ->
                           "Settings, diagnostics, graph, feature demos and account actions"
                         | Context.Favorites ->
                           "Settings, diagnostics, graph and account actions")
                      ~role:Button
                      ())
            |> test_id "journal-account-menu-button"
          else view
        in
        Some view
    in
    cluster
  in
  let cluster =
    dynamic
      ~equal:(fun left right ->
        left.error_available = right.error_available
        && left.local_deletion_available = right.local_deletion_available)
      (fun presentation ->
        let account_controls = Option.to_list (cluster_for presentation) in
        match filter_control with
        | None -> V.column account_controls
        | Some filter -> V.row ~spacing:8. (filter :: account_controls))
  in
  let controls presentation =
    Option.is_some filter_control || Option.is_some on_account_action
    || (presentation.error_available && Option.is_some on_error_info)
  in
  let capture =
    (* buttons has no disabled state — guard the handler instead. *)
    capture_control
      ~enabled:(fun () ->
        match presentation_signal with
        | None -> initial.capture_enabled
        | Some signal -> (Signal.sample signal).capture_enabled)
      ~on_capture
    |> test_id "journal-capture-open"
  in
  let destinations =
    V.buttons
      ~actions:
        [ V.buttons_action
            ~label:"Journals"
            ~icon:(Journal_symbols.name Journal_symbols.Journals)
            ~on_press:on_journals
            ()
        ; V.buttons_action
            ~label:"Favorites"
            ~icon:(Journal_symbols.name Journal_symbols.Favorites)
            ~on_press:on_favorites
            ()
        ]
      ()
  in
  let sync_feedback =
    dynamic
      ~equal:(fun left right ->
        left.sync_phase = right.sync_phase && left.sync_error = right.sync_error)
      (fun presentation ->
         let sync_phase = presentation.sync_phase
         and sync_error = presentation.sync_error in
         V.column
           ~spacing:4.
           [ (if context = Context.Favorites && sync_phase = Some Graph_service.Connecting
              then
                V.loading ~message:"Connecting" ()
                |> test_id "journal-header-sync-progress"
              else V.empty ())
           ; (match sync_error with
              | None -> V.empty ()
              | Some text ->
                V.text text
                |> V.text_selection ~enabled:true
                |> test_id "journal-sync-error")
           ]
         |> V.padding ~insets:(Ui.Layout.Edge_insets.all 8.))
  in
  let body =
      let visible presentation =
        (context = Context.Favorites && presentation.sync_phase = Some Graph_service.Connecting)
        || Option.is_some presentation.sync_error
      in
      let wrap ?visible_signal () =
        feedback_with_visibility ?visible_signal ~key ~top:true
          ~visible:(visible initial) ~compact:sync_feedback ~expanded:sync_feedback body
      in
      (match presentation_signal with
       | None -> wrap ()
       | Some source ->
         V.of_lui (Lui_elements.scoped (fun context ->
           let visible_signal = Signal.map visible source in
           Signal.on_dispose context.Lui_ui.ui_scope (fun () ->
             Signal.dispose_signal visible_signal);
           Ui.mount (V.Body.Private.to_widget (wrap ~visible_signal ()))))
         |> V.Body.static)
  in
  let body = body |> V.Body.with_test_id (Ui.Test_id.string "journal-root-navigation") in
  let body =
    reactive_widget
      ~key
      ~props_for:(fun presentation ->
        props ~mode:"page" ?title:(match context with Journals -> None | Favorites -> Some "Favorites")
          ?message:presentation.sync_error
          ~connecting:(sync_active presentation.sync_phase)
          ~controls:(controls presentation) ()) (* Keep absent slots mounted so the native child indexes stay stable. *)
      ~children:
        [ V.Body.Private.to_widget body
        ; cluster
        ; dynamic
            ~equal:(fun left right ->
              sync_active left.sync_phase = sync_active right.sync_phase)
            (fun presentation ->
               V.column
                 [ (if sync_active presentation.sync_phase
                    then
                      V.progress ~style:Circular ()
                      |> V.semantics
                           ~properties:(Ui.Semantics.create ~label:"Syncing" ())
                      |> test_id "journal-header-sync-progress"
                    else V.empty ())
                 ])
        ]
      ()
    |> test_id "journal-floating-chrome"
    |> V.Body.static
  in
  if platform = "ios" then
    match capture_expanded with
    | Some _ -> body
    | None ->
      reactive_widget
        ~key:(Ui.Key.string "journal-native-bottom-bar")
        ~props_for:(fun presentation ->
          props ~mode:"bottom-bar" ~active:(context = Context.Favorites)
            ~controls:presentation.capture_enabled ~composerOpen:presentation.composer_open
            ~visible:presentation.scroll_visible ())
        ~on_event:(fun action ->
          let invoke handler =
            Ui.Event.Handler.Private.invoke handler Ui.Event.Payload.Unit
          in
          match action with
          | `Journals -> invoke on_journals
          | `Choose_graph -> ()
          | `Favorites -> invoke on_favorites
          | `Capture ->
            let current = Option.fold ~none:initial ~some:Signal.sample presentation_signal in
            if context = Context.Journals && current.capture_enabled then invoke on_capture
          | `Scroll_down -> Option.iter invoke on_scroll_down)
        ~children:[ V.Body.Private.to_widget body ]
        ()
      |> V.Body.static
  else
    bottom_controls
      ~key:"journal-bottom-controls"
      ~controls:
        (V.row ~spacing:16.
           ([ destinations; V.spacer () ]
            @ (match context, on_scroll_down with
               | Context.Journals, Some on_scroll_down when scroll_visible ->
                 [ V.buttons
                     ~actions:
                       [ V.buttons_action
                           ~label:"Jump downward in journal"
                           ~icon:"arrow.down.to.line"
                           ~on_press:on_scroll_down
                           ()
                       ]
                     ()
                   |> V.semantics
                        ~properties:(Ui.Semantics.create ~label:"Jump downward in journal" ())
                 ; capture ]
               | Context.Journals, Some _ | Context.Journals, None -> [ capture ]
               | Context.Favorites, _ -> []))
         |> test_id "journal-bottom-controls")
      body
;;

let view
      ~key
      ~platform
      ~context
      ~sync_phase
      ~sync_error
      ~on_error_info
      ~on_account_action
      ~local_deletion_available
      ~filter_control
      ~on_journals
      ~on_favorites
      ~on_capture
      ~scroll_visible
      ~on_scroll_down
      ~capture_enabled
      ~capture_expanded
      ~body
  =
  view_impl
    ~presentation_signal:None
    ~key
    ~platform
    ~context
    ~sync_phase
    ~sync_error
    ~on_error_info
    ~on_account_action
    ~local_deletion_available
    ~filter_control
    ~on_journals
    ~on_favorites
    ~on_capture
    ~scroll_visible
    ~on_scroll_down
    ~capture_enabled
    ~capture_expanded
    ~body
;;

let reactive_view
      ~presentation_signal
      ~key
      ~platform
      ~context
      ~sync_phase
      ~sync_error
      ~on_error_info
      ~on_account_action
      ~local_deletion_available
      ~filter_control
      ~on_journals
      ~on_favorites
      ~on_capture
      ~scroll_visible
      ~on_scroll_down
      ~capture_enabled
      ~capture_expanded
      ~body
  =
  view_impl
    ~presentation_signal:(Some presentation_signal)
    ~key
    ~platform
    ~context
    ~sync_phase
    ~sync_error
    ~on_error_info
    ~on_account_action
    ~local_deletion_available
    ~filter_control
    ~on_journals
    ~on_favorites
    ~on_capture
    ~scroll_visible
    ~on_scroll_down
    ~capture_enabled
    ~capture_expanded
    ~body
;;

let graph_pages ~payload_signal ~on_event ~children =
  V.of_lui (Journal_lui_native.mount ~key:"journal-graph-pages"
    ~payload:(Signal.sample payload_signal) ~payload_signal ~children
    ~on_event:(fun event->on_event event.Journal_lui_native.payload)
    Journal_lui_native.chrome_identifier)
;;

let timeline_host ~owner content =
  let payload=Yojson.Safe.to_string (`Assoc
    ["mode",`String "timeline-host";"ownerID",`String owner]) in
  V.of_lui (Journal_lui_native.mount ~key:("timeline-host:" ^ owner)
    ~payload ~children:[Ui.mount content] Journal_lui_native.chrome_identifier)
;;
