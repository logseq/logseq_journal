module Ui = Journal_view
module V = Ui.View
module L = Lui_elements

let body ?(child = false) ?quoted title =
  if String.trim (Journal_model.Title.plain title) = "" then V.column []
  else Journal_header.bounded_text ~child ?quoted title
;;

let status_badge ?(status_name = fun status -> Journal_model.status_name status) block =
  let status = Journal_model.task_state block in
  if status = No_status
  then []
  else
    [ L.column
        ~cross:`start
        ~padding_horizontal:6
        ~padding_vertical:2
        ~background:"#839B7F16"
        ~corner_radius:5
        [ L.text
            ~value:(status_name status)
            ~style_class:"caption"
            ~foreground:"secondary"
            []
        ]
    ]
;;

let metadata_row = function
  | [] -> []
  | children -> [ V.of_lui (L.row ~gap:8 ~cross:`start children) ]
;;

let reactions block =
  match Journal_model.reactions block with
  | [] -> []
  | reactions ->
    let reaction (item : Logseq_db_types.Graph_types.reaction_summary) =
      `Assoc [ "emojiID", `String item.emoji_id; "count", `Int item.count ]
    in
    let payload =
      Yojson.Safe.to_string
        (`Assoc [ "mode", `String "reactions"; "reactions", `List (List.map reaction reactions) ])
    in
    [ V.of_lui
        (Journal_lui_native.mount ~payload ~children:[] Journal_lui_native.chrome_identifier) ]
;;

let bot_background block body =
  if Journal_model.bot_authored block
  then V.of_lui
    (L.column ~cross:`start ~grow:1. ~padding_horizontal:8 ~padding_vertical:6
      ~background:"#839B7F26" ~corner_radius:8 [ Ui.mount body ])
  else body
;;

let metadata ?status_name block =
  let tags =
    match Journal_model.tag_titles block with
    | [] -> []
    | titles ->
      [ L.text
          ~value:(String.concat "  " (List.map (fun title -> "#" ^ title) titles))
          ~grow:1.
          ~style_class:"caption"
          ~foreground:"secondary"
          []
      ]
  in
  metadata_row (status_badge ?status_name block @ tags)
;;

let view
      ?status_name
      ?(creator_name = fun _ _ -> None)
      ?(render_source = Fun.id)
      ?render_title
      ?on_open
      ?on_open_code
      ?(actions_enabled = true)
      ~render_media
      (entry : Journal_graph_projection.timeline_entry)
  =
  let block = entry.block in
  let id = Journal_model.id block in
  let time = Journal_time.format_hh_mm (Journal_model.creation_time block) in
  let is_thumbnail_asset file_type =
    Option.fold ~none:false ~some:Journal_media_view.is_thumbnail_type file_type
  in
  let thumbnail_children, text_children =
    List.partition
      (fun (summary : Journal_graph_projection.child_summary) ->
         is_thumbnail_asset summary.asset_file_type)
      (* Guard the public renderer before any partition/source/media work. *)
      (List.take 3 entry.child_summaries)
  in
  let thumbnail_children =
    List.map
      (fun (summary : Journal_graph_projection.child_summary) ->
         summary.block_id, Option.get summary.asset_file_type)
      thumbnail_children
  in
  let thumbnail_children =
    match Journal_model.asset_file_type block with
    | Some file_type when is_thumbnail_asset (Some file_type) ->
      (id, file_type) :: thumbnail_children
    | _ -> thumbnail_children
  in
  let render source = match render_title with
    | Some render -> render source
    | None -> Journal_model.Title.render ~reference_style:Bracketed (render_source source) in
  let source = Journal_model.source block in
  let thumbnail = is_thumbnail_asset (Journal_model.asset_file_type block) in
  let code =
    if thumbnail
    then None
    else
      Journal_header.code_block
        ?on_open:
          (match on_open_code with
           | Some handler when actions_enabled ->
             Some (fun () -> Ui.Event.Handler.Private.invoke handler (Ui.Event.Payload.Text id))
           | _ -> None)
        block
  in
  let label =
    match code with
    | Some card -> card
    | None ->
      if thumbnail then body []
      else body ~quoted:(Journal_model.has_tag block ~name:"quote") (render source)
  in
  let content =
    V.column
      ~spacing:8.
      ~alignment:Leading
      (label :: (metadata_row (status_badge ?status_name block) @ reactions block))
  in
  let preview_labels =
    [ render_media ~title:source ~root:id ~image_children:thumbnail_children content
      |> bot_background block ]
  in
  let preview_labels =
    preview_labels
    @ List.map
        (fun (summary : Journal_graph_projection.child_summary) ->
           render_media
             ~title:summary.source
             ~root:summary.block_id
             ~image_children:[]
             (body ~child:true (render summary.source)))
        text_children
  in
  let creator_id =
    Journal_model.creator_id (Journal_model.properties block)
    |> Option.map Logseq_db_types.Graph_types.Uuid.to_string
  in
  let fields =
    [ "mode", `String "timeline-row"; "text", `String time
    ; "tags", `List (List.map (fun tag -> `String tag) (Journal_model.tag_titles block)) ]
    @ (match code, on_open with
       | Some _, Some _ -> [ "enabled", `Bool actions_enabled ]
       | _ -> [])
  in
  let on_event =
    match code, on_open with
    | Some _, Some handler when actions_enabled ->
      Some (fun (event : Journal_lui_native.event) ->
        if String.equal event.payload "open-block"
        then Ui.Event.Handler.Private.invoke handler (Ui.Event.Payload.Text id))
    | _ -> None
  in
  let content = Ui.mount (V.column ~spacing:12. ~alignment:Leading preview_labels) in
  let details = L.scoped (fun (context : Lui_ui.ui_context) ->
    let creator =
      Option.bind creator_id (fun id ->
        Option.map (fun name -> id, name) (creator_name context id))
    in
    let payload, payload_signal =
      match creator with
      | None -> Yojson.Safe.to_string (`Assoc fields), None
      | Some (id, name) ->
        let encode name =
          Yojson.Safe.to_string
            (`Assoc (("creator", `Assoc [ "id", `String id; "name", `String name ]) :: fields))
        in
        let payload_signal = Signal.map encode name in
        Signal.on_dispose context.ui_scope (fun () -> Signal.dispose_signal payload_signal);
        encode (Signal.sample name), Some payload_signal
    in
    Journal_lui_native.mount
      ~payload ?payload_signal ~children:[ content ] ?on_event Journal_lui_native.chrome_identifier)
  in
  let label =
    V.column ~spacing:12. ~alignment:Leading [ V.of_lui details ]
    |> V.with_test_id (Ui.Test_id.string ("journal-row-label:" ^ id))
  in
  match code, on_open with
  | None, Some on_open ->
    Journal_native_collection.open_link ~enabled:actions_enabled ~on_open ~id label
  | Some _, Some _ ->
    (* Use the same row insets as the navigation link while leaving taps to the code card. *)
    V.of_lui (L.list_item [ Ui.mount label ])
  | _ -> label
;;
