module Ui = Journal_view
module V = Ui.View

type kind = Capture | Append

type assets = { camera : bool }
type bot_page = Logseq_db_types.Graph_types.bot_page

type props =
  { kind : kind
  ; capture : Journal_capture.t
  ; saving : bool
  ; enabled : bool
  ; error : string option
  ; assets : assets option
  ; bots : (bot_page Rrbvec.t, string) result option
  ; retry : bool
  ; reuse_draft : bool
  ; image_editing : bool
  }

type action =
  | Edit of Ui.Event.Payload.text_edit
  | Toggle_task of bool
  | Save
  | Retry
  | Reuse_draft
  | Close
  | Select_bot of bot_page option
  | Reload_bots
  | Open_bots
  | Bot_page of int
  | Close_bots
  | Attach of Journal_asset_import.source
  | Remove_attachment of string
  | Edit_attachment of string

let scope = function Capture -> "journal-capture" | Append -> "journal-append"
let title = function Capture -> "New journal entry" | Append -> "Append a block"

let live_region_text value =
  V.text value
  |> V.semantics ~properties:(Ui.Semantics.create ~label:value ~live_region:true ())
;;

let can_submit ~capture ~saving ~enabled =
  enabled
  && (not saving)
  && Journal_capture.can_save capture
;;

let bot_page_size = 100

(* Bounded by the maximum supported bot catalog (10,000 bots = 100 pages). *)
let max_bot_pages = 100

let bot_page_count pages =
  let length = Rrbvec.length pages in
  if length = 0 then 0 else (length + bot_page_size - 1) / bot_page_size
;;

let clamp_bot_page pages page =
  max 0 (min page (max 0 (bot_page_count pages - 1)))
;;

let bot_page_options pages ~page =
  let length = Rrbvec.length pages in
  if length = 0
  then []
  else (
    let page = clamp_bot_page pages page in
    let start = page * bot_page_size in
    let count = min bot_page_size (length - start) in
    let rec collect index acc =
      if index < 0
      then acc
      else collect (index - 1) (Rrbvec.nth pages (start + index) :: acc)
    in
    collect (count - 1) [])
;;

let can_select_bot { enabled; saving; capture; _ } =
  enabled && (not saving) && not (Journal_capture.retry_identity_locked capture)
;;

let resolve_bot_choice ~bots (choice : bot_page option) =
  match choice with
  | None -> Some None
  | Some (selected : bot_page) ->
    (match bots with
     | Some (Ok pages) ->
       let rec find index =
         if index >= Rrbvec.length pages
         then None
         else (
           let candidate : bot_page = Rrbvec.nth pages index in
           if candidate.uuid = selected.uuid
           then Some (Some candidate)
           else find (index + 1))
       in
       find 0
     | None | Some (Error _) -> None)
;;

let editable_image_card ~key ~path ~title ~on_edit ~on_remove =
  let module L = Lui_elements in
  let name = if String.trim title = "" then "Attachment" else title in
  (* The aspect-fit image is decorative and never pressable: aspect-fill
     overflowed its clipped 120pt card and intercepted the adjacent card's
     remove control. A bounded 120pt native button over the image owns the
     Edit action, with the 44pt remove target later in overlay order above
     it. Locked cards use the shared LUI composer_attachment read-only preview
     with disabled remove instead. *)
  L.column
    ~key
    ~width:120
    ~gap:0
    ~accessibility_identifier:("composer-attachment:" ^ key)
    [ L.overlay
        ~width:120
        ~height:120
        ~corner_radius:20
        ~background:"secondary"
        [ L.file_image
            ~path
            ~max_pixel_size:384
            ~fit:`fit
            ~width:120
            ~height:120
            ~corner_radius:20
            []
        ; L.button
            ~text:"Edit"
            ~foreground:"transparent"
            ~width:120
            ~height:120
            ~variant:`ghost
            ~background:"transparent"
            ~label:("Edit " ^ name)
            ~accessibility_identifier:("composer-attachment-edit:" ^ key)
            ~on_press:(fun _ -> on_edit ())
            []
        ; L.align
            `top_trailing
            (L.overlay
               ~width:44
               ~height:44
               [ L.column
                   ~width:44
                   ~height:44
                   ~main:`center
                   ~cross:`center
                   [ L.box
                       ~width:28
                       ~height:28
                       ~background:"#00000066"
                       ~corner_radius:14
                       []
                   ]
               ; L.icon_button
                   ~icon:`x
                   ~size:`sm
                   ~width:44
                   ~height:44
                   ~variant:`ghost
                   ~background:"transparent"
                   ~foreground:"white"
                   ~disabled:false
                   ~label:("Remove " ^ name)
                   ~accessibility_identifier:("composer-attachment-remove:" ^ key)
                   ~on_press:(fun _ -> on_remove ())
                   []
               ])
        ]
    ]
;;

let content { kind; capture; saving; enabled; error; assets; bots; retry; reuse_draft; image_editing } ~on_action =
  let scope = scope kind in
  let title = title kind in
  let ignored = Ui.Event.Handler.create (fun _ -> ()) in
  let can_submit = can_submit ~capture ~saving ~enabled in
  let task_selected = Journal_capture.task_state capture <> Journal_model.No_status in
  let asset_task_locked =
    Journal_capture.retry_identity_locked capture
    && Option.is_some (Journal_capture.asset_import capture)
  in
  let task_disabled = (not enabled) || saving || asset_task_locked in
  let task =
    (* Native disabled state keeps a frozen or saving Task capsule visibly
       and semantically unavailable instead of silently ignoring presses. *)
    V.of_lui
      (Lui_elements.icon_button
         ~label:"Task"
         ~icon:(`app (if task_selected then "checkmark-circle" else "circle"))
         ~variant:`ghost ~foreground:"foreground" ~size:`icon
         ~width:44 ~height:44 ~disabled:task_disabled
         ~on_press:(fun _ ->
            if not task_disabled then on_action (Toggle_task (not task_selected)))
         [])
    |> V.with_test_id (Ui.Test_id.string (scope ^ "-task"))
  in
  let attach =
    match assets with
    | None -> []
    | Some assets ->
      let disabled =
        not (enabled && (not saving) && Journal_capture.can_attach capture)
      in
      (* The shared buttons composite has no disabled state. Native leaf buttons
         retain the same glass capsule and 44-point hit areas. *)
      let action ~label ~icon source =
        Lui_elements.icon_button
          ~label ~icon:(`app icon) ~variant:`ghost ~size:`icon
          ~foreground:"foreground" ~width:44 ~height:44 ~disabled
          ~on_press:(fun _ -> if not disabled then on_action (Attach source))
          []
      in
      [ V.of_lui
          (Lui_elements.button_group ~gap:0 ~height:44 ~background:"glass"
             ~corner_radius:999
             ([ action ~label:"Files" ~icon:"doc" Journal_asset_import.Files
              ; action ~label:"Photos" ~icon:"photo" Journal_asset_import.Photos ]
              @ if assets.camera then
                  [ action ~label:"Camera" ~icon:"camera" Journal_asset_import.Camera ]
                else []))
        |> V.with_test_id (Ui.Test_id.string (scope ^ "-attach"))
      ]
  in
  let pending = Journal_capture.pending_attachments capture in
  let attachments =
    match pending with
    | [] -> None
    | _ ->
      Some
        (V.of_lui
           (Lui_elements.row
              ~gap:8
              (List.map
                 (fun staged ->
                    let key = Journal_asset_import.staged_token staged in
                    let disabled =
                      (not enabled) || saving || Journal_capture.retry_identity_locked capture
                    in
                    let on_remove () =
                      if Option.is_some assets && not disabled then
                        on_action (Remove_attachment key)
                    in
                    if
                      (not disabled)
                      && image_editing && kind = Capture
                      && Journal_asset_import.staged_editable_image staged
                    then
                      editable_image_card
                        ~key
                        ~path:(Journal_asset_import.staged_path staged)
                        ~title:(Journal_asset_import.staged_title staged)
                        ~on_edit:(fun () ->
                          if Option.is_some assets then
                            on_action (Edit_attachment key))
                        ~on_remove
                    else
                      Lui_element_combine.composer_attachment
                        ~disabled
                        ~key
                        ~path:(Journal_asset_import.staged_path staged)
                        ~title:(Journal_asset_import.staged_title staged)
                        ~file_type:(Journal_asset_import.staged_type staged)
                        ~on_remove:(fun _ -> on_remove ())
                        ())
                 pending)))
  in
  let selected_bot = Journal_capture.bot_page capture in
  let bot =
    match kind with
    | Append -> []
    | Capture ->
      let can_select = enabled && not saving && not (Journal_capture.retry_identity_locked capture) in
      let is_selected (page : bot_page) =
        Option.exists (fun (selected : bot_page) -> selected.uuid = page.uuid) selected_bot
      in
      let on_select = Ui.Event.Handler.create ~name:"journal-action" (function
        | Ui.Event.Payload.Int64 0L when can_select -> on_action (Select_bot None)
        | Ui.Event.Payload.Int64 id when can_select && id > 0L ->
          (match bots with
           | Some (Ok pages) when id <= Int64.of_int (Rrbvec.length pages) ->
             let page = Rrbvec.nth pages (Int64.to_int (Int64.pred id)) in
             on_action (Select_bot (Some page))
           | Some (Error _) when id = 1L -> on_action Reload_bots
           | None | Some _ -> ())
        | _ -> ()) in
      let menu choices =
        V.buttons ~actions:[ V.buttons_menu_action ~label:"Bot" ~icon:"robot" ~on_select choices ] ()
        |> V.with_test_id (Ui.Test_id.string (scope ^ "-bot"))
      in
      let choices_with_clear choices =
        match selected_bot with
        | None -> choices
        | Some _ -> V.Menu.action ~id:0L ~title:"No bot" ~enabled:can_select () :: choices
      in
      match bots with
      | None ->
        [ menu (choices_with_clear [ V.Menu.action ~id:1L ~title:"Loading bots…" ~enabled:false () ]) ]
      | Some (Error _) ->
        [ menu
            (choices_with_clear
               [ V.Menu.action ~id:1L ~title:"Retry loading bots" ~enabled:can_select () ])
        ]
      | Some (Ok pages) when Rrbvec.is_empty pages ->
        [ menu (choices_with_clear [ V.Menu.action ~id:1L ~title:"No bots found" ~enabled:false () ]) ]
      | Some (Ok pages) when Rrbvec.length pages <= bot_page_size ->
        let choices =
          Rrbvec.mapi
            (fun index (page : bot_page) ->
               V.Menu.action ~id:(Int64.of_int (index + 1)) ~title:page.title
                 ?icon:(if is_selected page then Some "checkmark.circle" else None)
                 ~enabled:can_select ())
            pages
          |> Rrbvec.to_list
        in
        [ menu (choices_with_clear choices) ]
      | Some (Ok _) ->
        [ V.of_lui
            (Lui_elements.icon_button
               ~label:"Bot"
               ~icon:(`app "robot")
               ~variant:`ghost
               ~foreground:"foreground"
               ~size:`icon
               ~width:44
               ~height:44
               ~disabled:(not can_select)
               ~on_press:(fun _ -> if can_select then on_action Open_bots)
               [])
          |> V.with_test_id (Ui.Test_id.string (scope ^ "-bot"))
        ]
  in
  let feedback =
    let messages =
      Option.to_list error
      @ (Option.map (fun (page : bot_page) -> "Bot: " ^ page.title) selected_bot |> Option.to_list)
      @ if List.length pending >= Journal_capture.attachment_limit then
          [ "9 attachments maximum. Remove one to add another." ]
        else []
    in
    let recovery_disabled = (not enabled) || saving in
    let action_button ~id ~label action =
      V.button
        ~enabled:(not recovery_disabled)
        ~on_press:
          (Ui.Event.Handler.create ~name:"journal-action" (fun _ -> on_action action))
        ~child:(V.text label)
        ()
      |> V.with_test_id (Ui.Test_id.string id)
    in
    let controls =
      (if retry then
         [ action_button ~id:(scope ^ "-retry") ~label:"Retry" Retry ]
       else [])
      @ if reuse_draft then
          [ action_button
              ~id:(scope ^ "-reuse-draft")
              ~label:"Use as new draft"
              Reuse_draft
          ]
        else []
    in
    let texts = List.map live_region_text messages in
    match texts, controls with
    | [], [] -> None
    | texts, [] -> Some (V.column texts)
    | texts, controls ->
      Some (V.column (texts @ [ V.row ~spacing:8. controls ]))
  in
  let composer =
    V.composer
      ~key:(Ui.Key.string (scope ^ "-composer"))
      ~accessibility_identifier:(scope ^ "-composer")
      ~autofocus:true
      ~label:title
      ~placeholder:""
      ~session_id:(Journal_capture.session_id capture)
      ~document_revision:(Journal_capture.document_revision capture)
      ~accepted_local_revision:(Journal_capture.accepted_local_revision capture)
      ~value:(Journal_capture.value capture)
      ~send_disabled:(not can_submit)
      ?attachments
      ?feedback
      ~actions:(attach @ [ task ] @ bot)
      ~on_edit:(Ui.Event.Handler.create ~name:"journal-dispatch" (function
        | Ui.Event.Payload.Text_edit edit -> on_action (Edit edit)
        | _ -> ()))
      ~on_submit:ignored
      ~on_send:(Ui.Event.Handler.create ~name:"journal-action" (fun _ -> on_action Save))
      ()
  in
  let heading =
    V.of_lui
      (Lui_elements.text ~value:title ~style_class:"caption semibold"
         ~background:"background" ~corner_radius:12
         ~padding_horizontal:12 ~padding_vertical:4 [])
    |> V.with_test_id (Ui.Test_id.string (scope ^ "-composer-title"))
  in
  let content =
    V.column
      ~alignment:Leading ~spacing:6.
      ([ heading; composer ] @ if saving then [ V.loading ~message:"Saving…" () ] else [])
    |> V.padding ~insets:(Ui.Layout.Edge_insets.all 16.)
  in
  content
;;

let bot_sheet ({ bots; _ } as props) ~page ~on_action =
  let selected_bot = Journal_capture.bot_page props.capture in
  let can_select = can_select_bot props in
  let pages =
    match bots with
    | Some (Ok pages) -> pages
    | None | Some (Error _) -> Rrbvec.empty
  in
  let page_count = bot_page_count pages in
  let page = clamp_bot_page pages page in
  let is_selected (candidate : bot_page) =
    Option.exists (fun (selected : bot_page) -> selected.uuid = candidate.uuid) selected_bot
  in
  let option (choice : bot_page option) =
    let selected, tag, title =
      match choice with
      | Some (candidate : bot_page) ->
        let title =
          if String.trim candidate.title = "" then " " else candidate.title
        in
        is_selected candidate, Logseq_db_types.Graph_types.Uuid.to_string candidate.uuid, title
      | None -> Option.is_none selected_bot, "clear", "No bot"
    in
    let label =
      if selected
      then title ^ ", current bot"
      else
        match choice with
        | None -> "Clear bot"
        | Some _ -> "Set bot to " ^ title
    in
    V.of_lui
      (Lui_elements.list_item
         ~key:("bot:" ^ tag)
         ~disabled:(not can_select)
         ~height:44
         ~padding_horizontal:12
         ~padding_vertical:4
         ~corner_radius:12
         ~separator:`hidden
         ?on_press:
           (if can_select
            then Some (fun _ -> on_action (Select_bot choice))
            else None)
         [ Lui_elements.row ~grow:1.0 ~gap:12
             ([ Lui_elements.text ~value:title ~grow:1.0 ~text_alignment:`start
                  ~style_class:"single-line" [] ]
              @ if selected
                then [ Lui_elements.icon ~name:`check ~foreground:"primary" [] ]
                else []) ])
    |> V.with_test_id (Ui.Test_id.string ("journal-capture-bot-sheet-option:" ^ tag))
    |> V.semantics ~properties:(Ui.Semantics.create ~label ~selected ())
    |> Ui.mount
  in
  let page_choices =
    List.map
      (fun (candidate : bot_page) -> option (Some candidate))
      (bot_page_options pages ~page)
  in
  let jump =
    let jump_pages = min page_count max_bot_pages in
    if jump_pages <= 1
    then []
    else
      let entries =
        List.init jump_pages (fun index ->
          let number = index + 1 in
          V.Menu.action
            ~id:(Int64.of_int number)
            ~title:(Printf.sprintf "Page %d of %d" number page_count)
            ?icon:(if index = page then Some "checkmark.circle" else None)
            ~test_id:(Ui.Test_id.string (Printf.sprintf "journal-capture-bot-sheet-jump:%d" number))
            ())
      in
      let on_select =
        Ui.Event.Handler.create ~name:"journal-action" (function
          | Ui.Event.Payload.Int64 id when id >= 1L && id <= Int64.of_int jump_pages ->
            on_action (Bot_page (Int64.to_int id - 1))
          | _ -> ())
      in
      [ V.buttons
          ~actions:
            [ V.buttons_menu_action
                ~label:"Jump to page"
                ~icon:"chevron.down"
                ~text:(Printf.sprintf "Page %d of %d" (page + 1) page_count)
                ~on_select
                entries
            ]
          ()
        |> V.with_test_id (Ui.Test_id.string "journal-capture-bot-sheet-jump")
        |> Ui.mount
      ]
  in
  let current_title =
    match selected_bot with
    | None -> "Current · No bot"
    | Some (selected : bot_page) -> "Current · " ^ selected.title
  in
  let message =
    match bots with
    | None -> "Loading bots…"
    | Some (Error error) -> error
    | Some (Ok pages) when Rrbvec.is_empty pages -> "No bots found"
    | Some (Ok _) -> ""
  in
  let controls =
    (if String.equal message ""
     then []
     else [ Lui_elements.text ~value:message ~foreground:"secondary" [] ])
    @ (if jump = [] then [] else [ Lui_elements.row ~gap:12 jump ])
    @ [ Lui_elements.card
          ~padding:6
          ~corner_radius:18
          ~border_width:0
          ~background:"secondary"
          [ Lui_elements.column ~cross:`stretch ~gap:0 (option None :: page_choices) ]
      ]
  in
  V.of_lui
    (Lui_elements.scroll ~orientation:`vertical ~padding:20
       [ Lui_elements.column ~cross:`stretch ~gap:18
           ([ Lui_elements.row ~gap:10 ~padding:12 ~background:"secondary" ~corner_radius:12
                [ Lui_elements.text ~value:current_title [] ]
            ]
            @ controls) ])
  |> Journal_page_layout.dismiss_toolbar ~test_id:"journal-capture-bot-close"
       ~on_close:(Ui.Event.Handler.create ~name:"journal-action" (fun _ -> on_action Close_bots))
  |> V.Body.with_test_id (Ui.Test_id.string "journal-capture-bot-sheet-page")
;;

let page ({ kind; capture; saving; enabled; _ } as props) ~on_action =
  let scope = scope kind in
  let can_submit = can_submit ~capture ~saving ~enabled in
  let close =
    V.button
      ~style:Plain
      ~on_press:(Ui.Event.Handler.create ~name:"journal-action" (fun _ -> on_action Close))
      ~child:(V.label ~title:(V.text "Cancel") ~icon:(V.symbol ~name:"xmark" ()) ())
      ()
    |> V.with_test_id (Ui.Test_id.string (scope ^ "-close"))
  in
  content props ~on_action
  |> V.Body.static
  |> V.Body.toolbar
       ~items:
         [ V.Toolbar.item
             ~key:(Ui.Key.string "composer-close")
             ~placement:Cancellation_action
             close
         ; V.Toolbar.item
             ~key:(Ui.Key.string "composer-submit")
             ~placement:Primary_action
             (V.button
                ~enabled:can_submit
                ~on_press:(Ui.Event.Handler.create ~name:"journal-action" (fun _ -> on_action Save))
                ~child:(V.text (if kind = Append then "Add" else "Send"))
                ())
         ]
;;
