module Ui = Journal_view

let open_detail_fixture routes ~block_id ~request_generation =
  let target = Journal_routes.prepare_open routes ~block_id in
  (Journal_routes.Test.step routes (Open_detail (target, request_generation))).next
;;

let route_graph_requests routes event =
  let { Journal_routes.next; effects } = Journal_routes.Test.step routes event in
  let requests =
    List.map (function
      | Journal_routes.Send_graph_request request -> request
      | Discard_staged_attachment _ -> failwith "unexpected route cleanup") effects
  in
  next, requests
;;

let fail format = Printf.ksprintf failwith format

let require condition format =
  Printf.ksprintf (fun message -> if not condition then failwith message) format
;;

let require_ok = function
  | Ok value -> value
  | Error error -> fail "unexpected fixture rejection: %s" error
;;

let block_id = "20000000-0000-4000-a000-000000000001"
let page_id = "20000000-0000-4000-b000-000000000001"
let mutation_id = "20000000-0000-4000-9000-000000000001"

let creation_time =
  Journal_time.create
    ~instant_unix_ms:1_786_237_500_000L
    ~local_day:20260809
    ~local_minute_of_day:545
  |> require_ok
;;

let block
      ?(id = block_id)
      ?parent_id
      ?(source = "Literal #journal @person 👩🏽‍💻")
      ?(task_state = Journal_model.Status "00000002-1827-5820-8200-000000000000")
      ?(child_count = 3)
      ()
  =
  Journal_model.create
    ~id
    ~page_id
    ~journal_day:20260809
    ~parent_id
    ~sibling_order:"000000000001"
    ~source
    ~task_state
    ~child_count
    ~creation_time
    ~revision:"block-4"
    ~last_mutation_id:mutation_id
  |> require_ok
;;

module V = Ui.View
module Wire_nodes = Set.Make (Int)

let track_wire_teardown on_drop =
  let parents = Hashtbl.create 64 in
  let children = Hashtbl.create 64 in
  let children_of node =
    Option.value (Hashtbl.find_opt children node) ~default:Wire_nodes.empty
  in
  let unlink node =
    match Hashtbl.find_opt parents node with
    | None -> ()
    | Some parent ->
      Hashtbl.replace children parent (Wire_nodes.remove node (children_of parent));
      Hashtbl.remove parents node
  in
  let drop node =
    unlink node;
    Wire_nodes.iter (Hashtbl.remove parents) (children_of node);
    Hashtbl.remove children node;
    on_drop node
  in
  let rec detach node =
    Wire_nodes.iter detach (children_of node);
    drop node
  in
  function
  | Lui_protocol.InsertChild (parent, child, _) | MoveChild (parent, child, _) ->
    unlink child;
    Hashtbl.replace parents child parent;
    Hashtbl.replace children parent (Wire_nodes.add child (children_of parent))
  | RemoveChild (parent, child) ->
    if Hashtbl.find_opt parents child = Some parent then unlink child
  | DropNode node -> drop node
  | DetachSubtree node -> detach node
  | _ -> ()
;;

let dropped_wire_nodes ops =
  let dropped = Hashtbl.create 64 in
  let track = track_wire_teardown (fun node -> Hashtbl.replace dropped node ()) in
  List.iter track ops;
  dropped
;;

(* Rendering work has no Runtime reducer owner: this public callback boundary
   verifies bounded source/media work and allocation before a native mount. *)
let test_timeline_media_targets () =
  let run count =
    let summaries =
      List.init count (fun n ->
        { Journal_graph_projection.block_id = Printf.sprintf "visible-child-%d" n
        ; source = Printf.sprintf "Summary %d" n
        ; asset_file_type = None
        })
    in
    let parent = block ~child_count:count () in
    let targets = ref []
    and sources = ref [] in
    let before = Gc.allocated_bytes () in
    ignore
      (Journal_row.view
         ~render_source:(fun source ->
           sources := source :: !sources;
           source)
         ~render_media:(fun ~title:_ ~root ~image_children:_ child ->
           targets := root :: !targets;
           child)
         { Journal_graph_projection.block = parent; child_summaries = summaries }
       : V.t);
    let allocated = Gc.allocated_bytes () -. before in
    count, List.rev !targets, List.rev !sources, allocated
  in
  let observations = List.map run [ 0; 3; 201; 10050 ] in
  List.iter
    (fun (count, targets, sources, _) ->
       require
         (targets
          = block_id :: List.init (min 3 count) (Printf.sprintf "visible-child-%d"))
         "row media rendering visited more than the first three summaries (%d)"
         count;
       require
         (List.length sources = 1 + min 3 count)
         "row resolved hidden summary sources (%d)"
         count)
    observations;
  let allocated count =
    let _, _, _, n = List.find (fun (actual, _, _, _) -> actual = count) observations in
    n
  in
  Printf.printf "bounded row allocations: 3=%.0f, 201=%.0f, 10050=%.0f bytes\n%!"
    (allocated 3) (allocated 201) (allocated 10050);
  require
    (allocated 10050 <= allocated 3 +. 1024.)
    "row allocation grows with hidden summary count (3: %.0f, 10050: %.0f)"
    (allocated 3)
    (allocated 10050)
;;

let test_native_lui_events () =
  let received = ref [] in
  Journal_bridge.register
    { init = (fun _ _ _ -> "")
    ; dispatch =
        (fun event ->
          received := event :: !received;
          "")
    ; extension_event = (fun _ _ _ -> "")
    ; pump = (fun () -> "")
    ; platform_event = (fun _ -> ())
    ; platform_response = (fun _ -> ())
    ; platform_failure = (fun _ -> ())
    ; dispose = (fun () -> "")
    ; root_node = (fun () -> 0)
    };
  ignore (Journal_bridge.scroll_completed 7 42 "unavailable");
  ignore (Journal_bridge.visible_range 8 0 14);
  ignore (Journal_bridge.picked 9 {|{"token":11,"files":[{"name":"日记.md"}]}|});
  require
    (List.rev !received
     = [ Lui_protocol.ScrollCompleted (7, 42, "unavailable")
       ; Lui_protocol.VisibleRange (8, 0, 14)
       ; Lui_protocol.Picked (9, {|{"token":11,"files":[{"name":"日记.md"}]}|})
       ])
    "native LUI events must preserve their node IDs and payloads"
;;

let with_mounted view run =
  let batches = ref [] in
  let backend : Lui_protocol.backend =
    { backend_profile = Lui_protocol.profile IOS SwiftUIHost
    ; apply_batch =
        (fun batch ->
          batches := batch :: !batches;
          true)
    }
  in
  let app =
    Lui_app.create_with_extensions
      backend
      Journal_lui_native.registry
      ()
      (fun () () -> ())
      (fun _ _ _ -> Ui.mount view)
  in
  Fun.protect
    ~finally:(fun () -> ignore (Lui_app.dispose app))
    (fun () ->
       require (Lui_app.start app) "view did not mount";
       ignore (Lui_app.flush app);
       let ops () =
         List.concat_map
           (fun (batch : Lui_protocol.patch_batch) -> batch.ops)
           (List.rev !batches)
       in
       run app ops)
;;

let test_scoped_theme_wire_properties () =
  let tokens =
    [ "accent", Lui_ui.Fixed "#123456"
    ; "foreground", Lui_ui.Adaptive { light = "#112233"; dark = "#ddeeff" }
    ]
  in
  let expected_tokens =
    `Assoc
      [ "accent", `String "#123456"
      ; "foreground", `Assoc [ "light", `String "#112233"; "dark", `String "#ddeeff" ]
      ]
  in
  let cases =
    [ (fun ~data view -> V.theme ~data view), Ui.Theme.Light, "light", tokens
    ; V.Body.theme, Ui.Theme.Dark, "dark", tokens
    ; V.Viewport.Vertical.theme, Ui.Theme.System, "system", []
    ]
  in
  List.iter
    (fun (apply, mode, expected_mode, tokens) ->
       let data = Ui.Theme.create ~mode ~tokens () in
       let view =
         V.column [ V.text "Theme text"; V.divider () |> V.theme ~data ] |> apply ~data
       in
       with_mounted view (fun _ ops ->
         let ops = ops () in
         let scope =
           List.find_map
             (function
               | Lui_protocol.CreateNode (node, Column) -> Some node
               | _ -> None)
             ops
           |> Option.get
         in
         let properties =
           List.filter_map
             (function
               | Lui_protocol.SetProp (node, ((ThemeValue | ThemeMode) as key), value) ->
                 require (node = scope) "theme property reached an unsupported leaf";
                 Some (key, value)
               | _ -> None)
             ops
         in
         require
           (List.assoc_opt Lui_protocol.ThemeMode properties
            = Some (Lui_protocol.StringValue expected_mode))
           "scoped theme mode was dropped";
         match tokens, List.assoc_opt Lui_protocol.ThemeValue properties with
         | [], None -> ()
         | _ :: _, Some (Lui_protocol.StringValue encoded) ->
           require
             (Yojson.Safe.from_string encoded = expected_tokens)
             "fixed/adaptive theme tokens were dropped or changed"
         | _ -> fail "empty defaults or supplied theme tokens were changed"))
    cases
;;

(* Picker label ownership is in the mounted value-control adapter. Reducer
   selection events cannot reveal a missing accessibility label that makes the
   Apple backend reject the batch before presenting the sheet. *)
let test_status_picker_keeps_accessible_group_and_selection () =
  let selections = ref [] in
  let view =
    V.Picker.create
      ~label:"Task status"
      ~style:Inline
      ~selected_id:(Some 1L)
      ~on_select:
        (Ui.Event.Handler.create (function
           | Ui.Event.Payload.Int64 id -> selections := id :: !selections
           | _ -> fail "status choice lost its typed selection"))
      [ V.Picker.option ~id:1L ~label:(V.text "Todo") ()
      ; V.Picker.option ~id:2L ~label:(V.text "Done") ()
      ; V.Picker.option ~id:3L ~enabled:false ~label:(V.text "Clear") ()
      ]
      ()
  in
  with_mounted view (fun app ops ->
    let ops = ops () in
    let group =
      List.find_map
        (function
          | Lui_protocol.CreateNode (node, RadioGroup) -> Some node
          | _ -> None)
        ops
      |> Option.get
    in
    require
      (List.exists
         (function
           | Lui_protocol.SetProp (node, AccessibilityLabel, StringValue "Task status") ->
             node = group
           | _ -> false)
         ops)
      "Task status group lost its accessible name; Apple rejects this value control";
    let radio title =
      List.find_map
        (function
          | Lui_protocol.SetProp (node, TextValue, StringValue value) when value = title
            -> Some node
          | _ -> None)
        ops
      |> Option.get
    in
    let todo = radio "Todo"
    and done_ = radio "Done"
    and clear = radio "Clear" in
    require
      (List.exists
         (function
           | Lui_protocol.SetProp (node, Checked, BoolValue true) -> node = todo
           | _ -> false)
         ops)
      "status Picker lost its current selection";
    require
      (List.exists
         (function
           | Lui_protocol.SetProp (node, Enabled, BoolValue false) -> node = clear
           | _ -> false)
         ops)
      "status Picker lost its disabled option";
    (* Native Radio uses Change for selecting an unchecked option. A false
       ToggleChanged is deselection, not a new status choice. *)
    ignore (Lui_app.dispatch_event app (Lui_protocol.ToggleChanged (todo, false)));
    ignore (Lui_app.flush app);
    require (!selections = []) "radio deselection executed a status choice";
    ignore (Lui_app.dispatch_event app (Lui_protocol.Change done_));
    ignore (Lui_app.flush app);
    require
      (!selections = [ 2L ])
      "native Radio Change did not execute its typed status selection callback";
    require
      (List.exists
         (function
           | Lui_protocol.SetProp (node, ChangeEnabled, BoolValue true) -> node = done_
           | _ -> false)
         ops)
      "native Radio did not advertise its Change binding")
;;

let has_text ops expected =
  List.exists
    (function
      | Lui_protocol.SetProp (_, TextValue, StringValue value) -> value = expected
      | Lui_protocol.SetExtensionProp (_, "payload", StringValue json) ->
        Yojson.Basic.Util.member "text" (Yojson.Basic.from_string json) = `String expected
      | _ -> false)
    ops
;;

let has_row_metadata ops field expected =
  List.exists
    (function
      | Lui_protocol.SetExtensionProp (_, "payload", StringValue json) ->
        let payload = Yojson.Basic.from_string json in
        let member = Yojson.Basic.Util.member in
        member "mode" payload = `String "row-metadata" && member field payload = expected
      | _ -> false)
    ops
;;

(* Loading layout is owned by the mounted shared component, not a reducer.
   Check its public wire output alongside the source-boundary contract. *)
let test_loading_keeps_indicator_and_message () =
  let cases =
    [ Journal_timeline.loading_view (), "Loading journal", Lui_protocol.Column, true
    ; ( V.loading ~message:"Loading more journal entries" ()
      , "Loading more journal entries"
      , Lui_protocol.Row
      , false )
    ]
  in
  List.iter
    (fun (view, message, container_kind, centered) ->
       with_mounted view (fun _ ops ->
         let ops = ops () in
         let node kind =
           List.find_map
             (function
               | Lui_protocol.CreateNode (node, actual) when actual = kind -> Some node
               | _ -> None)
             ops
           |> Option.get
         in
         let container = node container_kind in
         let spinner = node Lui_protocol.Spinner in
         let text =
           List.find_map
             (function
               | Lui_protocol.SetProp (node, TextValue, StringValue value)
                 when value = message -> Some node
               | _ -> None)
             ops
           |> Option.get
         in
         List.iter
           (fun child ->
              require
                (List.exists
                   (function
                     | Lui_protocol.InsertChild (parent, actual, _) ->
                       parent = container && actual = child
                     | _ -> false)
                   ops)
                "loading indicator and message must share their layout")
           [ spinner; text ];
         if centered
         then
           List.iter
             (fun property ->
                require
                  (List.exists
                     (function
                       | Lui_protocol.SetProp (node, key, StringValue "center") ->
                         node = container && key = property
                       | _ -> false)
                     ops)
                  "initial journal loading must stay centered")
             [ Lui_protocol.MainAlignment; CrossAlignment ]))
    cases
;;

let test_timeline_has_no_chevron () =
  let handler = Ui.Event.Handler.create (fun _ -> ()) in
  let row : Journal_native_collection.row =
    { id = "block:" ^ block_id
    ; section = "20260809"
    ; header = false
    ; slot_index = Some 0
    ; block_id = Some block_id
    }
  in
  let view =
    Journal_native_collection.view
      ~key:(Ui.Key.string "test-list")
      ~test_id:(Ui.Test_id.string "test-list")
      ~rows:[ row ]
      ~scroll_target:None
      ~on_scroll_completed:handler
      ~actions_enabled:true
      ~on_visible_range:handler
      ~on_open:handler
      ~on_status:handler
      ~on_delete:handler
      ~on_copy:handler
      ~on_copy_reference:handler
      ~children:[ V.text "Body" ]
      ()
    |> V.Body.Private.to_widget
  in
  with_mounted view (fun _ ops ->
    require
      (not
         (List.exists
            (function
              | Lui_protocol.SetProp (_, (IconName | InlineIconName), StringValue value)
                when value = "app:chevron-right" -> true
              | _ -> false)
            (ops ())))
      "timeline still draws a trailing chevron")
;;

(* Row-action callback binding is owned by the mounted Native_list wrapper.
   Pure Application events already execute these commands; they cannot recreate
   the missing extension-event -> captured row callback binding. *)
let native_list_node ops =
  List.find_map
    (function
      | Lui_protocol.CreateExtension (node, identifier, _)
        when identifier = Journal_lui_native.list_identifier -> Some node
      | _ -> None)
    (List.rev ops)
  |> Option.get
;;

let dispatch_list_payload app node payload =
  let values =
    Lui_protocol.String_map.empty
    |> Lui_protocol.String_map.add "id" (Lui_protocol.IntValue 0)
    |> Lui_protocol.String_map.add "payload" (Lui_protocol.StringValue payload)
  in
  ignore
    (Lui_app.dispatch_event
       app
       (Lui_protocol.ExtensionEvent
          (node, Journal_lui_native.list_identifier, "event", values)));
  ignore (Lui_app.flush app)
;;

let dispatch_row_action app node row key =
  let payload =
    Yojson.Basic.to_string (`Assoc [ "row", `String row; "key", `String key ])
  in
  dispatch_list_payload
    app
    node
    (Yojson.Basic.to_string
       (`Assoc [ "type", `String "row_event"; "payload", `String payload ]))
;;

let timeline_action_view ~enabled received =
  let handler tag =
    Ui.Event.Handler.create (function
      | Ui.Event.Payload.Text id -> received := (tag, id) :: !received
      | _ -> fail "row action lost its block identity")
  in
  let ignore_event = Ui.Event.Handler.create (fun _ -> ()) in
  Journal_native_collection.view
    ~key:(Ui.Key.string "action-list")
    ~test_id:(Ui.Test_id.string "action-list")
    ~rows:
      [ { Journal_native_collection.id = "block:" ^ block_id
        ; section = "20260809"
        ; header = false
        ; slot_index = Some 0
        ; block_id = Some block_id
        }
      ]
    ~scroll_target:None
    ~on_scroll_completed:ignore_event
    ~actions_enabled:enabled
    ~on_visible_range:ignore_event
    ~on_open:(handler "open")
    ~on_status:(handler "status")
    ~on_delete:(handler "delete")
    ~on_copy:(handler "copy")
    ~on_copy_reference:(handler "copy-reference")
    ~children:[ V.text "Action target" ]
    ()
  |> V.Body.Private.to_widget
;;

(* The Timeline reducer cannot see the synthetic empty-Today heading inserted
   by presentation. Target resolution belongs to this public mounted view. *)
let test_timeline_return_targets_presented_first_date () =
  let module Timeline = Journal_timeline_state in
  let today = 20260808 in
  let future = 20260809 in
  let entry day index : Journal_graph_projection.timeline_entry =
    let block =
      Journal_model.create
        ~id:(Printf.sprintf "20000000-0000-4000-a000-%012d" index)
        ~page_id:(Printf.sprintf "20000000-0000-4000-b000-%012d" day)
        ~journal_day:day ~parent_id:None ~sibling_order:"000000000001"
        ~source:"Future-day return fixture" ~task_state:Journal_model.No_status
        ~child_count:0 ~creation_time ~revision:"r" ~last_mutation_id:mutation_id
      |> require_ok
    in
    { block; child_summaries = [] }
  in
  let day day entries : Journal_graph_projection.day_feed =
    { page = { id = Printf.sprintf "20000000-0000-4000-b000-%012d" day; day; title = string_of_int day }
    ; entries; continuation = None; has_more_entries = false }
  in
  let handler = Ui.Event.Handler.create (fun _ -> ()) in
  List.iter (fun today_nonempty ->
    let feed : Journal_graph_projection.feed =
      { days = [ day future [ entry future 1 ]; day today (if today_nonempty then [ entry today 2 ] else []) ]
      ; slot_count = (if today_nonempty then 4 else 3); continuation = None; prioritized_day = None }
    in
    let advance state event = (Timeline.Test.step state event).next in
    let state = Timeline.Test.initial { today } |> Result.get_ok in
    let state = advance state (Begin_request { generation = 1L; request = Feed { cursor = None } }) in
    let state = advance state (Apply_feed { generation = 1L; feed }) in
    List.iter (fun capture ->
      let event : Timeline.input_event =
        if capture then Prepend_timeline_entry (entry today 3) else Request_top in
      let state = advance state event in
      let capture_target = Timeline.scroll_target state in
      let view = Journal_timeline.view ~render_source:Fun.id
        ~render_media:(fun ~title:_ ~root:_ ~image_children:_ child -> child)
        ~state ~day_presentation:(fun _ -> None) ~on_visible_range:handler
        ~on_scroll_completed:handler ~on_retry_day:handler ~on_open_block:handler
        ~delete_enabled:true ~actions_enabled:true ~on_status:handler
        ~on_delete:handler ~on_copy:handler ~on_copy_reference:handler () |> V.Body.Private.to_widget in
      with_mounted view (fun _ ops ->
        let node = native_list_node (ops ()) in
        let property name = List.find_map (function
          | Lui_protocol.SetExtensionProp (id, property, StringValue json)
            when id = node && property = name -> Some (Yojson.Basic.from_string json)
          | _ -> None) (ops ()) |> Option.get in
        let open Yojson.Basic.Util in
        let first = property "payload" |> member "sections" |> to_list |> List.hd |> member "key" in
        let target = property "scroll_request" |> member "target" in
        let expected_day = if today_nonempty then future else today in
        if capture then (
          let _, expected_capture_day, expected_row, _, expected_animated = Option.get capture_target in
          require (member "section" target = `String expected_capture_day) "Capture date was remapped";
          require (member "row_path" target = `List [ `String expected_row ])
            "Capture lost its direct row target";
          require (property "scroll_request" |> member "animated" = `Bool expected_animated)
            "Capture lost its explicit animation policy")
        else (
          require (first = `String (string_of_int expected_day)) "future-date fixture did not expose expected first section";
          require (member "section" target = first && member "row_path" target = `List [])
            "return-to-top must target the actual presented first section")))
      [ false; true ]) [ false; true ]
;;

let test_timeline_native_status_delete_callbacks () =
  let received = ref [] in
  with_mounted (timeline_action_view ~enabled:true received) (fun app ops ->
    let node = native_list_node (ops ()) in
    let row = "block:" ^ block_id in
    List.iter (dispatch_row_action app node row) [ "status"; "delete"; "copy" ];
    require
      (List.rev !received = [ "status", block_id; "delete", block_id; "copy", block_id ])
      "Timeline context Status/Delete lost their bound block callbacks";
    received := [];
    List.iter
      (dispatch_row_action app node row)
      [ "status:" ^ block_id; "delete:" ^ block_id ];
    require (!received = []) "retired swipe action still executed";
    let payload =
      List.find_map
        (function
          | Lui_protocol.SetExtensionProp (id, "payload", StringValue value)
            when id = node -> Some (Yojson.Basic.from_string value)
          | _ -> None)
        (ops ())
      |> Option.get
    in
    let open Yojson.Basic.Util in
    let row =
      payload
      |> member "sections"
      |> to_list
      |> List.hd
      |> member "rows"
      |> to_list
      |> List.hd
    in
    require (member "swipe" row = `Null) "Timeline still exposes swipe controls";
    let keys =
      row
      |> member "context_menu"
      |> member "actions"
      |> to_list
      |> List.map (fun action -> action |> member "key" |> to_string)
    in
    require (keys = [ "status"; "delete"; "copy"; "copy-reference" ]) "Timeline context menu changed")
;;

let test_native_row_actions_ignore_disabled_missing_and_malformed () =
  let received = ref [] in
  List.iter
    (fun enabled ->
       with_mounted (timeline_action_view ~enabled received) (fun app ops ->
         let node = native_list_node (ops ()) in
         let row = "block:" ^ block_id in
         if not enabled
         then
           List.iter
             (dispatch_row_action app node row)
             [ "status"; "delete"; "copy"; "status:" ^ block_id; "delete:" ^ block_id ];
         dispatch_row_action app node "missing-row" "delete";
         dispatch_row_action app node row "retired-action";
         dispatch_list_payload app node {|{"type":"row_event","payload":"invalid json"}|};
         dispatch_list_payload
           app
           node
           {|{"type":"row_event","payload":"{\"row\":4,\"key\":\"delete\"}"}|};
         require (!received = []) "disabled, missing, or malformed row action executed"))
    [ false; true ]
;;

let test_native_nested_row_actions_bind_current_owner () =
  let module N = V.Native_list in
  let received = ref [] in
  let action tag =
    V.Context_menu.action
      ~key:(Ui.Key.string "delete")
      ~title:"Delete"
      ~on_press:(Ui.Event.Handler.create (fun _ -> received := tag :: !received))
      ()
  in
  let row key tag =
    N.row
      ~key:(Ui.Key.string key)
      ~context_menu:(V.Context_menu.create ~actions:[ action tag ] ())
      (V.text tag)
  in
  let parent =
    N.disclosure_row
      ~key:(Ui.Key.string "parent")
      ~expanded:true
      ~on_expanded_changed:
        (Ui.Event.Handler.create (function
           | Ui.Event.Payload.Bool value ->
             received := (if value then "expand" else "collapse") :: !received
           | _ -> fail "disclosure payload lost Bool"))
      ~context_menu:(V.Context_menu.create ~actions:[ action "parent-delete" ] ())
      ~label:(V.text "Parent")
      [ row "child" "child-delete" ]
  in
  let closed =
    N.disclosure_row
      ~key:(Ui.Key.string "closed")
      ~expanded:false
      ~on_expanded_changed:(Ui.Event.Handler.create (fun _ -> ()))
      ~label:(V.text "Closed")
      [ row "hidden-child" "hidden-delete" ]
  in
  let flat =
    N.expansion_row
      ~key:(Ui.Key.string "flat")
      ~expanded:false
      ~on_expanded_changed:
        (Ui.Event.Handler.create (function
           | Ui.Event.Payload.Bool true -> received := "flat-expand" :: !received
           | _ -> fail "flat expansion payload lost Bool true"))
      (V.text "Flat")
  in
  let view =
    N.vertical ~style:Plain [ N.section ~key:(Ui.Key.string "nested") [ parent; closed; flat ] ]
  in
  with_mounted view (fun app ops ->
    let node = native_list_node (ops ()) in
    dispatch_row_action app node "hidden-child" "delete";
    dispatch_row_action app node "child" "delete";
    dispatch_row_action app node "parent" "delete";
    dispatch_list_payload app node {|{"type":"expanded","key":"parent","expanded":false}|};
    dispatch_list_payload app node {|{"type":"expanded","key":"flat","expanded":true}|};
    require
      (List.rev !received = [ "child-delete"; "parent-delete"; "collapse"; "flat-expand" ])
      "nested row action executed another owner or lost expansion behavior")
;;

let test_native_retired_row_actions_do_not_execute () =
  let received = ref [] in
  let mounted = ref None in
  let view =
    V.of_lui (Lui_elements.scoped (fun context ->
      let state = Signal.state context.ui_scheduler true in
      mounted := Some state;
      Lui_elements.dyn
        ~equal:Bool.equal
        (fun show ->
           if show
           then Ui.mount (timeline_action_view ~enabled:true received)
           else Lui_elements.column [])
        (Signal.value state)))
  in
  with_mounted view (fun app ops ->
    let node = native_list_node (ops ()) in
    Signal.set (Option.get !mounted) false;
    ignore (Lui_app.flush app);
    dispatch_row_action app node ("block:" ^ block_id) "delete";
    require (!received = []) "retired List node executed an obsolete callback";
    Signal.set (Option.get !mounted) true;
    ignore (Lui_app.flush app);
    let current = native_list_node (ops ()) in
    require (current <> node) "remount reused retired extension identity";
    dispatch_row_action app current ("block:" ^ block_id) "status";
    require
      (!received = [ "status", block_id ])
      "remounted List lost its current callback")
;;

let test_mounted_input_revisions_remain_independent () =
  let module T = Journal_ids.Text_input in
  let edits = ref [] in
  let handler =
    Ui.Event.Handler.create (function
      | Ui.Event.Payload.Text_edit edit -> edits := edit :: !edits
      | _ -> fail "input callback did not translate text edit")
  in
  let ignored = Ui.Event.Handler.create (fun _ -> ()) in
  let session_id n = T.Session_id.of_int64 n in
  let revision n = T.Local_revision.of_int64 n in
  let document_revision = T.Document_revision.of_int64 9L in
  let value =
    Ui.Text_editing.Value.create
      ~text:""
      ~selection:(Ui.Text_editing.Range.create ~text:"" ~start_utf16:0 ~end_utf16:0)
      ()
  in
  let composer =
    V.composer
      ~placeholder:"Compose"
      ~session_id:(session_id 11L)
      ~document_revision
      ~accepted_local_revision:(revision 4L)
      ~value
      ~send_disabled:false
      ~actions:[]
      ~on_edit:handler
      ~on_submit:ignored
      ~on_send:ignored
      ()
  in
  let password =
    V.secure_field
      ~label:"Password"
      ~session_id:(session_id 12L)
      ~document_revision
      ~accepted_local_revision:(revision 20L)
      ~update_mode:Initiate
      ~value
      ~on_edit:handler
      ~on_submit:ignored
      ~on_focus_changed:ignored
      ()
  in
  with_mounted
    (V.column [ composer; password ])
    (fun app ops ->
       let node kind =
         List.find_map
           (function
             | Lui_protocol.CreateNode (node, actual) when actual = kind -> Some node
             | _ -> None)
           (ops ())
         |> Option.get
       in
       let input node text =
         ignore (Lui_app.dispatch_event app (Lui_protocol.TextChanged (node, text)));
         ignore (Lui_app.flush app)
       in
       input (node Textarea) "中文👩🏽‍💻";
       input (node SecureField) "密碼";
       input (node Textarea) "中文👩🏽‍💻!";
       let observed =
         List.rev_map
           (fun (edit : Ui.Event.Payload.text_edit) ->
              require
                (edit.base_document_revision = document_revision
                 && edit.selection.start_utf16 = 0
                 && edit.selection.end_utf16 = 0
                 && edit.composing = None)
                "input translation changed revision/selection metadata";
              ( T.Session_id.to_int64 edit.session_id
              , T.Local_revision.to_int64 edit.local_revision
              , edit.text ))
           !edits
       in
       require
         (observed = [ 11L, 5L, "中文👩🏽‍💻"; 12L, 21L, "密碼"; 11L, 6L, "中文👩🏽‍💻!" ])
         "simultaneous composer/password mounts shared revisions or changed Unicode text")
;;

(* Row layout has no pure reducer owner: exercise the mounted production
   renderer's full text and native line policy, including short sources whose
   visual wrapping cannot be inferred from character count. *)
let test_timeline_body_four_lines () =
  let sources =
    [ "Short"
    ; String.concat "\n" (List.init 8 (Printf.sprintf "English line %d"))
    ; String.concat "" (List.init 30 (fun _ -> "中文多行内容👩🏽‍💻"))
    ; String.make 500 'x'
    ; "**bold** [link](https://example.com/very/long/path) `code`\n\
       second\n\
       third\n\
       fourth\n\
       fifth"
    ; String.concat " " (List.init 80 (fun _ -> "wrapped words"))
    ]
  in
  List.iter (fun source ->
    let view = Journal_row.view
      ~render_media:(fun ~title:_ ~root:_ ~image_children:_ child -> child)
      { Journal_graph_projection.block = block ~source ~task_state:No_status ()
      ; child_summaries = [] }
    in
    with_mounted view (fun _ ops ->
      let payloads = List.filter_map (function
        | Lui_protocol.SetExtensionProp (_, "payload", StringValue json) ->
          let value = Yojson.Basic.from_string json in
          if Yojson.Basic.Util.member "mode" value = `String "bounded-text"
          then Some value else None
        | _ -> None) (ops ()) in
      require (List.length payloads = 1) "Timeline body has no native bounded text";
      let payload = List.hd payloads in
      require (Yojson.Basic.Util.member "text" payload = `String (Journal_model.Title.render source |> Journal_model.Title.plain))
        "Timeline truncated the parsed title";
      require (Yojson.Basic.Util.member "maxLines" payload = `Int 4)
        "Timeline body is not limited to four visual lines";
      require (not (has_text (ops ()) "Show more" || has_text (ops ()) "Show less"))
        "Timeline retained a local expansion action");
    with_mounted (Journal_header.detail_text ~id:"full-detail" ~depth:0 source)
      (fun _ ops ->
        require (has_text (ops ()) (Journal_model.Title.render source |> Journal_model.Title.plain)) "Detail lost the full parsed title";
        require (not (List.exists (function
          | Lui_protocol.SetExtensionProp (_, "payload", StringValue json) ->
            Yojson.Basic.Util.member "maxLines" (Yojson.Basic.from_string json) <> `Null
          | _ -> false) (ops ()))) "Detail inherited the Timeline line limit")) sources
;;

let test_timeline_options_menu () =
  let actions = ref [] in
  let ignored = Ui.Event.Handler.create (fun _ -> ()) in
  let view = Journal_header.view ~key:(Ui.Key.string "options") ~platform:"ios"
    ~context:Journal_header.Context.journals ~sync_phase:None ~sync_error:None
    ~on_error_info:None ~on_account_action:(Some (fun action -> actions := action :: !actions))
    ~local_deletion_available:true ~filter_control:None ~on_journals:ignored ~on_favorites:ignored
    ~on_capture:ignored ~scroll_visible:true ~on_scroll_down:None ~capture_enabled:true ~capture_expanded:None
    ~body:(V.Body.static (V.text "content")) in
  with_mounted (V.Body.Private.to_widget view) (fun app ops ->
    let trigger = List.find_map (function
      | Lui_protocol.CreateNode (node, MenuTrigger) -> Some node | _ -> None) (ops ())
      |> Option.get in
    let property key expected = List.exists (function
      | Lui_protocol.SetProp (node, actual, StringValue value) ->
        node = trigger && actual = key && value = expected | _ -> false) (ops ()) in
    require (property AccessibilityLabel "Options") "menu does not announce Options";
    require (property InlineIconName "app:ellipsis") "menu does not use Detail's ellipsis";
    List.iter (fun title ->
      let node = List.find_map (function
        | Lui_protocol.SetProp (node, TextValue, StringValue text) when text = title -> Some node
        | _ -> None) (ops ()) |> Option.get in
      ignore (Lui_app.dispatch_event app (Lui_protocol.Press node));
      ignore (Lui_app.flush app))
      [ "Settings"; "Diagnostics"; "Switch graph"; "Sign out" ];
    require (List.rev !actions = Journal_header.[Open_settings; Open_diagnostics;
      Switch_graph; Sign_out]) "Options lost an existing action")
;;

let media_item n file_type presentation size =
  let module A = Logseq_db_types.Asset_descriptor in
  let uuid =
    Logseq_db_types.Graph_types.Uuid.of_string
      (Printf.sprintf "88000000-0000-4000-8000-%012d" n)
    |> Result.get_ok
  in
  let version = A.version ~checksum:(String.make 64 'a') ~file_type |> Result.get_ok in
  let asset =
    A.create
      ~uuid
      ~source:(Managed (Some version))
      ~current_checksum:None
      ~size
      ~dimensions:(if file_type = "jpg" then Some (1200, 800) else None)
    |> Result.get_ok
  in
  { Journal_media_runtime.token = string_of_int n; asset; file_type; presentation; transfer = None }
;;

let seed_media_store store views =
  List.iter
    (fun (root, view) -> Journal_media_view.Store.update store ~root (Some view))
    views
;;

let seeded_media_store views =
  let store = Journal_media_view.Store.create () in
  seed_media_store store views;
  store
;;

let media_view_with_store store items =
  seed_media_store store [ block_id, { Journal_media_runtime.items; more = false; error = None } ];
  Journal_media_view.view
    ~scope:"fixture"
    ~root:block_id
    ~store
    ~on_event:(fun _ -> ())
    (V.text "Example body")
;;

let media_view items = media_view_with_store (Journal_media_view.Store.create ()) items
;;

let test_detail_media_preserves_rendering_without_asset_actions () =
  let view =
    Journal_media_view.view
      ~scope:"detail-action-removal"
      ~root:block_id
      ~store:
        (seeded_media_store
           [ ( block_id
             , { Journal_media_runtime.items =
                   [ media_item 41 "png" (File "/tmp/existing-image.png") None ]
               ; more = false
               ; error = None
               } )
           ])
      ~on_event:(fun _ -> ())
      (V.text "Existing detail body")
  in
  with_mounted view (fun _ ops ->
    let ops = ops () in
    require
      (has_text ops "Existing detail body")
      "removing media actions lost the detail body";
    List.iter
      (fun label ->
         require
           (not (has_text ops label))
           "removed media action is still mounted: %s"
           label)
      [ "Replace file…"; "Reuse existing…" ];
    require
      (List.exists
         (function
           | Lui_protocol.CreateNode (_, FileImage) -> true
           | _ -> false)
         ops)
      "removing media actions lost existing attachment rendering")
;;

let deliver_image_dimensions app ops path width height =
  let reader =
    List.find_map
      (function
        | Lui_protocol.SetExtensionProp (node, "payload", StringValue payload)
          when (match Yojson.Safe.from_string payload with
                | `Assoc [ "path", `String value; "checksum", _ ] -> String.equal value path
                | _ -> false) ->
          Some node
        | _ -> None)
      ops
    |> Option.get
  in
  let values =
    Lui_protocol.String_map.of_list
      [ "id", Lui_protocol.IntValue 1
      ; "payload", StringValue (Printf.sprintf {|{"width":%d,"height":%d}|} width height)
      ]
  in
  ignore
    (Lui_app.dispatch_event app
       (Lui_protocol.ExtensionEvent (reader, "journal-image-dimensions", "event", values)));
  ignore (Lui_app.flush app)
;;

let current_image_frame ops node =
  let open Lui_protocol in
  let property key =
    List.fold_left
      (fun value -> function
         | SetProp (id, p, IntValue extent) when id = node && p = key -> Some extent
         | RemoveProp (id, p) when id = node && p = key -> None
         | _ -> value)
      None
      ops
  in
  property WidthValue, property HeightValue
;;

let test_single_image_beside_body () =
  with_mounted
    (media_view [ media_item 1 "jpg" (File "/tmp/portrait.jpg") None ])
    (fun app ops ->
       let operations = ops () in
       let image =
         List.find_map
           (function
             | Lui_protocol.CreateNode (node, FileImage) -> Some node
             | _ -> None)
           operations
         |> Option.get
       in
       let value property =
         List.find_map
           (function
             | Lui_protocol.SetProp (node, p, value) when node = image && p = property ->
               Some value
             | _ -> None)
           operations
       in
       require
         (value Lui_protocol.WidthValue = Some (Lui_protocol.IntValue 102))
         "single image must be a compact right-hand thumbnail";
       require
         (value Lui_protocol.HeightValue = Some (Lui_protocol.IntValue 102))
         "single thumbnail reserves a square before dimensions arrive";
       let parent =
         List.find_map
           (function
             | Lui_protocol.InsertChild (parent, child, _) when child = image ->
               Some parent
             | _ -> None)
           operations
         |> Option.get
       in
       let row =
         List.find_map
           (function
             | Lui_protocol.InsertChild (row, child, _) when child = parent -> Some row
             | _ -> None)
           operations
         |> Option.get
       in
       require
         (List.exists
            (function
              | Lui_protocol.CreateNode (node, Row) -> node = row
              | _ -> false)
            operations)
         "single image and text must share a horizontal row";
       require
         (value Lui_protocol.ImageFitValue = Some (Lui_protocol.StringValue "fill"))
         "thumbnail must use proportional crop";
       deliver_image_dimensions app operations "/tmp/portrait.jpg" 900 1600;
       List.iter
         (fun node ->
           require
             (current_image_frame (ops ()) node = (Some 90, Some 120))
             "single portrait did not resize the original thumbnail and slot")
         [ image; parent ])
;;

let test_image_dimension_cache_survives_remount_and_evicts_oldest () =
  let image_and_slot operations =
    let image =
      List.find_map
        (function
          | Lui_protocol.CreateNode (node, FileImage) -> Some node
          | _ -> None)
        operations
      |> Option.get
    in
    let slot =
      List.find_map
        (function
          | Lui_protocol.InsertChild (slot, child, _) when child = image -> Some slot
          | _ -> None)
        operations
      |> Option.get
    in
    image, slot
  in
  let path = "/tmp/cache-portrait.png" in
  let item = media_item 131 "png" (File path) None in
  let store = Journal_media_view.Store.create () in
  with_mounted (media_view_with_store store [ item ]) (fun app ops ->
    deliver_image_dimensions app (ops ()) path 900 1600;
    let image, slot = image_and_slot (ops ()) in
    List.iter
      (fun node ->
         require
           (current_image_frame (ops ()) node = (Some 90, Some 120))
           "measured portrait did not reach its image slot")
      [ image; slot ]);
  with_mounted (media_view_with_store store [ item ]) (fun _ ops ->
    let operations = ops () in
    let image, slot = image_and_slot operations in
    List.iter
      (fun node ->
         require
           (current_image_frame operations node = (Some 90, Some 120))
           "remount did not reuse the cached portrait dimensions")
      [ image; slot ];
    require
      (not
         (List.exists
            (function
              | Lui_protocol.CreateExtension (_, "journal-image-dimensions", _) -> true
              | _ -> false)
            operations))
      "cached remount still mounted a dimension reader");
  let eviction_store = Journal_media_view.Store.create () in
  let entries =
    List.init 101 (fun index ->
      let path = Printf.sprintf "/tmp/cache-cap-%d.png" index in
      path, media_item (300 + index) "png" (File path) None)
  in
  with_mounted (media_view_with_store eviction_store (List.map snd entries)) (fun app ops ->
    List.iter
      (fun (entry_path, _) -> deliver_image_dimensions app (ops ()) entry_path 900 1600)
      entries);
  let _, last = List.nth entries 100 in
  with_mounted (media_view_with_store eviction_store [ last ]) (fun _ ops ->
    let operations = ops () in
    let image, slot = image_and_slot operations in
    List.iter
      (fun node ->
         require
           (current_image_frame operations node = (Some 90, Some 120))
           "newest cached dimension was not retained")
      [ image; slot ]);
  let first_path, first = List.hd entries in
  with_mounted (media_view_with_store eviction_store [ first ]) (fun _ ops ->
    let operations = ops () in
    let image, slot = image_and_slot operations in
    List.iter
      (fun node ->
         require
           (current_image_frame operations node = (Some 102, Some 102))
           "oldest dimension survived past the 100-entry LRU cache")
      [ image; slot ];
    require
      (List.exists
         (function
           | Lui_protocol.CreateExtension (_, "journal-image-dimensions", _) -> true
           | _ -> false)
         operations)
      "evicted dimension did not mount a reader for %s" first_path)
;;

let test_images_use_lui_gallery_and_preview () =
  let cases =
    [ "/tmp/gallery-square.jpg", (115, 100), 90
    ; "/tmp/gallery-portrait.jpg", (900, 1600), 68
    ; "/tmp/gallery-landscape.jpg", (116, 100), 120
    ]
  in
  let view =
    media_view
      (List.mapi (fun index (path, _, _) -> media_item (index + 1) "jpg" (File path) None) cases)
  in
  with_mounted view (fun app ops ->
    let initial = ops () in
    let images =
      List.filter_map
        (function
          | Lui_protocol.CreateNode (node, FileImage) -> Some node
          | _ -> None)
        initial
    in
    List.iter
      (fun (path, (width, height), expected_width) ->
         let image =
           List.find_map
             (function
               | Lui_protocol.SetProp (node, PathValue, StringValue value)
                 when value = path && List.mem node images -> Some node
               | _ -> None)
             initial
           |> Option.get
         in
         let slot =
           List.find_map
             (function
               | Lui_protocol.InsertChild (slot, child, _) when child = image -> Some slot
               | _ -> None)
             initial
           |> Option.get
         in
         deliver_image_dimensions app (ops ()) path width height;
         require
           (current_image_frame (ops ()) image = (Some expected_width, Some 90))
           "gallery thumbnail picked the wrong crop for %s" path;
         require
           (current_image_frame (ops ()) slot = (Some expected_width, Some 90))
           "gallery slot did not follow the new thumbnail size for %s" path)
      cases;
    require (List.length images = 3) "real images do not use LUI file_image";
    require
      (List.exists
         (function
           | Lui_protocol.SetProp (_, OrientationValue, StringValue "horizontal") -> true
           | _ -> false)
         (ops ()))
      "multi-image strip is not horizontal";
    ignore (Lui_app.dispatch_event app (Lui_protocol.Press (List.hd images)));
    ignore (Lui_app.flush app);
    require
      (List.exists
         (function
           | Lui_protocol.CreateExtension (_, "journal-image-preview", _) -> true
           | _ -> false)
         (ops ()))
      "image press did not open native image group preview")
;;

let test_file_cards_use_actual_metadata () =
  let view =
    media_view
      [ media_item 1 "pdf" (File "/tmp/opaque-cache-hash") (Some 1_800_000L)
      ; media_item 2 "txt" (File "/tmp/another-cache-hash") None
      ]
  in
  with_mounted view (fun _ ops ->
    require (has_text (ops ()) "PDF attachment") "file type fallback is absent";
    require (has_text (ops ()) "PDF · 1.8 MB") "known size is absent";
    require (has_text (ops ()) "TXT") "unknown size should leave only type";
    require
      (not (has_text (ops ()) "opaque-cache-hash"))
      "cache basename was used as filename";
    require (not (has_text (ops ()) "TXT · 0 B")) "unknown size was fabricated")
;;

let test_attachment_unavailable_keeps_retry () =
  with_mounted
    (media_view [ media_item 1 "jpg" (Network_failed "Not downloaded") None ])
    (fun _ ops ->
       require
         (has_text (ops ()) "Not downloaded" && has_text (ops ()) "Retry")
         "unavailable image lost its real placeholder or retry")
;;

(* A resident graph can resolve its creator names before its first mount.
   The pure Timeline reducer only owns entries, so exercise the mounted Store. *)
let test_preloaded_timeline_creator_survives_presentation_reset () =
  let module Store = Journal_timeline.Store in
  let module Timeline = Journal_timeline_state in
  let creator_id = "20000000-0000-4000-a000-000000000002" in
  let creator = Logseq_db_types.Graph_types.Uuid.of_string creator_id |> Result.get_ok in
  let property_id = Logseq_db_types.Graph_types.Uuid.of_string
    "20000000-0000-4000-a000-000000000003" |> Result.get_ok in
  let owner_property : Logseq_db_types.Graph_types.property_summary =
    { ident = "logseq.property/created-by-ref"; uuid = property_id; title = "Created by"
    ; schema = { property_type = Entity; cardinality = One; hidden = true; public = false }
    ; values = [ Entity_value creator ]; values_truncated = false }
  in
  let block = Journal_model.with_properties (block ()) ~properties:[ owner_property ] in
  let state =
    let initial = Timeline.Test.initial { today = 20260809 } |> Result.get_ok in
    (Timeline.Test.step initial (Prepend_timeline_entry { block; child_summaries = [] })).next
  in
  let store = Store.create () in
  Store.publish_creators store [ creator_id, Some "Lin" ];
  Store.reset store;
  ignore (Store.synchronize store state : int);
  let handler = Ui.Event.Handler.create (fun _ -> ()) in
  let view = Journal_timeline.view ~store ~account_user_id:block_id
    ~render_source:Fun.id ~render_media:(fun ~title:_ ~root:_ ~image_children:_ child -> child)
    ~state ~day_presentation:(fun _ -> None) ~on_visible_range:handler
    ~on_scroll_completed:handler ~on_retry_day:handler ~on_open_block:handler
    ~delete_enabled:true ~actions_enabled:true ~on_status:handler
    ~on_delete:handler ~on_copy:handler ~on_copy_reference:handler () |> V.Body.Private.to_widget
  in
  with_mounted view (fun _ ops ->
    let open Yojson.Basic.Util in
    let name = List.find_map (function
      | Lui_protocol.SetExtensionProp (_, "payload", StringValue json) ->
        let payload = Yojson.Basic.from_string json in
        if member "mode" payload = `String "timeline-row"
        then Some (member "creator" payload |> member "name" |> to_string)
        else None
      | _ -> None) (ops ()) in
    require (name = Some "Lin") "preloaded creator name is missing on first mount")
;;

let test_empty_media_has_no_attachment_chrome () =
  with_mounted (media_view []) (fun _ ops ->
    require
      (not
         (List.exists
            (function
              | Lui_protocol.CreateNode (_, (FileImage | FilePreview | Scroll)) -> true
              | _ -> false)
            (ops ())))
      "empty media created attachment layout")
;;

(* Status/tag rendering has no pure reducer owner; the public mounted row is
   the narrowest boundary that executes native metadata presentation. *)
let test_status_and_tags_mount () =
  let cases =
    [ []
    ; [ "阅读" ]
    ; [ "阅读"; "工作"; "旅行"; "hidden" ]
    ]
  in
  List.iter
    (fun task_state ->
       List.iter
         (fun titles ->
            let block =
              Journal_model.with_tag_titles (block ~task_state ()) ~tag_titles:titles
            in
            let view =
              Journal_row.view
                ~status_name:(Journal_model.status_name ~lookup:(fun _ -> Some "Doing"))
                ~render_media:(fun ~title:_ ~root:_ ~image_children:_ child -> child)
                { Journal_graph_projection.block; child_summaries = [] }
            in
            with_mounted view (fun _ ops ->
              let ops = ops () in
              require
                (has_row_metadata ops "status" (`String "Doing")
                 = (task_state
                    = Journal_model.Status "00000002-1840-1229-0800-000000000000"))
                "status presence changed with tags";
              let time = Journal_time.format_hh_mm (Journal_model.creation_time block) in
              require
                (not
                   (List.exists
                      (function
                        | Lui_protocol.SetProp (_, TextValue, StringValue value) ->
                          value = time || String.starts_with ~prefix:"#" value
                        | _ -> false)
                      ops))
                "Timeline mounted creation time or tags in its compact body";
              let details =
                List.find_map
                  (function
                    | Lui_protocol.SetExtensionProp (_, "payload", StringValue json) ->
                      let payload = Yojson.Basic.from_string json in
                      let member = Yojson.Basic.Util.member in
                      if member "mode" payload = `String "timeline-row"
                      then Some (member "text" payload, member "tags" payload)
                      else None
                    | _ -> None)
                  ops
              in
              require
                (details =
                 Some (`String time, `List (List.map (fun title -> `String title) titles)))
                "Timeline details lost creation time or ordered tags"))
         cases)
    [ Journal_model.No_status
    ; Journal_model.Status "00000002-1840-1229-0800-000000000000"
    ];
  let detail =
    Journal_model.with_tag_titles (block ()) ~tag_titles:[ "one"; "two"; "three"; "four" ]
  in
  with_mounted
    (V.column (Journal_row.metadata detail))
    (fun _ ops ->
       require
         (has_row_metadata (ops ()) "tags"
            (`List [`String "one"; `String "two"; `String "three"; `String "four"]))
         "Block Detail lost tags")
;;

(* Title layout is owned by the mounted view, outside the pure reducers. *)
let test_rich_title_reference_navigation () =
  let target="20000000-0000-4000-a000-000000000099" in
  let nested="20000000-0000-4000-a000-000000000098" in
  let token id = "[[" ^ id ^ "]]" in
  let render reference_style = Journal_model.Title.render ~reference_style
      ~lookup:(fun id ->
        if id = target then Some ("Target " ^ token nested)
        else if id = nested then Some "Nested" else None)
      (token target)
  in
  let opened = ref [] in
  let check view reference expected =
    with_mounted view (fun app ops ->
      let payload = List.find_map (function
        | Lui_protocol.SetExtensionProp (_, "payload", StringValue value) ->
          Some (Yojson.Basic.from_string value)
        | _ -> None) (ops ()) |> Option.get in
      let member = Yojson.Basic.Util.member in
      require (member "text" payload = `String "[[Target [[Nested]]]]")
        "resolved references lost their brackets";
      let runs = member "runs" payload |> Yojson.Basic.Util.to_list in
      require (List.for_all (fun run -> member "reference" run = reference) runs)
        "reference runs have the wrong navigation target";
      let node = List.find_map (function
        | Lui_protocol.CreateExtension (node, name, _)
          when name = Journal_lui_native.chrome_identifier -> Some node
        | _ -> None) (ops ()) |> Option.get in
      List.iter (fun id ->
        let properties = Lui_protocol.String_map.empty
          |> Lui_protocol.String_map.add "id" (Lui_protocol.IntValue 1)
          |> Lui_protocol.String_map.add "payload" (Lui_protocol.StringValue id) in
        ignore (Lui_app.dispatch_event app
          (Lui_protocol.ExtensionEvent (node, Journal_lui_native.chrome_identifier, "event", properties)));
        ignore (Lui_app.flush app))
        [ nested; target ];
      require (!opened = expected) "only a displayed Detail target should open")
  in
  check (Journal_header.bounded_text ~child:false (render Bracketed)) `Null [];
  check (Journal_header.detail_text ~title:(render Linked)
    ~on_reference:(fun id -> opened := id :: !opened) ~id:"rich-detail" ~depth:0 "")
    (`String target) [target]
;;

let test_mldoc_titles_share_runs () =
  let source = "普通文本 **bold _nested_** `code` https://example.com [标签](https://example.org/path)" in
  let entry = { Journal_graph_projection.block = block ~source ()
    ; child_summaries = [{ block_id = "rich-child"; source; asset_file_type = None }] } in
  let check mode expected_lines view =
    with_mounted view (fun _ ops ->
      let payloads = List.filter_map (function
        | Lui_protocol.SetExtensionProp (_, "payload", StringValue json) ->
          let value = Yojson.Basic.from_string json in
          if Yojson.Basic.Util.member "mode" value = `String mode then Some value else None
        | _ -> None) (ops ()) in
      require (List.length payloads = List.length expected_lines) "missing rich title surface";
      List.iter2 (fun payload lines ->
        require (Yojson.Basic.Util.member "maxLines" payload = lines) "rich title line policy changed";
           let runs =
             match Yojson.Basic.Util.member "runs" payload with
             | `List runs -> runs
             | _ -> []
           in
        require (runs <> []) "title did not use shared mldoc runs";
        let text = String.concat "" (List.map (fun run -> Yojson.Basic.Util.member "text" run |> Yojson.Basic.Util.to_string) runs) in
        require (text = "普通文本 bold nested code https://example.com 标签") "AST title labels/styles were flattened incorrectly";
        require (List.exists (fun run -> Yojson.Basic.Util.member "url" run = `String "https://example.org/path" && Yojson.Basic.Util.member "text" run = `String "标签") runs) "labeled URL lost target";
        require (List.exists (fun run -> Yojson.Basic.Util.member "styles" run = `List [`String "italic"; `String "bold"] || Yojson.Basic.Util.member "styles" run = `List [`String "bold"; `String "italic"]) runs) "nested styles lost" ) payloads expected_lines)
  in
  check "bounded-text" [`Int 4; `Int 2]
    (Journal_row.view ~render_media:(fun ~title:_ ~root:_ ~image_children:_ child -> child) entry);
  check "detail-text" [`Null]
    (Journal_header.detail_text ~id:"rich-detail" ~depth:0 source)
;;

let test_tags_choose_block_presentation () =
  let check expected_mode ~quoted ~code view =
    with_mounted view (fun _ ops ->
      let member = Yojson.Basic.Util.member in
      let presentations = List.filter_map (function
        | Lui_protocol.SetExtensionProp (_, "payload", StringValue json) ->
          let payload = Yojson.Basic.from_string json in
          (match member "mode" payload with
           | `String ("bounded-text" | "detail-text" | "code-block" as mode) ->
             let code = if mode = "code-block" then member "text" (member "code" payload) else `Null in
             Some (mode, member "quoted" payload = `Bool true, code)
           | _ -> None)
        | _ -> None) (ops ()) in
      require (presentations = [ expected_mode, quoted, code ])
        "expected %s (quoted=%b) from the block's tags" expected_mode quoted)
  in
  List.iter (fun (tags, source, code, quoted) ->
    let root = Journal_model.with_tag_titles (block ~source ~child_count:0 ()) ~tag_titles:tags in
    let timeline = Journal_row.view
      ~render_media:(fun ~title:_ ~root:_ ~image_children:_ child -> child)
      { Journal_graph_projection.block = root; child_summaries = [] } in
    let detail =
      Result.get_ok (Journal_detail.Test.initial { session_number = 1L; projection = { root; children = { blocks = []; continuation = None } } })
    in
    let detail_view = Journal_detail_view.view
      { content = Ready detail; scope = "tagged-block"; enabled = true; copy_enabled = false
      ; copy_feedback = None; import_request = Journal_asset_import.file_request ~id:1
      ; import_completion = None; render_title = Journal_model.Title.render
      ; status_name = (fun state -> Journal_model.status_name state); platform = "test" }
      ~render_media:(fun ~known_images:_ ~title:_ ~root:_ child -> child)
      ~on_scroll_completed:(Ui.Event.Handler.create ignore) ~on_action:ignore
      |> V.Body.Private.to_widget in
    let mode fallback = if code = `Null then fallback else "code-block" in
    check (mode "bounded-text") ~quoted ~code timeline;
    check (mode "detail-text") ~quoted ~code detail_view)
    [ [ "Code" ], "  one\n\ntwo", `String "  one\n\ntwo", false
    ; [ "quote" ], "Plain quote **with emphasis**", `Null, true
    ; [ "code"; "quote" ], "both", `String "both", true
    ; [], "```\none\n```", `Null, false
    ; [], "> Markdown quote", `Null, false
    ]
;;


let test_detail_bottom_scroll_state () =
  let root = block ~child_count:0 () in
  let detail =
    Result.get_ok
      (Journal_detail.Test.initial
         { session_number = 1L
         ; projection = { root; children = { blocks = []; continuation = None } }
         })
  in
  let requested = (Journal_detail.Test.step detail Journal_detail.Request_bottom).next in
  let token, key = Option.get (Journal_detail.bottom_scroll requested) in
  require
    (key = "block:" ^ Journal_model.id root)
    "Detail downward scroll did not target the final outline row";
  require
    (not (Journal_detail.at_bottom requested))
    "Detail initially treated an unobserved viewport as bottom";
  let observed = (Journal_detail.Test.step requested (Journal_detail.Observe_bottom true)).next in
  require (Journal_detail.at_bottom observed) "Detail bottom visibility did not update";
  let completed =
    Journal_detail.complete_reveal observed ~token ~outcome:Ui.Event.Payload.Succeeded
  in
  require
    (Journal_detail.bottom_scroll completed = None)
    "Detail bottom scroll completion did not retire its command"
;;

let test_detail_reveal_token_survives_bottom_scroll () =
  let root = block ~child_count:0 () in
  let detail =
    Result.get_ok
      (Journal_detail.Test.initial
         { session_number = 1L
         ; projection = { root; children = { blocks = []; continuation = None } }
         })
  in
  let bottomed = (Journal_detail.Test.step detail Journal_detail.Request_bottom).next in
  let bottom_token, _ = Option.get (Journal_detail.bottom_scroll bottomed) in
  let bottom_completed =
    Journal_detail.complete_reveal bottomed ~token:bottom_token ~outcome:Ui.Event.Payload.Succeeded
  in
  let edited =
    (Journal_detail.Test.step bottom_completed (Journal_detail.Edit_child_source "Appended")).next
  in
  let saving, request =
    Journal_detail.admit_child
      edited
      ~mutation_id:"20000000-0000-4000-9000-000000000002"
      ~calendar_generation:2L
      ~block_id:"20000000-0000-4000-a000-000000000002"
      ~sibling_order:"000000000002"
      ~creation_time
  in
  require (Option.is_some request) "Detail child admission did not emit its create request";
  let child =
    block
      ~id:"20000000-0000-4000-a000-000000000002"
      ~parent_id:(Journal_model.id root)
      ~source:"Appended"
      ~child_count:0
      ()
  in
  let parent = block ~child_count:1 () in
  let created =
    (Journal_detail.Test.step saving (Journal_detail.Child_created { child; parent })).next
  in
  match Journal_detail.reveal_token created with
  | Some token when token > bottom_token -> ()
  | Some token ->
    fail "append reveal token %Ld did not exceed bottom scroll token %Ld" token bottom_token
  | None -> fail "append completion did not publish a reveal token"
;;

let test_reference_body_and_summary () =
  let target = "20000000-0000-4000-a000-000000000099" in
  let token = "[[" ^ target ^ "]]" in
  let source = String.concat "\n" [ "Resolved 中文"; "Second"; "Third"; "Fourth" ] in
  let entry =
    { Journal_graph_projection.block = block ~source:token ~task_state:No_status ()
    ; child_summaries =
        [ { block_id = "visible-child"
          ; source = "child " ^ token
          ; asset_file_type = None
          }
        ]
    }
  in
  let render_source =
    Journal_model.render_references ~lookup:(fun id ->
      if id = target then Some source else None)
  in
  let view =
    Journal_row.view
      ~render_source
      ~render_media:(fun ~title:_ ~root:_ ~image_children:_ child -> child)
      entry
  in
  with_mounted view (fun _ ops ->
    require (has_text (ops ()) source) "root reference did not mount resolved content";
    require
      (has_text (ops ()) ("child " ^ source))
      "summary reference did not mount resolved content";
    require (not (has_text (ops ()) "Show more")) "reference retained local expansion";
    let bounded = List.filter_map (function
      | Lui_protocol.SetExtensionProp (_, "payload", StringValue json) ->
        let value = Yojson.Basic.from_string json in
        if Yojson.Basic.Util.member "mode" value = `String "bounded-text"
        then Some value else None | _ -> None) (ops ()) in
    require (List.map (Yojson.Basic.Util.member "maxLines") bounded = [ `Int 4; `Int 2 ])
      "resolved root/summary bodies lost four/two-line policies";
    require
      (Journal_model.source entry.block = token)
      "rendering changed persisted source")
;;

(* Valid graph input reproduces the discarded image classification and the
   resulting composition at the narrow mounted production boundary. *)
module Graph = Logseq_db_types.Graph_types

let graph_node ?file_type ?(order = "a") ~id ~parent title =
  let uuid = Graph.Uuid.of_string id |> require_ok in
  let properties =
    match file_type with
    | None -> []
    | Some value ->
      [ Graph.
          { ident = "logseq.property.asset/type"
          ; uuid = Graph.Uuid.of_string mutation_id |> require_ok
          ; title = "Asset type"
          ; schema =
              { property_type = String; cardinality = One; hidden = true; public = false }
          ; values = [ String_value value ]
          ; values_truncated = false
          }
      ]
  in
  Graph.
    { uuid
    ; parent = Uuid.of_string parent |> require_ok
    ; page = Uuid.of_string page_id |> require_ok
    ; title
    ; order
    ; created_at_ms = Journal_time.instant_unix_ms creation_time
    ; updated_at_ms = Journal_time.instant_unix_ms creation_time
    ; refs = []
    ; tags = []
    ; properties
    ; reactions = []
    ; bot_authored = false
    }
;;

let projected_entry nodes =
  let items =
    List.map
      (fun (depth, block) ->
         { Journal_graph_projection.block; depth; revision = "test-revision" })
      nodes
  in
  let result =
    Journal_graph_projection.timeline_entry_page
      ~page:{ id = page_id; day = 20260809; title = "Example journal" }
      ~time_context:{ localtime = Unix.gmtime }
      { items; continuation = None }
    |> require_ok
  in
  require (List.length result.entries = 1) "image parent disappeared from projection";
  List.hd result.entries
;;


(* Projection owns the loss before any state transition: valid typed Graph
   properties become the production model. Routes then exercise the normal
   bounded staging owner; native presentation has no pure reducer owner. *)
let display_property ?(hidden = false) ~ident ~uuid ~title property_type values =
  Graph.{ ident; uuid = Uuid.of_string uuid |> require_ok; title
        ; schema = {property_type; cardinality = Many; hidden; public = false}
        ; values; values_truncated = false }
;;

let test_property_values_are_not_timeline_children () =
  let property_id = "20000000-0000-4000-9000-000000000010" in
  let value_id = "20000000-0000-4000-a000-000000000010" in
  let marker = display_property ~hidden:true ~ident:"logseq.property/created-from-property"
      ~uuid:mutation_id ~title:"Created from property" Entity
      [Entity_value (Graph.Uuid.of_string property_id |> require_ok)] in
  let property = display_property ~ident:"user.property/custom-name"
      ~uuid:property_id ~title:"Arbitrary field" Node
      [Node_value (Graph.Uuid.of_string value_id |> require_ok)] in
  let root = { (graph_node ~id:block_id ~parent:page_id "Parent") with properties=[property] } in
  let value = { (graph_node ~order:"0" ~id:value_id ~parent:block_id "https://example.com/value") with properties=[marker] } in
  let ordinary n title = graph_node ~order:(string_of_int n)
      ~id:(Printf.sprintf "20000000-0000-4000-a000-%012d" n) ~parent:block_id title in
  let entry =
    projected_entry
      ([ 0, root; 1, value ]
       @ List.init 4 (fun n ->
         ( 1
         , ordinary
             (n + 20)
             (if n = 0 then "GitHub URL" else "Ordinary child " ^ string_of_int n) )))
  in
  require (List.map (fun (c:Journal_graph_projection.child_summary)->c.source) entry.child_summaries =
      ["GitHub URL";"Ordinary child 1";"Ordinary child 2"])
    "semantic property value displaced an ordinary child preview";
  require (Journal_model.child_count entry.block = 5)
    "presentation classification altered the complete child ownership count";
  with_mounted (Journal_row.view
      ~render_media:(fun ~title:_ ~root:_ ~image_children:_ child->child) entry) (fun _ ops ->
    require (not (has_text (ops ()) "https://example.com/value")) "Timeline exposes property value";
    let payloads = List.filter_map (function
      | Lui_protocol.SetExtensionProp (_,"payload",StringValue json) ->
        let p=Yojson.Basic.from_string json in
        if Yojson.Basic.Util.member "mode" p=`String "bounded-text" then Some p else None
      | _ -> None) (ops ()) in
    require (List.map (Yojson.Basic.Util.member "maxLines") payloads=[`Int 4;`Int 2;`Int 2;`Int 2])
      "Timeline must cap parent at four lines and three children at two";
    require (List.for_all (fun p->Yojson.Basic.Util.member "level" p=`Int 1) (List.tl payloads))
      "child previews do not request subordinate native typography";
    require (not (has_text (ops ()) "Show more")) "Timeline added expansion")
;;

let test_detail_preserves_named_properties_and_independent_status () =
  let prop_id = "20000000-0000-4000-9000-000000000010" in
  let value_id = "20000000-0000-4000-a000-000000000010" in
  let url_prop_id = "20000000-0000-4000-9000-000000000011" in
  let p ?hidden ident uuid title typ values = display_property ?hidden ~ident ~uuid ~title typ values in
  let marker=p ~hidden:true "logseq.property/created-from-property" mutation_id "Created from property" Entity
    [Entity_value (Graph.Uuid.of_string url_prop_id |> require_ok)] in
  List.iter (fun yes ->
    let root = { (graph_node ~id:block_id ~parent:page_id "Full parent body") with properties=
      [p "user.property/repro" prop_id "Reproducible?" Checkbox [Checkbox_value yes]
      ;p "user.property/url" url_prop_id "GitHub URL" Url [Any_value (Internal_uuid (Graph.Uuid.of_string value_id |> require_ok))]
             ; p
                 "logseq.property/status"
                 mutation_id
                 "Status"
                 Default
                 [ Default_value "00000002-1870-0014-4300-000000000000" ]
      ;p ~hidden:true "user.property/secret" "20000000-0000-4000-9000-000000000012" "Hidden field" String [String_value "hidden value"]
      ;p "logseq.property/priority" "20000000-0000-4000-9000-000000000015" "Priority" Default
        [Default_value "logseq.property/priority.high"]
      ;p "block/tags" "20000000-0000-4000-9000-000000000013" "Tags" Class [Class_value (Graph.Uuid.of_string mutation_id |> require_ok)]
      ;p "user.property/when" "20000000-0000-4000-9000-000000000016" "When" Datetime [Datetime_value {unix_ms=0L}]
      ;p "user.property/note" "20000000-0000-4000-9000-000000000014" "Related note" String
        [String_value ("See [[" ^ value_id ^ "]] for context")]] } in
    let child = { (graph_node ~id:value_id ~parent:block_id "https://example.com/issue") with properties=[marker] } in
    let page:Journal_graph_projection.page={id=page_id;day=20260809;title="Example journal"} in
    let member block:Journal_graph_projection.block_member={block;revision="fixture-1"} in
    let projection=Journal_graph_projection.detail ~page ~time_context:{localtime=(fun instant -> Unix.gmtime (instant -. 28800.))}
      ~root:(member root) {items=[member child];continuation=None} |> require_ok in
    let routes=(Result.get_ok (Journal_routes.Test.initial ())) |> fun r->open_detail_fixture r ~block_id:block_id ~request_generation:1L
      |> fun r->(Journal_routes.Test.step r (Detail_loaded (1L, projection))).next in
    let routes, requests=route_graph_requests routes Load_initial in
    let generation=match requests with
      |[Journal_graph_request.Load_detail {request_generation;_}]->request_generation
      |_ -> fail "property staging lost its public bounded read" in
    let leaf=Journal_graph_projection.detail ~page ~time_context:{localtime=(fun instant -> Unix.gmtime (instant -. 28800.))}
      ~root:(member child) {items=[];continuation=None} |> require_ok in
    let routes=(Journal_routes.Test.step routes (Detail_loaded (generation, leaf))).next in
    let body=Application.For_testing.detail_page ~routes ~write_enabled:true ignore in
    with_mounted (V.Body.Private.to_widget body) (fun _ ops ->
      List.iter (fun text->require (has_text (ops ()) text) "Detail lost named property/status %S" text)
           [ "When"
           ; "1969-12-31 16:00"
           ; "Reproducible?"
           ; (if yes then "Yes" else "No")
           ; "GitHub URL"
           ; "https://example.com/issue"
           ; "Priority"
           ; "High"
           ; "Related note"
           ; "See [[" ^ value_id ^ "]] for context"
           ];
      let status = Journal_model.status_name (Status "00000002-1870-0014-4300-000000000000") in
      require (has_row_metadata (ops ()) "status" (`String status)) "Detail lost its status";
      require (not (has_text (ops ()) "Property")) "typed URL reference lost its owning property name";
      require (not (has_text (ops ()) "hidden value")) "Detail exposes hidden property";
      require (not (has_text (ops ()) ("[[" ^ mutation_id ^ "]]")))
        "Detail duplicates built-in tags as unresolved UUID properties";
      let labels=List.filter_map (function
        | Lui_protocol.SetExtensionProp (_,"payload",StringValue json) ->
          let p=Yojson.Basic.from_string json in
          if Yojson.Basic.Util.member "mode" p=`String "detail-text" then Some p else None
        |_ ->None) (ops ()) in
      let root_label=List.find (fun p->Yojson.Basic.Util.member "id" p=`String ("detail-block:"^block_id)) labels in
      require (Yojson.Basic.Util.member "text" root_label=`String "Full parent body")
        "status is still concatenated into the title")) [true;false]
;;

let asset_id (item : Journal_media_runtime.item) = Graph.Uuid.to_string item.asset.uuid
let media_state items = { Journal_media_runtime.items; more = false; error = None }

let projected_row ?store ~views ~on_event entry =
  let store =
    match store with
    | Some store -> store
    | None -> seeded_media_store views
  in
  Journal_row.view
    ~render_media:(fun ~title ~root ~image_children child ->
      Journal_media_view.row
        ~store
        ~title
        ~scope:"direct-child-regression"
        ~root
        ~image_children
        ~on_event
        child)
    entry
;;

let image_paths ops =
  let images =
    List.filter_map
      (function
        | Lui_protocol.CreateNode (node, FileImage) -> Some node
        | _ -> None)
      ops
  in
  List.filter_map
    (function
      | Lui_protocol.SetProp (node, PathValue, StringValue path) when List.mem node images
        -> Some path
      | _ -> None)
    ops
;;

let child_gallery_fixture ?(source = "Parent prose") ?(duplicates = false) ?(document_order = "d") () =
  let first = media_item 71 "png" (File "/tmp/synthetic-first.png") None in
  let second = media_item 72 "jpg" (File "/tmp/synthetic-second.jpg") None in
  let pdf = media_item 73 "pdf" (File "/tmp/synthetic-plan.pdf") (Some 32476L) in
  let deeper = media_item 74 "png" (File "/tmp/synthetic-deeper.png") None in
  let plain_id = "20000000-0000-4000-a000-000000000075" in
  let entry =
    projected_entry
      [ 0, graph_node ~id:block_id ~parent:page_id source
      ; ( 1
        , graph_node
            ~file_type:"jpg"
            ~order:"b"
            ~id:(asset_id second)
            ~parent:block_id
            "asset-portrait.jpg" )
      ; ( 1
        , graph_node
            ~file_type:"PNG"
            ~order:"a"
            ~id:(asset_id first)
            ~parent:block_id
            "camera.png" )
      ; 1, graph_node ~order:"c" ~id:plain_id ~parent:block_id "photo.png"
      ; ( 1
        , graph_node
            ~file_type:"pdf"
            ~order:document_order
            ~id:(asset_id pdf)
            ~parent:block_id
            "plan.pdf" )
      ; 2, graph_node ~file_type:"png" ~id:(asset_id deeper) ~parent:plain_id "deep.png"
      ]
  in
  let views =
    [ asset_id first, media_state [ first ]
    ; asset_id second, media_state [ second ]
    ; asset_id pdf, media_state [ pdf ]
    ; asset_id deeper, media_state [ deeper ]
    ]
  in
  let views =
    if duplicates then (block_id, media_state [ second; first ]) :: views else views
  in
  entry, views, first, second
;;

let test_direct_image_children_share_parent_gallery () =
  let entry, views, _, _ = child_gallery_fixture ~duplicates:true () in
  with_mounted (projected_row ~views ~on_event:ignore entry) (fun app ops ->
    let initial = ops () in
    require (has_text initial "Parent prose") "parent prose was hidden";
    require (not (has_text initial "camera.png")) "image asset title leaked into prose";
    require
      (not (has_text initial "asset-portrait.jpg"))
      "portrait asset title leaked into prose";
    require (has_text initial "photo.png") "ordinary note named photo.png was hidden";
    require (not (has_text initial "plan.pdf")) "fourth child escaped preview bound";
    require (not (has_text initial "PDF attachment")) "fourth child attachment escaped preview bound";
    require
      (image_paths initial = [ "/tmp/synthetic-first.png"; "/tmp/synthetic-second.jpg" ])
      "direct gallery lost sibling order, repeated parent references, or included \
       grandchildren";
    let images =
      List.filter_map
        (function
          | Lui_protocol.CreateNode (node, FileImage) -> Some node
          | _ -> None)
        initial
    in
    List.iter
      (fun node ->
         require
           (List.exists
              (function
                | Lui_protocol.SetProp (n, WidthValue, IntValue 90) -> n = node
                | _ -> false)
              initial)
           "aggregated child did not use gallery tile width";
         require
           (List.exists
              (function
                | Lui_protocol.SetProp (n, ImageFitValue, StringValue "fill") -> n = node
                | _ -> false)
              initial)
           "gallery tile did not preserve proportional crop")
      images;
    require
      (List.exists
         (function
           | Lui_protocol.SetProp (_, OrientationValue, StringValue "horizontal") -> true
           | _ -> false)
         initial)
      "direct children did not share a horizontal gallery";
    ignore (Lui_app.dispatch_event app (Lui_protocol.Press (List.nth images 1)));
    ignore (Lui_app.flush app);
    let preview =
      List.find_map
        (function
          | Lui_protocol.CreateExtension (node, "journal-image-preview", _) -> Some node
          | _ -> None)
        (ops ())
    in
    require (Option.is_some preview) "gallery child press did not open native preview";
    require
      (List.exists
         (function
           | Lui_protocol.SetExtensionProp (node, "payload", StringValue json) ->
             Some node = preview
             && Yojson.Safe.Util.member "selected_index" (Yojson.Safe.from_string json)
                = `Int 1
           | _ -> false)
         (ops ()))
      "gallery preview selected a different child")
;;

let test_image_children_load_without_title_flash () =
  let entry, views, first, second = child_gallery_fixture () in
  let initial_entry =
    projected_entry
      [ 0, graph_node ~id:block_id ~parent:page_id "Parent prose"
      ; 1, graph_node ~file_type:"png" ~id:(asset_id first) ~parent:block_id "camera.png"
      ]
  in
  let events = ref [] in
  let current = ref None in
  let slot = Signal.state_slot "child-gallery-late-fixture" in
  let view =
    V.of_lui (Lui_elements.scoped (fun context ->
      let state =
        Signal.state_at
          context.ui_scheduler
          context.ui_state_scope
          slot
          (initial_entry, [])
      in
      current := Some state;
      Lui_elements.dyn
        ~equal:( = )
        (fun (entry, views) ->
           Ui.mount
             (projected_row
                ~views
                ~on_event:(fun event -> events := event :: !events)
                entry))
        (Signal.value state)))
  in
  let columns operations =
    List.filter_map
      (function
        | Lui_protocol.CreateNode (node, Column) -> Some node
        | _ -> None)
      operations
  in
  let root_requested id =
    List.exists
      (fun (event : Journal_media_view.event) -> event.action = Root && event.root = id)
      !events
  in
  with_mounted view (fun app ops ->
    require
      (not (has_text (ops ()) "camera.png"))
      "image filename flashed before media query completed";
    let initial_columns = columns (ops ()) in
    List.iter
      (fun node -> ignore (Lui_app.dispatch_event app (Lui_protocol.Appear node)))
      initial_columns;
    ignore (Lui_app.flush app);
    require
      (root_requested (asset_id first))
      "first hidden image child was not discovered";
    events := [];
    Signal.set (Option.get !current) (entry, []);
    ignore (Lui_app.flush app);
    require
      (not (has_text (ops ()) "asset-portrait.jpg"))
      "late child title flashed before its media query completed";
    let new_columns =
      List.filter (fun node -> not (List.mem node initial_columns)) (columns (ops ()))
    in
    (* The host sends appearance only for newly mounted children. Retained
       parent columns do not get another onAppear when children arrive. *)
    List.iter
      (fun node -> ignore (Lui_app.dispatch_event app (Lui_protocol.Appear node)))
      new_columns;
    ignore (Lui_app.flush app);
    require
      (root_requested (asset_id second))
      "lazy child arrival relied on a second parent appearance";
    Signal.set (Option.get !current) (entry, views);
    ignore (Lui_app.flush app);
    require
      (image_paths (ops ()) = [ "/tmp/synthetic-first.png"; "/tmp/synthetic-second.jpg" ])
      "late image metadata did not produce ordered gallery";
    let image =
      List.find_map
        (function
          | Lui_protocol.SetProp (node, PathValue, StringValue "/tmp/synthetic-first.png")
            -> Some node
          | _ -> None)
        (ops ())
      |> Option.get
    in
    events := [];
    ignore (Lui_app.dispatch_event app (Lui_protocol.Appear image));
    ignore (Lui_app.flush app);
    require
      (List.exists
         (fun (event : Journal_media_view.event) ->
            event.action = Asset && event.root = asset_id first)
         !events)
      "aggregated image download event was routed to its parent instead of owner")
;;

let test_top_image_asset_has_no_filename_body () =
  let image = media_item 81 "png" (File "/tmp/synthetic-root.png") None in
  let entry =
    projected_entry
      [ 0, graph_node ~file_type:"png" ~id:(asset_id image) ~parent:page_id "camera.png" ]
  in
  with_mounted
    (projected_row
       ~views:[ asset_id image, media_state [ image ] ]
       ~on_event:ignore
       entry)
    (fun _ ops ->
       require
         (not (has_text (ops ()) "camera.png"))
         "top-level image asset filename is prose";
       require
         (image_paths (ops ()) = [ "/tmp/synthetic-root.png" ])
         "top image asset was hidden with its title")
;;

(* Availability is runtime state, but the frame contract is owned by the public
   row renderer and graph image metadata, not the download reducer. *)
let check_stable_image_slots ~entry ~images ~width ~height =
  let current = ref None in
  let slot = Signal.state_slot "stable-image-slot-fixture" in
  let views presentation count =
    images
    |> List.mapi (fun index item ->
      ( asset_id item
      , media_state (if index < count then [ { item with presentation } ] else []) ))
  in
  let view =
    V.of_lui (Lui_elements.scoped (fun context ->
      let state = Signal.state_at context.ui_scheduler context.ui_state_scope slot [] in
      current := Some state;
      Lui_elements.dyn
        ~equal:( = )
        (fun views -> Ui.mount (projected_row ~views ~on_event:ignore entry))
        (Signal.value state)))
  in
  with_mounted view (fun app ops ->
    let slot_nodes operations =
      List.filter_map
        (function
          | Lui_protocol.SetProp (node, AccessibilityIdentifier, StringValue name)
            when String.starts_with ~prefix:"journal-image-slot:" name -> Some (name, node)
          | _ -> None)
        operations
    in
    let initial = slot_nodes (ops ()) in
    require
      (List.length initial = List.length images)
      "known image graph metadata must reserve final slots before descriptors arrive";
    List.iter
      (fun item ->
         require
           (List.mem_assoc ("journal-image-slot:" ^ asset_id item) initial)
           "reserved slot lost graph asset identity")
      images;
    let check () =
      let operations = ops () in
      let dropped = dropped_wire_nodes operations in
      List.iter
        (fun (_, node) ->
           let prop property =
             List.fold_left
               (fun value -> function
                  | Lui_protocol.SetProp (id, p, v) when id = node && p = property ->
                    Some v
                  | Lui_protocol.RemoveProp (id, p) when id = node && p = property -> None
                  | _ -> value)
               None
               operations
           in
           require
             (prop WidthValue = Some (IntValue width)
              && prop HeightValue = Some (IntValue height))
             "image availability changed the final slot dimensions";
           require
             (not (Hashtbl.mem dropped node))
             "image availability replaced a reserved slot")
        initial
    in
    check ();
    List.iter
      (fun next ->
         Signal.set (Option.get !current) next;
         ignore (Lui_app.flush app);
         check ())
      [ views (Placeholder "Waiting for file") 1
      ; views (Placeholder "Loading") (List.length images)
      ; views (File "/tmp/synthetic-first.png") 1
      ; views (File "/tmp/synthetic-first.png") (List.length images)
      ; views Hidden (List.length images)
      ; []
      ; views (Placeholder "Retrying file") (List.length images)
      ; views (File "/tmp/synthetic-first.png") (List.length images)
      ])
;;

let test_known_single_slot_survives_availability () =
  let first = media_item 91 "png" Hidden None in
  let entry =
    projected_entry
      [ 0, graph_node ~id:block_id ~parent:page_id "Short body"
      ; 1, graph_node ~file_type:"png" ~id:(asset_id first) ~parent:block_id "camera.png"
      ]
  in
  check_stable_image_slots ~entry ~images:[ first ] ~width:102 ~height:102
;;

let test_known_root_slot_survives_availability () =
  let first = media_item 92 "png" Hidden None in
  let entry =
    projected_entry
      [ 0, graph_node ~file_type:"png" ~id:(asset_id first) ~parent:page_id "camera.png" ]
  in
  check_stable_image_slots ~entry ~images:[ first ] ~width:102 ~height:102
;;

let test_known_gallery_slots_survive_separate_arrivals () =
  let entry, _, first, second = child_gallery_fixture () in
  check_stable_image_slots ~entry ~images:[ first; second ] ~width:90 ~height:90
;;

let test_native_list_payload_binds_nested_contents () =
  let module N = V.Native_list in
  let row key = N.row ~key:(Ui.Key.string key) (V.text key) in
  let nested =
    N.disclosure_row
      ~key:(Ui.Key.string "parent")
      ~expanded:true
      ~on_expanded_changed:(Ui.Event.Handler.create (fun _ -> ()))
      ~label:(V.text "parent")
      [ row "child-a"; row "child-b" ]
  in
  let flat =
    N.expansion_row
      ~key:(Ui.Key.string "flat")
      ~expanded:false
      ~expansion_test_id:(Ui.Test_id.string "flat-toggle")
      ~expansion_label:"Toggle flat"
      ~expansion_owner:"parent"
      ~hidden:true
      ~on_expanded_changed:(Ui.Event.Handler.create (fun _ -> ()))
      (V.text "flat")
  in
  let view =
    N.vertical
      ~style:Plain
      [ N.section
          ~key:(Ui.Key.string "first")
          ~header:(V.text "first-header")
          ~footer:(V.text "first-footer")
          [ row "first-row"; nested; flat ]
      ; N.section
          ~key:(Ui.Key.string "second")
          ~header:(V.text "second-header")
          [ row "second-row" ]
      ]
  in
  with_mounted view (fun _ ops ->
    let ops = ops () in
    let list_node =
      List.find_map
        (function
          | Lui_protocol.CreateExtension (node, identifier, _)
            when identifier = Journal_lui_native.list_identifier -> Some node
          | _ -> None)
        ops
      |> Option.get
    in
    let payload =
      List.find_map
        (function
          | Lui_protocol.SetExtensionProp (node, "payload", StringValue value)
            when node = list_node -> Some (Yojson.Basic.from_string value)
          | _ -> None)
        ops
      |> Option.get
    in
    let member key = function
      | `Assoc fields -> List.assoc key fields
      | _ -> fail "expected list payload object"
    in
    let optional_member key = function
      | `Assoc fields -> List.assoc_opt key fields
      | _ -> fail "expected list payload object"
    in
    let children =
      List.filter_map
        (function
          | Lui_protocol.InsertChild (parent, child, index) when parent = list_node ->
            Some (index, child)
          | _ -> None)
        ops
    in
    let text_at = function
      | `Int index ->
        let child = List.assoc index children in
        List.find_map
          (function
            | Lui_protocol.SetProp (node, TextValue, StringValue value) when node = child
              -> Some value
            | _ -> None)
          ops
        |> Option.get
      | _ -> fail "expected mounted content index"
    in
    let rec check_row row =
      let key = member "key" row in
      require
        (key = `String (text_at (member "content_index" row)))
        "row index bound another row's content";
      (match key with
       | `String "flat" ->
         require (member "expanded" row = `Bool false) "flat expansion state missing";
         require
           (optional_member "expansion_test_id" row = Some (`String "flat-toggle"))
           "flat expansion accessibility identifier missing";
         require
           (optional_member "expansion_label" row = Some (`String "Toggle flat"))
           "flat expansion accessibility label missing";
         require
           (optional_member "expansion_owner" row = Some (`String "parent"))
           "flat expansion owner missing";
         require (optional_member "hidden" row = Some (`Bool true)) "flat hidden state missing"
       | _ -> ());
      match member "type" row with
      | `String "disclosure" ->
        (match member "children" row with
         | `List rows -> List.iter check_row rows
         | _ -> fail "expected disclosure children")
      | _ -> ()
    in
    match member "sections" payload with
    | `List sections ->
      List.iter
        (fun section ->
           let key = member "key" section in
           (match key with
            | `String key ->
              require
                (text_at (member "header_index" section) = key ^ "-header")
                "section header bound another child"
            | _ -> fail "expected section key");
           (match key, optional_member "footer_index" section with
            | `String "second", None -> ()
            | `String "first", Some index ->
              require
                (text_at index = "first-footer")
                "section footer bound another child"
            | _ -> fail "generated optional footer binding differs");
           match member "rows" section with
           | `List rows -> List.iter check_row rows
           | _ -> fail "expected section rows")
        sections
    | _ -> fail "expected list sections")
;;

(* The Store subscription lifetime and the mounted component composition have
   no pure reducer owner. Exercise their public APIs with valid runtime views;
   transfer requests and leases remain covered by their state owners. *)
let mounted_nodes ops property expected =
  let values = Hashtbl.create 64 in
  let track_teardown = track_wire_teardown (Hashtbl.remove values) in
  List.iter
    (fun op ->
       track_teardown op;
       match op with
       | Lui_protocol.SetProp (node, key, value) when key = property ->
         Hashtbl.replace values node value
       | Lui_protocol.RemoveProp (node, key) when key = property ->
         Hashtbl.remove values node
       | Lui_protocol.SetExtensionProp (node, "payload", StringValue json)
         when property = Lui_protocol.TextValue ->
         (match Yojson.Basic.Util.member "text" (Yojson.Basic.from_string json) with
          | `String text -> Hashtbl.replace values node (Lui_protocol.StringValue text)
          | _ -> ())
       | _ -> ())
    ops;
  Hashtbl.fold
    (fun node value nodes -> if value = expected then node :: nodes else nodes)
    values
    []
;;

let mounted_node ops property expected =
  match mounted_nodes ops property expected with
  | [ node ] -> node
  | nodes -> fail "expected one current node, found %d" (List.length nodes)
;;

let current_text ops text =
  mounted_nodes ops Lui_protocol.TextValue (Lui_protocol.StringValue text) <> []
;;

let require_nodes_retained nodes operations =
  let dropped = dropped_wire_nodes operations in
  List.iter
    (fun node ->
       require
         (not (Hashtbl.mem dropped node))
         "item presentation dropped an unaffected body, slot, or sibling node")
    nodes
;;

let test_reactive_child_gallery_routes_and_preserves_siblings () =
  let module Store = Journal_media_view.Store in
  let entry, views, first, second = child_gallery_fixture ~duplicates:true () in
  let store = Store.create () in
  List.iter (fun (root, view) -> Store.update store ~root (Some view)) views;
  let events = ref [] in
  with_mounted
    (projected_row
       ~store
       ~views
       ~on_event:(fun event -> events := event :: !events)
       entry)
    (fun app ops ->
       let node key value = mounted_node (ops ()) key (Lui_protocol.StringValue value) in
       let first_slot =
         node AccessibilityIdentifier ("journal-image-slot:" ^ asset_id first)
       in
       let second_slot =
         node AccessibilityIdentifier ("journal-image-slot:" ^ asset_id second)
       in
       let body = node TextValue "Parent prose" in
       let sibling = node PathValue "/tmp/synthetic-second.jpg" in
       let assert_event owner token =
         events := [];
         let image = node AccessibilityIdentifier ("journal-media:" ^ token) in
         ignore (Lui_app.dispatch_event app (Lui_protocol.Appear image));
         ignore (Lui_app.flush app);
         require
           (List.exists
              (fun (event : Journal_media_view.event) ->
                 event.action = Asset && event.root = owner && event.asset = token)
              !events)
           "gallery appearance used an obsolete parent/child descriptor owner"
       in
       assert_event (asset_id first) first.token;
       List.iter
         (fun presentation ->
            Store.update
              store
              ~root:(asset_id first)
              (Some (media_state [ { first with presentation } ]));
            ignore (Lui_app.flush app);
            require_nodes_retained [ first_slot; second_slot; body; sibling ] (ops ());
            require
              (node AccessibilityIdentifier ("journal-image-slot:" ^ asset_id first)
               = first_slot)
              "availability replaced its reserved image slot";
            require
              (node PathValue "/tmp/synthetic-second.jpg" = sibling)
              "availability replaced the sibling image")
         [ Journal_media.Hidden
         ; Placeholder "Loading"
         ; File "/tmp/reactive-child.png"
         ];
       assert_event (asset_id first) first.token;
       (* Removing a child descriptor rebinds the slot to an existing parent
         reference. Restoring it must restore its own event/Store subscription. *)
       Store.update store ~root:(asset_id first) None;
       ignore (Lui_app.flush app);
       assert_event block_id first.token;
       let rebound =
         { first with
           token = "child-rebound"
         ; presentation = Journal_media.File "/tmp/rebound-child.png"
         }
       in
       Store.update store ~root:(asset_id first) (Some (media_state [ rebound ]));
       ignore (Lui_app.flush app);
       assert_event (asset_id first) rebound.token;
       Store.update
         store
         ~root:block_id
         (Some
            (media_state
               [ { first with presentation = File "/tmp/parent-only.png" }; second ]));
       ignore (Lui_app.flush app);
       require
         (mounted_nodes (ops ()) PathValue (StringValue "/tmp/parent-only.png") = [])
         "parent duplicate overrode the child's own descriptor";
       Store.update
         store
         ~root:(asset_id first)
         (Some
            (media_state
               [ { rebound with presentation = File "/tmp/rebound-current.png" } ]));
       ignore (Lui_app.flush app);
       ignore (node PathValue "/tmp/rebound-current.png");
       require
         (mounted_nodes (ops ()) PathValue (StringValue "/tmp/rebound-child.png") = [])
         "rebound item kept an obsolete file path";
       (* Actual structure removal/addition retains the graph-known gallery slot. *)
       Store.update store ~root:block_id (Some (media_state [ second ]));
       Store.update store ~root:(asset_id first) None;
       ignore (Lui_app.flush app);
       require
         (mounted_nodes
            (ops ())
            AccessibilityIdentifier
            (StringValue ("journal-image-slot:" ^ asset_id first))
          <> [])
         "descriptor removal lost the graph-known gallery slot";
       require
         (mounted_nodes (ops ()) PathValue (StringValue "/tmp/rebound-current.png") = [])
         "descriptor removal kept a stale file";
       Store.update store ~root:(asset_id first) (Some (media_state [ first ]));
       ignore (Lui_app.flush app);
       assert_event (asset_id first) first.token)
;;

let test_reactive_nonimage_structure_and_presentation () =
  let module Store = Journal_media_view.Store in
  let pdf = media_item 111 "pdf" (Placeholder "Waiting for file") (Some 32476L) in
  let txt = media_item 112 "txt" (File "/tmp/reactive-notes.txt") None in
  let store = Store.create () in
  Store.update store ~root:block_id (Some (media_state [ pdf ]));
  let view =
    Journal_media_view.view
      ~store
      ~scope:"reactive-files"
      ~root:block_id
      ~on_event:ignore
      (V.text "Persistent file body")
  in
  with_mounted
    (V.column [ view; V.text "Unaffected outer sibling" ])
    (fun app ops ->
       let body = mounted_node (ops ()) TextValue (StringValue "Persistent file body") in
       let sibling =
         mounted_node (ops ()) TextValue (StringValue "Unaffected outer sibling")
       in
       let update view =
         Store.update store ~root:block_id view;
         ignore (Lui_app.flush app)
       in
       update
         (Some (media_state [ { pdf with presentation = File "/tmp/reactive-plan.pdf" } ]));
       require
         (current_text (ops ()) "PDF attachment")
         "PDF readiness did not render its file card";
       require
         (current_text (ops ()) "PDF · 32.5 KB")
         "PDF card lost actual descriptor metadata";
       require_nodes_retained [ body; sibling ] (ops ());
       update
         (Some (media_state [ { pdf with presentation = Failed "Unable to open file" } ]));
       require
         (current_text (ops ()) "Unable to open file" && not(current_text (ops ()) "Retry"))
         "local nonimage failure lost its error or exposed Retry";
       require
         (not (current_text (ops ()) "PDF attachment"))
         "nonimage failure kept its old file card";
       update
         (Some
            { (media_state [ pdf; txt ]) with
              more = true
            ; error = Some "Metadata unavailable"
            });
       require
         (current_text (ops ()) "TXT attachment"
          && current_text (ops ()) "Next attachments"
          && current_text (ops ()) "Metadata unavailable")
         "structure addition lost file/pagination/error chrome";
       let rebound =
         { pdf with token = "pdf-rebound"; presentation = File "/tmp/new-plan.pdf" }
       in
       update (Some (media_state [ rebound ]));
       require
         ((not (current_text (ops ()) "TXT attachment"))
          && (not (current_text (ops ()) "Next attachments"))
          && not (current_text (ops ()) "Metadata unavailable"))
         "structure removal retained old chrome";
       update
         (Some
            (media_state [ { rebound with presentation = Placeholder "Loading" } ]));
       require
         (current_text (ops ()) "Loading")
         "replacement token did not get a fresh item subscription";
       update None;
       require
         ((not (current_text (ops ()) "Loading"))
          && not (current_text (ops ()) "Retry"))
         "empty structure kept an attachment item";
       require
         (current_text (ops ()) "Persistent file body"
          && current_text (ops ()) "Unaffected outer sibling")
         "empty structure lost the block body or outside sibling")
;;

let test_reactive_media_subscription_disposal_and_epoch () =
  let module Store = Journal_media_view.Store in
  let counts = Hashtbl.create 8 in
  let observe name =
    Hashtbl.replace
      counts
      name
      (1 + Option.value (Hashtbl.find_opt counts name) ~default:0)
  in
  let count name = Option.value (Hashtbl.find_opt counts name) ~default:0 in
  let store = Store.create ~observe () in
  let item = media_item 121 "png" (File "/tmp/lifetime-a.png") None in
  Store.update store ~root:block_id (Some (media_state [ item ]));
  let mounted = ref None in
  let view =
    V.of_lui (Lui_elements.scoped (fun context ->
      let state = Signal.state context.ui_scheduler true in
      mounted := Some state;
      Lui_elements.dyn
        ~equal:Bool.equal
        (fun show ->
           if show
           then
             Ui.mount
               (Journal_media_view.view
                  ~store
                  ~on_region:observe
                  ~scope:"lifetime"
                  ~root:block_id
                  ~on_event:ignore
                  (V.text "Lifetime body"))
           else Lui_elements.column [])
        (Signal.value state)))
  in
  with_mounted view (fun app ops ->
    let update item =
      Store.update store ~root:block_id (Some (media_state [ item ]));
      ignore (Lui_app.flush app)
    in
    let toggle show =
      Signal.set (Option.get !mounted) show;
      ignore (Lui_app.flush app)
    in
    toggle false;
    Hashtbl.clear counts;
    update { item with presentation = File "/tmp/while-unmounted.png" };
    require
      (count "media-item-notify" = 0
       && count "media-structure-notify" = 0
       && count "media-item-build" = 0
       && count "media-structure-build" = 0)
      "disposed media scope still had an active subscriber";
    toggle true;
    require
      (mounted_nodes (ops ()) PathValue (StringValue "/tmp/while-unmounted.png") <> [])
      "same-root remount did not read the latest Store item";
    Hashtbl.clear counts;
    update { item with presentation = File "/tmp/lifetime-b.png" };
    require
      (count "media-item-notify" = 1 && count "media-item-build" = 1)
      "same-root remount kept duplicate or missing subscribers";
    Store.reset store;
    Hashtbl.clear counts;
    update { item with presentation = File "/tmp/old-epoch-hidden.png" };
    require
      (count "media-item-notify" = 0 && count "media-structure-notify" = 0)
      "reset did not fence previous-epoch subscribers";
    toggle false;
    toggle true;
    Hashtbl.clear counts;
    update { item with presentation = File "/tmp/new-epoch-current.png" };
    require
      (count "media-item-notify" = 1 && count "media-item-build" = 1)
      "new epoch remount kept obsolete subscribers";
    require
      (mounted_nodes (ops ()) PathValue (StringValue "/tmp/new-epoch-current.png") <> [])
      "new epoch item did not reach the mounted file image")
;;

(* Preview composition is owned by the mounted media view, rather than a pure
   reducer. Drive public Press/extension events and Store updates at that boundary. *)
let gallery_preview ops =
  let node =
    List.find_map
      (function
        | Lui_protocol.CreateExtension (node, "journal-image-preview", _) -> Some node
        | _ -> None)
      ops
  in
  Option.bind node (fun node ->
    List.find_map
      (function
        | Lui_protocol.SetExtensionProp (id, "payload", StringValue json) when id = node
          -> Some (node, Yojson.Safe.from_string json)
        | _ -> None)
      (List.rev ops))
;;

let preview_item ?(video = false) path =
  `Assoc [ "path", `String path; "video", `Bool video ]
;;

let test_gallery_preview_order_selection_and_leases () =
  let entry, views, first, second = child_gallery_fixture ~duplicates:true () in
  let events = ref [] in
  let store = seeded_media_store views in
  with_mounted
    (projected_row
       ~store
       ~views
       ~on_event:(fun event -> events := event :: !events)
       entry)
    (fun app ops ->
       let image =
         mounted_node (ops ()) PathValue (StringValue "/tmp/synthetic-second.jpg")
       in
       ignore (Lui_app.dispatch_event app (Press image));
       ignore (Lui_app.flush app);
       let node, payload =
         match gallery_preview (ops ()) with
         | Some preview -> preview
         | None -> fail "multi-image press did not mount the native image preview"
       in
       let open Yojson.Safe.Util in
       require
         (member "items" payload
          = `List
              [ preview_item "/tmp/synthetic-first.png"
              ; preview_item "/tmp/synthetic-second.jpg"
              ]
         )
         "preview did not preserve displayed order or included PDF/grandchildren";
       require
         (member "selected_index" payload = `Int 1)
         "preview must start at the clicked image";
       let held =
         List.filter
           (fun (event : Journal_media_view.event) ->
              event.action = Preview && event.visible)
           !events
       in
       require (List.length held = 2) "preview must retain both image leases";
       require
         (List.map (fun (e : Journal_media_view.event) -> e.root) (List.rev held)
          = [ asset_id first; asset_id second ])
         "preview lease owner must be the asset's source row";
       require
         (List.length
            (List.sort_uniq
               String.compare
               (List.map (fun (e : Journal_media_view.event) -> e.slot) held))
          = 2)
         "gallery lease slots must not replace each other";
       events := [];
       let values =
         Lui_protocol.String_map.empty
         |> Lui_protocol.String_map.add "id" (Lui_protocol.IntValue 1)
         |> Lui_protocol.String_map.add
              "payload"
              (Lui_protocol.StringValue {|{"type":"dismiss"}|})
       in
       ignore
         (Lui_app.dispatch_event
            app
            (ExtensionEvent (node, "journal-image-preview", "event", values)));
       ignore (Lui_app.flush app);
       require
         (List.length
            (List.filter
               (fun (event : Journal_media_view.event) ->
                  event.action = Preview && not event.visible)
               !events)
          = 2)
         "closing preview must release all gallery references")
;;

let test_gallery_preview_filters_unavailable_and_closes_on_retirement () =
  let ready = media_item 81 "png" (File "/tmp/ready.png") None in
  let other = media_item 82 "jpg" (File "/tmp/other.jpg") None in
  let clip = media_item 86 "mov" (File "/tmp/clip.mov") None in
  let items =
    [ ready
    ; media_item 83 "pdf" (File "/tmp/document.pdf") None
    ; media_item 84 "png" (Placeholder "Unavailable") None
    ; clip
    ; media_item 85 "png" (External "https://example.com/photo.png") None
    ]
  in
  let root = asset_id ready in
  let store = seeded_media_store [ root, media_state items; block_id, media_state [ other ] ] in
  let events = ref [] in
  with_mounted
    (Journal_media_view.view
       ~store
       ~scope:"preview-retirement"
       ~root
       ~known_images:[ root, "png" ]
       ~preview_roots:[ root, Some "png"; block_id, None ]
       ~on_event:(fun event -> events := event :: !events)
       (V.text "Fixture"))
    (fun app ops ->
       let image = mounted_node (ops ()) PathValue (StringValue "/tmp/ready.png") in
       ignore (Lui_app.dispatch_event app (Press image));
       ignore (Lui_app.flush app);
       let _, payload =
         match gallery_preview (ops ()) with
         | Some preview -> preview
         | None -> fail "ready image group did not open native preview"
       in
       require
         (Yojson.Safe.Util.member "items" payload
          = `List
              [ preview_item ~video:true "/tmp/clip.mov"
              ; preview_item "/tmp/ready.png"
              ; preview_item "/tmp/other.jpg"
              ])
         "preview lost the mixed media order or included an unavailable file";
       require
         (Yojson.Safe.Util.member "selected_index" payload = `Int 1)
         "the opened image must keep its position after the video";
       events := [];
       let retired =
         List.map
           (fun (item : Journal_media_runtime.item) ->
              if item.token = clip.token
              then { item with presentation = Placeholder "Removed" }
              else item)
           items
       in
       Journal_media_view.Store.update
         store
         ~root
         (Some (media_state retired));
       ignore (Lui_app.flush app);
       require
         (List.length
            (List.filter
               (fun (event : Journal_media_view.event) ->
                  event.action = Preview && not event.visible)
               !events)
          = 3)
         "retiring a preview member must release the whole gallery")
;;

let test_single_image_save_preview_and_document_compatibility () =
  List.iter
    (fun (file_type, path) ->
       let item = media_item 91 file_type (File path) None in
       with_mounted (media_view [ item ]) (fun app ops ->
         let node =
           if Journal_media_view.is_image_type file_type
           then mounted_node (ops ()) PathValue (StringValue path)
           else mounted_node (ops ()) TextValue (StringValue "PDF attachment")
         in
         ignore (Lui_app.dispatch_event app (Press node));
         ignore (Lui_app.flush app);
         if Journal_media_view.is_image_type file_type
         then (
           let _, payload =
             match gallery_preview (ops ()) with
             | Some preview -> preview
             | None -> fail "single image did not mount the Save-enabled native preview"
           in
           require
             (Yojson.Safe.Util.member "items" payload = `List [ preview_item path ]
              && Yojson.Safe.Util.member "selected_index" payload = `Int 0)
             "single image preview payload changed")
         else (
           let _, payload =
             match gallery_preview (ops ()) with
             | Some preview -> preview
             | None -> fail "document did not keep native file preview"
           in
           require
             (Yojson.Safe.Util.member "document" payload = `Bool true)
             "document unexpectedly exposed image Save")))
    [ "png", "/tmp/single-image.png"; "pdf", "/tmp/single-document.pdf" ]
;;

let test_gallery_disposal_releases_preview_references_once () =
  let items =
    [ media_item 92 "png" (File "/tmp/dispose-a.png") None
    ; media_item 93 "jpg" (File "/tmp/dispose-b.jpg") None
    ]
  in
  let store = seeded_media_store [ block_id, media_state items ] in
  let events = ref [] in
  with_mounted
    (Journal_media_view.view
       ~store
       ~scope:"gallery-disposal"
       ~root:block_id
       ~on_event:(fun event -> events := event :: !events)
       (V.text "Fixture"))
    (fun app ops ->
       let node = mounted_node (ops ()) PathValue (StringValue "/tmp/dispose-b.jpg") in
       ignore (Lui_app.dispatch_event app (Press node));
       ignore (Lui_app.flush app);
       events := [];
       ignore (Lui_app.dispose app);
       let releases () =
         List.length
           (List.filter
              (fun (event : Journal_media_view.event) ->
                 event.action = Preview && not event.visible)
              !events)
       in
       require (releases () = 2) "disposing row must release both preview references";
       Journal_media_view.Store.update store ~root:block_id None;
       require (releases () = 2) "disposed preview subscriptions released twice")
;;

(* Presentation defects cannot be reproduced by reducer transitions: the reducer
   already requests the sheet/preview correctly. Exercise the public renderer
   and native event contract without duplicating Worker or storage coverage. *)
let test_sheet_has_native_navigation_and_keeps_cancel_delivery () =
  let check label =
    let closed = ref 0 in
    let close =
      V.button
        ~role:Cancel
        ~on_press:(Ui.Event.Handler.create (fun _ -> incr closed))
        ~child:(V.label ~title:(V.text label) ~icon:(V.symbol ~name:"xmark" ()) ())
        ()
    in
    let content =
      V.text "Sheet content"
      |> V.Body.static
      |> V.Body.toolbar
           ~items:
             [ V.Toolbar.item
                 ~key:(Ui.Key.string "close")
                 ~placement:Cancellation_action
                 close
             ]
    in
    let dismissed = ref false in
    let view =
      V.Sheet.create
        ~title:"Diagnostics"
        ~presented:true
        ~on_presented_changed:
          (Ui.Event.Handler.create (function
             | Ui.Event.Payload.Bool false -> dismissed := true
             | _ -> ()))
        ~sizing:Form
        ~detents:[ Large ]
        ~content
        (V.empty ())
    in
    with_mounted view (fun app ops ->
      let sheet =
        List.find_map
          (function
            | Lui_protocol.CreateNode (node, Sheet) -> Some node
            | _ -> None)
          (ops ())
        |> Option.get
      in
      require
        (List.exists
           (function
             | Lui_protocol.SetProp (node, StyleClass, StringValue style)
               when node = sheet ->
               List.mem "navigation-content" (String.split_on_char ' ' style)
             | _ -> false)
           (ops ()))
        "sheet has no native navigation host for its Close toolbar";
      let close =
        List.find_map
          (function
            | Lui_protocol.CreateNode (node, Button) -> Some node
            | _ -> None)
          (ops ())
        |> Option.get
      in
      let property key =
        List.find_map
          (function
            | Lui_protocol.SetProp (node, actual, value) when node = close && actual = key
              -> Some value
            | _ -> None)
          (List.rev (ops ()))
      in
      require
        (property InlineIconName = Some (StringValue "app:xmark"))
        "missing native close glyph";
      require
        (property AccessibilityLabel = Some (StringValue label))
        "close lost its accessible name";
      require
        (property TextValue <> Some (StringValue label))
        "cancellation still displays text";
      require
        (property WidthValue = Some (IntValue 44)
         && property HeightValue = Some (IntValue 44))
        "cancellation target is smaller than 44pt";
      ignore (Lui_app.dispatch_event app (Press close));
      ignore (Lui_app.flush app);
      require (!closed = 1) "Close action no longer reaches its owner";
      ignore (Lui_app.dispatch_event app (Dismiss sheet));
      ignore (Lui_app.flush app);
      require !dismissed "interactive dismissal no longer reaches its owner")
  in
  List.iter check [ "Close"; "Cancel" ]
;;

let test_labeled_content_keeps_interactive_value () =
  let pressed = ref 0 in
  let value =
    V.button
      ~on_press:(Ui.Event.Handler.create (fun _ -> incr pressed))
      ~child:(V.text "Retry")
      ()
  in
  with_mounted
    (V.labeled_content ~label:(V.text "Connection") ~value ())
    (fun app ops ->
       let button =
         List.find_map
           (function
             | Lui_protocol.CreateNode (node, Button) -> Some node
             | _ -> None)
           (ops ())
       in
       require (Option.is_some button) "interactive labeled value became static text";
       ignore (Lui_app.dispatch_event app (Press (Option.get button)));
       ignore (Lui_app.flush app);
       require (!pressed = 1) "labeled value lost its action")
;;

let test_timeline_document_title_follows_its_asset_child () =
  let entry, views, _, _ = child_gallery_fixture ~document_order:"0" () in
  with_mounted (projected_row ~views ~on_event:ignore entry) (fun app ops ->
    let card = mounted_node (ops ()) TextValue (StringValue "PDF attachment") in
    ignore (Lui_app.dispatch_event app (Press card));
    ignore (Lui_app.flush app);
    let _, payload =
      match gallery_preview (ops ()) with
      | Some preview -> preview
      | None -> fail "document child preview missing"
    in
    require
      (Yojson.Safe.Util.member "title" payload = `String "plan.pdf")
      "document child used its parent's prose as the friendly title")
;;

let test_document_preview_preserves_friendly_title_path_and_lease () =
  List.iter
    (fun file_type ->
       let path = "/tmp/immutable-checksum." ^ file_type in
       let title = "旅行计划与会议记录." ^ file_type in
       let item = media_item 99 file_type (File path) None in
       let events = ref [] in
       let store = seeded_media_store [ block_id, media_state [ item ] ] in
       with_mounted
         (Journal_media_view.view
            ~store
            ~title
            ~scope:"friendly-document-title"
            ~root:block_id
            ~on_event:(fun event -> events := event :: !events)
            (V.text title))
         (fun app ops ->
            let node =
              mounted_node
                (ops ())
                TextValue
                (StringValue (String.uppercase_ascii file_type ^ " attachment"))
            in
            ignore (Lui_app.dispatch_event app (Press node));
            ignore (Lui_app.flush app);
            let preview, payload =
              match gallery_preview (ops ()) with
              | Some preview -> preview
              | None -> fail "document preview dropped its friendly graph title"
            in
            let member = Yojson.Safe.Util.member in
            require
              (member "document" payload = `Bool true
               && member "title" payload = `String title)
              "document preview lost its title or exposed image actions";
            require
              (member "items" payload = `List [ preview_item path ])
              "friendly title must not rename the immutable cached file";
            let values =
              Lui_protocol.String_map.empty
              |> Lui_protocol.String_map.add "id" (Lui_protocol.IntValue 1)
              |> Lui_protocol.String_map.add
                   "payload"
                   (Lui_protocol.StringValue {|{"type":"dismiss"}|})
            in
            ignore
              (Lui_app.dispatch_event
                 app
                 (ExtensionEvent (preview, "journal-image-preview", "event", values)));
            ignore (Lui_app.flush app);
            let count visible =
              List.length
                (List.filter
                   (fun (event : Journal_media_view.event) ->
                      event.action = Preview && event.visible = visible)
                   !events)
            in
            require
              (count true = 1 && count false = 1)
              "document dismissal must release exactly its own retained file lease"))
    [ "pdf"; "txt" ]
;;

let test_detail_uses_shared_capture_control () =
  let projection : Journal_graph_projection.detail =
    { root = block (); children = { blocks = []; continuation = None } }
  in
  let routes =
    (Result.get_ok (Journal_routes.Test.initial ()))
    |> fun routes ->
    (open_detail_fixture routes ~block_id:block_id ~request_generation:1L)
    |> fun routes ->
    (Journal_routes.Test.step routes (Detail_loaded (1L, projection))).next
  in
  List.iter
    (fun write_enabled ->
       let actions = ref [] in
       let body =
         Application.For_testing.detail_page ~routes ~write_enabled (fun action ->
           actions := action :: !actions)
       in
       with_mounted (V.Body.Private.to_widget body) (fun app ops ->
         (* Pure routes cannot reproduce native positional-slot mounting. The
            public renderer must retain its body without an empty toolbar slot. *)
         let header =
           List.find_map
             (function
               | Lui_protocol.SetExtensionProp (id, "payload", StringValue value)
                 when Yojson.Basic.Util.member "mode" (Yojson.Basic.from_string value)
                      = `String "detail" -> Some id
               | _ -> None)
             (ops ())
           |> Option.get
         in
         let slots =
           List.filter_map
             (function
               | Lui_protocol.InsertChild (parent, child, _) when parent = header ->
                 Some child
               | _ -> None)
             (ops ())
         in
         require
           (List.length slots = 2)
           "Detail native Chrome must retain body and one options control";
         require
           (List.length (mounted_nodes (ops ()) AccessibilityLabel (StringValue "Block options")) = 1)
           "Detail must have one discoverable options menu";
         let captures =
           mounted_nodes (ops ()) AccessibilityLabel (StringValue "Capture")
         in
         require (List.length captures = 1) "Detail must have one shared Capture control";
         List.iter
           (fun label ->
              require
                (mounted_nodes (ops ()) AccessibilityLabel (StringValue label) = [])
                "Detail retains removed toolbar action %s"
                label)
           [ "Append"; "Attach file" ];
         ignore (Lui_app.dispatch_event app (Press (List.hd captures)));
         ignore (Lui_app.flush app);
         require
           (!actions = if write_enabled then [ Application.For_testing.Append ] else [])
           "Detail Capture failed to dispatch through its current write gate"))
    [ true; false ]
;;

let test_detail_three_tiers_keep_deep_order_and_plain_rows () =
  let id n = Printf.sprintf "20000000-0000-4000-a000-%012d" n in
  let root = block ~source:"周末去山里走走，\n顺便记录这次路线和沿途的风景。" ()
    |> Journal_model.with_tag_titles ~tag_titles:[ "周末"; "trip" ] in
  let child = block ~id:(id 2) ~parent_id:block_id ~source:"出发前的准备" () in
  let grandchild = block ~id:(id 3) ~parent_id:(id 2) ~source:"带上雨衣和充电宝\n下载离线地图" () in
  let deep = block ~id:(id 4) ~parent_id:(id 3) ~source:"更深一层，完整保留中文内容" () in
  let deeper = block ~id:(id 5) ~parent_id:(id 4) ~source:"第四层以下仍然可以阅读" () in
  let tail = List.init 5 (fun n -> block ~id:(id (n + 6)) ~parent_id:(id (n + 5))
    ~source:("深层正文 " ^ String.concat " " (List.init 40 (fun _ -> "Long readable text")))
    ~child_count:(if n = 4 then 0 else 1) ()) in
  let sibling = block ~id:(id 11) ~parent_id:block_id ~source:"沿途记录" ~child_count:0 () in
  let projection root children : Journal_graph_projection.detail =
    { root; children = { blocks = children; continuation = None } }
  in
  let routes = (Result.get_ok (Journal_routes.Test.initial ()))
    |> fun t -> (open_detail_fixture t ~block_id:block_id ~request_generation:1L)
    |> fun t -> (Journal_routes.Test.step t (Detail_loaded (1L, (projection root [ child; sibling ])))).next
  in
  let pages =
    [ projection child [grandchild]; projection grandchild [deep]
    ; projection deep [deeper]; projection deeper [List.hd tail]; projection sibling [] ]
    @ List.mapi (fun index root -> projection root
        (if index = 4 then [] else [List.nth tail (index + 1)])) tail in
  let rec complete routes =
    match Journal_routes.initial_load routes with
    | None -> routes
    | Some (_, parent) ->
      let routes, requests = route_graph_requests routes Load_initial in
      let generation = match requests with
        | [Journal_graph_request.Load_detail {limit=128;request_generation;_}] -> request_generation
        | _ -> fail "Initial composition must use a bounded owned read" in
      let page = List.find (fun page -> Journal_model.id page.Journal_graph_projection.root=parent) pages in
      complete (Journal_routes.Test.step routes (Detail_loaded (generation, page))).next
  in
  let routes = complete routes in
  let body = Application.For_testing.detail_page ~routes ~write_enabled:true ignore in
  with_mounted (V.Body.Private.to_widget body) (fun _ ops ->
    let payloads = List.filter_map (function
      | Lui_protocol.SetExtensionProp (_, "payload", StringValue s) -> Some (Yojson.Basic.from_string s)
      | _ -> None) (ops ()) in
    let list = List.find (fun p -> Yojson.Basic.Util.member "sections" p <> `Null) payloads in
    let rows = Yojson.Basic.Util.(list |> member "sections" |> to_list |> List.hd |> member "rows" |> to_list) in
    require (List.length rows = 11) "Detail flattens only visual layout, preserving all loaded descendants and order";
    require (List.map (Yojson.Basic.Util.member "key") rows =
      List.map (fun b -> `String ("block:" ^ Journal_model.id b))
        ([ root; child; grandchild; deep; deeper ] @ tail @ [ sibling ])) "Detail changes owner traversal order";
    List.iter (fun row ->
      require (Yojson.Basic.Util.member "type" row = `String "row") "Detail retains disclosure nesting";
      require (Yojson.Basic.Util.member "separator" row = `String "hidden") "Detail retains hierarchy separators") rows;
    let labels = List.filter (fun p -> Yojson.Basic.Util.member "mode" p = `String "detail-text") payloads in
    require (has_row_metadata (ops ()) "tags" (`List [`String "周末"; `String "trip"]))
      "Detail drops owned tags";
    let expected = [ root, 0; child, 1; grandchild, 2; deep, 2; deeper, 2; sibling, 1 ]
      @ List.map (fun block -> block, 2) tail in
    List.iter (fun (block, level) ->
      let label = List.find (fun p -> Yojson.Basic.Util.member "id" p = `String ("detail-block:" ^ Journal_model.id block)) labels in
      require (Yojson.Basic.Util.member "level" label = `Int level) "Detail loses the three-level typography cap";
      require (Yojson.Basic.Util.member "text" label <> `Null) "Detail drops long or Chinese text") expected)
;;

(* Row typography/layout have no reducer owner. Mount the public row boundary
   to verify all ten levels without a graph or an Apple host. *)
let test_detail_lui_shallow_indentation_keeps_content_and_actions () =
  let depths = List.init 10 Fun.id @ [ -1; max_int ] in
  let insets = List.map (fun depth ->
    let pressed = ref false in
    let body = V.button
      ~on_press:(Ui.Event.Handler.create (fun _ -> pressed := true))
      ~child:(V.text "完整正文 bold link reference\nLong body remains available") ()
      |> V.with_test_id (Ui.Test_id.string "detail-layout-body") in
    with_mounted (Journal_header.detail_row ~depth body) (fun app ops ->
      let body_node = mounted_node (ops ()) AccessibilityIdentifier (StringValue "detail-layout-body") in
      let parent = List.find_map (function
        | Lui_protocol.InsertChild (parent, child, _) when child = body_node -> Some parent
        | _ -> None) (ops ()) |> Option.get in
      let prop key = List.find_map (function
        | Lui_protocol.SetProp (node, name, value) when node = parent && name = key -> Some value
        | _ -> None) (ops ()) in
      require (List.exists (function
        | Lui_protocol.CreateNode (node, Column) when node = parent -> true
        | _ -> false) (ops ())) "Detail row layout must be owned by an existing LUI column";
      let integer key = match prop key with
        | Some (IntValue value) -> value
        | _ -> fail "Detail row is missing explicit paragraph layout" in
      let inset = integer MarginLeft in
      require (inset >= 0 && inset <= 73) "Detail indentation consumes the body width";
      require (prop CrossAlignment = Some (StringValue "start")) "Detail body must stay leading aligned";
      require (prop BackgroundValue = None && prop BorderWidth = None) "Detail adds card or hierarchy chrome";
      require (integer MarginTop = (if depth = 1 then 16 else 4)) "Detail primary branches need more space than parent-child rows";
      require (integer MarginBottom = 4) "Detail row paragraph spacing changes across deep body levels";
      require (current_text (ops ()) "完整正文 bold link reference\nLong body remains available") "Detail row loses its content";
      ignore (Lui_app.dispatch_event app (Press body_node));
      ignore (Lui_app.flush app);
      require !pressed "Detail row intercepts its child action";
      inset)) depths in
  let rec monotonic = function
    | left :: (right :: _ as rest) -> require (left < right) "Detail flattens distinct real depths"; monotonic rest
    | _ -> () in
  let ten = List.filteri (fun index _ -> index < 10) insets in
  monotonic ten;
  require (ten = [ 0; 16; 32; 40; 48; 53; 58; 63; 68; 73 ])
    "Detail should increase each level while preserving deep mobile body width";
  require (List.nth insets 10 = List.hd insets) "Negative depth must use root layout";
  require (List.nth insets 11 = List.nth insets 9) "Out-of-range depth must stay bounded"
;;

let test_detail_flat_branch_has_no_collapse_action () =
  let child = block ~id:"20000000-0000-4000-a000-000000000002" ~parent_id:block_id ~child_count:0 () in
  let projection : Journal_graph_projection.detail =
    { root = block (); children = { blocks = [ child ]; continuation = None } } in
  let routes = (Result.get_ok (Journal_routes.Test.initial ()))
    |> fun t -> (open_detail_fixture t ~block_id:block_id ~request_generation:1L)
    |> fun t -> (Journal_routes.Test.step t (Detail_loaded (1L, projection))).next in
  let routes, requests = route_graph_requests routes Load_initial in
  let generation = match requests with
    | [Journal_graph_request.Load_detail {request_generation;_}] -> request_generation
    | _ -> fail "Flat child composition needs one initial read" in
  let routes =
    (Journal_routes.Test.step routes (Detail_loaded (generation, {root=child;children={blocks=[];continuation=None}}))).next
  in
  let actions = ref [] in
  let body = Application.For_testing.detail_page ~routes ~write_enabled:true (fun a -> actions := a :: !actions) in
  with_mounted (V.Body.Private.to_widget body) (fun app ops ->
    dispatch_row_action app (native_list_node (ops ())) ("block:" ^ block_id) "collapse";
    dispatch_row_action app (native_list_node (ops ())) ("block:" ^ block_id) "expand";
    require (!actions = []) "Detail retains a collapse/expand action";
    let payloads = List.filter_map (function
      | Lui_protocol.SetExtensionProp (_, "payload", StringValue s) -> Some (Yojson.Basic.from_string s)
      | _ -> None) (ops ()) in
    let list = List.find (fun p -> Yojson.Basic.Util.member "sections" p <> `Null) payloads in
    let rows = Yojson.Basic.Util.(list |> member "sections" |> to_list |> List.hd |> member "rows" |> to_list) in
    List.iter (fun row ->
      let menu = Yojson.Basic.Util.member "context_menu" row in
      let actions = if menu = `Null then [] else Yojson.Basic.Util.(menu |> member "actions" |> to_list) in
      require (not (List.exists (fun action ->
        List.mem (Yojson.Basic.Util.member "key" action) [ `String "collapse"; `String "expand" ]) actions))
        "Detail menu advertises collapse/expand") rows)
;;

(* Composition and native placement have no pure reducer owner. Exercise the
   public mounted controls, including visibility updates without remounting. *)
let test_feedback_reuses_lui_inset_and_keeps_control_events () =
  let current = ref None in
  let pressed = ref [] in
  let action name =
    V.button ~on_press:(Ui.Event.Handler.create (fun _ -> pressed := name :: !pressed))
      ~child:(V.text name) ()
  in
  let slot = Signal.state_slot "feedback-visibility" in
  let view = V.of_lui (Lui_elements.scoped (fun context ->
    let visible = Signal.state_at context.ui_scheduler context.ui_state_scope slot false in
    current := Some visible;
    Lui_elements.dyn (fun visible ->
      Journal_header.feedback ~key:(Ui.Key.string "feedback-owner") ~top:false ~visible
        ~compact:(action "Compact action") ~expanded:(action "Expanded action")
        (V.Body.static (V.text "Retained body"))
      |> V.Body.Private.to_widget |> Ui.mount)
      (Signal.value visible)))
  in
  with_mounted view (fun app ops ->
    let inset = List.find_map (function
      | Lui_protocol.CreateNode (id, EdgeInset) -> Some id | _ -> None) (ops ()) in
    require (Option.is_some inset) "feedback still uses an application native layout";
    let inset = Option.get inset in
    let initial = ops () in
    require (mounted_nodes initial EdgeValue (StringValue "bottom") = [ inset ])
      "feedback lost its requested native edge";
    require (mounted_nodes initial Visible (BoolValue false) = [ inset ])
      "feedback lost initial hidden state";
    require (has_text initial "Retained body") "hidden feedback lost its body";
    let controls = List.map (fun label ->
      mounted_nodes initial TextValue (StringValue label) |> List.hd)
      [ "Compact action"; "Expanded action" ] in
    Signal.set (Option.get !current) true;
    ignore (Lui_app.flush app);
    require (mounted_nodes (ops ()) Visible (BoolValue true) = [ inset ])
      "feedback visibility failed to update the existing native inset";
    List.iter (fun id -> ignore (Lui_app.dispatch_event app (Press id))) controls;
    ignore (Lui_app.flush app);
    require (List.rev !pressed = [ "Compact action"; "Expanded action" ])
      "feedback candidates lost their public control events";
    require (not (List.exists (function
      | Lui_protocol.DropNode id -> id = inset || List.mem id controls
      | _ -> false) (ops ()))) "visibility remounted the feedback owner or controls")
;;

let test_bottom_controls_reuse_lui_inset_and_keep_capture () =
  let pressed = ref false in
  let ignored = Ui.Event.Handler.create (fun _ -> ()) in
  let body = Journal_header.detail ~capture_enabled:true
      ~on_capture:(Ui.Event.Handler.create (fun _ -> pressed := true))
      ~copy_enabled:true ~on_copy:ignored ~copy_feedback:None
      (V.Body.static (V.text "Scrolling body")) in
  with_mounted (V.Body.Private.to_widget body) (fun app ops ->
    let inset = List.find_map (function
      | Lui_protocol.CreateNode (id, EdgeInset) -> Some id | _ -> None) (ops ()) in
    require (Option.is_some inset) "bottom controls still use an application native layout";
    let inset = Option.get inset in
    require (mounted_nodes (ops ()) EdgeValue (StringValue "bottom") = [ inset ])
      "bottom controls lost native safe-area placement";
    require (has_text (ops ()) "Scrolling body") "bottom controls lost scrolling content";
    let capture = mounted_nodes (ops ()) AccessibilityLabel (StringValue "Capture") |> List.hd in
    ignore (Lui_app.dispatch_event app (Press capture)); ignore (Lui_app.flush app);
    require !pressed "native inset swallowed the shared Capture event")
;;


let test_detail_initial_blank_preserves_chrome () =
  let routes =
    open_detail_fixture (Result.get_ok (Journal_routes.Test.initial ())) ~block_id:block_id ~request_generation:700L
  in
  let body = Application.For_testing.detail_page ~routes ~write_enabled:true ignore in
  with_mounted (V.Body.Private.to_widget body) (fun _ ops ->
    require (not (current_text (ops ()) "Loading block")) "initial grace period renders loading";
    (* Native Chrome requires two positional children even for a blank body;
       the pure route owner cannot reproduce this mounting contract. *)
    let header = List.find_map (function
      | Lui_protocol.SetExtensionProp (id, "payload", StringValue value)
        when Yojson.Basic.Util.member "mode" (Yojson.Basic.from_string value)
             = `String "detail" -> Some id
      | _ -> None) (ops ()) |> Option.get in
    let slots = List.filter_map (function
      | Lui_protocol.InsertChild (parent, child, _) when parent = header -> Some child
      | _ -> None) (ops ()) in
    require (List.length slots = 2) "blank body removes native Detail Chrome";
    require (List.length (mounted_nodes (ops ()) AccessibilityLabel (StringValue "Block options")) = 1) "initial grace period drops the existing menu")
;;

(* Known graph asset identity must reserve its slot before media descriptors or
   files arrive. This composition is not reproducible in the route reducer. *)
let test_detail_known_image_reserves_initial_slot () =
  let root = Journal_model.with_asset_file_type (block ~source:"Image attachment" ()) ~asset_file_type:(Some "jpg") in
  let routes =
    open_detail_fixture (Result.get_ok (Journal_routes.Test.initial ())) ~block_id:block_id ~request_generation:701L
  in
  let routes =
    (Journal_routes.Test.step routes (Detail_loaded (701L, {root;children={blocks=[];continuation=None}}))).next
  in
  let body = Application.For_testing.detail_page ~routes ~write_enabled:true ignore in
  with_mounted (V.Body.Private.to_widget body) (fun _ ops ->
    require (List.length (mounted_nodes (ops ()) AccessibilityIdentifier (StringValue ("journal-image-slot:" ^ block_id))) = 1) "Detail known image has no stable slot before descriptor arrival";
    require (current_text (ops ()) "Waiting for file") "known slot does not explain pending media")
;;

let test_status_property_identity_preserved () =
  let module G = Logseq_db_types.Graph_types in
  let module P = Journal_graph_projection in
  let uuid n =
    G.Uuid.of_string (Printf.sprintf "b1000000-0000-4000-8000-%012d" n) |> Result.get_ok
  in
  let page : G.page =
    { uuid = uuid 1
    ; name = "Synthetic"
    ; title = "Synthetic"
    ; kind = Ordinary_page
    ; created_at_ms = 1788192000000L
    ; updated_at_ms = 1788192000000L
    ; recycled = false
    ; tags = []
    ; properties = []
    }
  in
  let property value : G.property_summary =
    { uuid = uuid 2
    ; ident = "logseq.property/status"
    ; title = "Status"
    ; schema =
        { property_type = Default; cardinality = One; hidden = false; public = false }
    ; values = [ Default_value value ]
    ; values_truncated = false
    }
  in
  let context : P.time_context = { localtime = Unix.gmtime } in
  let member n properties : P.block_member =
    { revision = "synthetic"
    ; block =
        { uuid = uuid n
        ; title = "Long **rich text** ((b1000000-0000-4000-8000-000000000080))"
        ; parent = page.uuid
        ; page = page.uuid
        ; order = string_of_int n
        ; created_at_ms = 1788192000000L
        ; updated_at_ms = 1788192000000L
        ; refs = [ uuid 80 ]
        ; tags = []
        ; properties
        ; reactions = []
        ; bot_authored = false
        }
    }
  in
  (* Projection is the narrow public pure owner: exercise actual legal property
     values, without injecting an already-failed Worker result into routes. *)
  List.iter
    (fun target ->
       let properties = [ property target ] in
       let root = member 3 properties in
       let children = List.init 10 (fun n -> member (n + 4) properties) in
       let detail =
         P.detail_on_page
           ~page
           ~time_context:context
           ~root
           { Journal_graph_projection.items = children; continuation = None }
       in
       let detail =
         match detail with
         | Ok x -> x
         | Error e -> failwith e
       in
       require
         (List.length detail.children.blocks = 10)
         "status discarded detail siblings";
       List.iter
         (fun model ->
            require
              (Journal_model.task_state model <> No_status)
              "selected status became absent";
            require
              (Journal_model.properties model = properties)
              "status property reference changed";
            require
              (String.length (Journal_model.source model) > 0)
              "status discarded rich source")
         (detail.root :: detail.children.blocks))
    [ G.Uuid.to_string (uuid 99); G.Uuid.to_string (uuid 100) ]
;;

let test_native_sync_entry_is_bound_and_scoped () =
  let calls = ref 0 in
  let no_op = Ui.Event.Handler.create (fun _ -> ()) in
  List.iter (fun enabled ->
    let view = Journal_native_collection.view
      ~key:(Ui.Key.string "sync-list") ~test_id:(Ui.Test_id.string "sync-list")
      ~rows:[] ~scroll_target:None
      ?on_sync:(if enabled then Some (Ui.Event.Handler.create (fun _ -> incr calls)) else None)
      ~on_scroll_completed:no_op ~actions_enabled:true ~on_visible_range:no_op
      ~on_open:no_op ~on_status:no_op ~on_delete:no_op ~on_copy:no_op
      ~on_copy_reference:no_op ~children:[] ()
      |> V.Body.Private.to_widget in
    with_mounted view (fun app ops ->
      let node = native_list_node (ops ()) in
      let before = !calls in
      dispatch_list_payload app node {|{"type":"sync"}|};
      require (!calls = before + (if enabled then 1 else 0))
        "native sync trigger did not use the mounted optional callback";
      dispatch_list_payload app node {|{"type":"unknown-sync"}|};
      require (!calls = before + (if enabled then 1 else 0))
        "unknown native event triggered sync")) [false; true]
;;

(* These are renderer-owned controls; pure request reducers cannot express their presence. *)
let test_local_error_views_have_no_retry () =
  let noop _=() in
  let check label view = with_mounted view (fun _ ops ->
    require(not(has_text(ops()) "Retry") && not(has_text(ops()) "Retry local open")
      && not(has_text(ops()) "Retry statuses")) "%s exposed a local Retry" label) in
  List.iter(fun props->check "local manager" (Journal_manager_view.view props ~on_action:noop |> V.Body.Private.to_widget))
    [Journal_manager_view.Account_failure;
     Failed{message="Synthetic local open failed";recovery=Some(Retry_local "synthetic");choose_graph=true}];
  check "local Detail" (Journal_detail_view.view
    {content=Failed "Synthetic local read failed";scope="synthetic-detail";enabled=true;copy_enabled=false;
     copy_feedback=None;import_request=Journal_asset_import.file_request ~id:1;import_completion=None;
     render_title=(fun source->Journal_model.Title.render source);status_name=(fun _->"");platform="test"}
    ~render_media:(fun ~known_images:_ ~title:_ ~root:_ body->body)
    ~on_scroll_completed:(Ui.Event.Handler.create ignore) ~on_action:noop |> V.Body.Private.to_widget);
  check "local status catalog" (Journal_status_view.view
    {catalog=Rrbvec.empty;page=0;error=Some "Synthetic catalog read failed";complete=false;
     lookup_status=(fun _->None);current=Journal_model.No_status;id="synthetic";
     tokens=Journal_visual_tokens.resolve ~brightness:Light ~high_contrast:false}
    ~on_action:noop |> V.Body.Private.to_widget);
  check "local attachment" (media_view [media_item 1 "jpg" (Failed "Synthetic local read failed") None])
;;

let tests =
  [ "local error views have no Retry", test_local_error_views_have_no_retry
  ; "native sync entry binding", test_native_sync_entry_is_bound_and_scoped
  ; ( "Database status identity preserves complete detail"
    , test_status_property_identity_preserved )
  ; ( "Typed properties omitted from Timeline"
    , test_property_values_are_not_timeline_children )
  ; ( "Detail named properties and status"
    , test_detail_preserves_named_properties_and_independent_status )
  ]
  @ [ "Detail initial blank preserves chrome", test_detail_initial_blank_preserves_chrome
    ; "Detail known image initial slot", test_detail_known_image_reserves_initial_slot
    ]
  @ [ ( "Feedback native inset visibility and events"
      , test_feedback_reuses_lui_inset_and_keeps_control_events )
    ; ( "Bottom native inset retains Capture"
      , test_bottom_controls_reuse_lui_inset_and_keep_capture )
    ]
  @ [ ( "Detail LUI shallow indentation and child events"
      , test_detail_lui_shallow_indentation_keeps_content_and_actions )
    ; ( "Detail three typography tiers and deep flat rows"
      , test_detail_three_tiers_keep_deep_order_and_plain_rows )
    ; ( "Detail flat branch removes collapse"
      , test_detail_flat_branch_has_no_collapse_action )
  ] @
  [ "Detail shared Capture control", test_detail_uses_shared_capture_control
  ; ( "timeline asset child preview title"
    , test_timeline_document_title_follows_its_asset_child )
  ; ( "native sheet navigation and cancellation"
    , test_sheet_has_native_navigation_and_keeps_cancel_delivery )
  ; "interactive labeled value", test_labeled_content_keeps_interactive_value
  ; ( "document friendly title and lease"
    , test_document_preview_preserves_friendly_title_path_and_lease )
  ; ( "single image save preview and document compatibility"
    , test_single_image_save_preview_and_document_compatibility )
  ; ( "gallery disposal releases once"
    , test_gallery_disposal_releases_preview_references_once )
  ; ( "gallery preview order selection and leases"
    , test_gallery_preview_order_selection_and_leases )
  ; ( "gallery preview filtering and retirement"
    , test_gallery_preview_filters_unavailable_and_closes_on_retirement )
  ; ( "native status Picker contracts"
    , test_status_picker_keeps_accessible_group_and_selection )
    ; ( "independent mounted input revisions"
      , test_mounted_input_revisions_remain_independent )
  ; ( "Timeline native Status/Delete callbacks"
    , test_timeline_native_status_delete_callbacks )
  ; ( "Timeline return targets presented first date"
    , test_timeline_return_targets_presented_first_date )
  ; ( "native action rejection"
    , test_native_row_actions_ignore_disabled_missing_and_malformed )
  ; "nested native action owners", test_native_nested_row_actions_bind_current_owner
  ; "retired native action owners", test_native_retired_row_actions_do_not_execute
  ; ( "reactive gallery owner routing and sibling identity"
    , test_reactive_child_gallery_routes_and_preserves_siblings )
  ; ( "reactive nonimage structure and presentation"
    , test_reactive_nonimage_structure_and_presentation )
  ; ( "reactive media subscriber lifetime"
    , test_reactive_media_subscription_disposal_and_epoch )
  ; ( "detail media without asset actions"
    , test_detail_media_preserves_rendering_without_asset_actions )
  ; ( "image dimension cache remount and LRU eviction"
    , test_image_dimension_cache_survives_remount_and_evicts_oldest )
    ; ( "native list nested content bindings"
      , test_native_list_payload_binds_nested_contents )
  ; "known single image stable slot", test_known_single_slot_survives_availability
  ; "known root image stable slot", test_known_root_slot_survives_availability
  ; "known gallery stable slots", test_known_gallery_slots_survive_separate_arrivals
  ; "direct image child composition", test_direct_image_children_share_parent_gallery
  ; "late image child discovery", test_image_children_load_without_title_flash
  ; "top image asset body", test_top_image_asset_has_no_filename_body
  ; "scoped theme wire properties", test_scoped_theme_wire_properties
  ; "loading indicator and message", test_loading_keeps_indicator_and_message
  ; "rich title reference navigation", test_rich_title_reference_navigation
  ; "shared mldoc title runs", test_mldoc_titles_share_runs
  ; "graph tags choose block presentation", test_tags_choose_block_presentation
  ; "detail bottom scroll state", test_detail_bottom_scroll_state
  ; "detail reveal token survives bottom scroll", test_detail_reveal_token_survives_bottom_scroll
  ; "UUID reference body and summary", test_reference_body_and_summary
  ; "status and tags mount", test_status_and_tags_mount
  ; "preloaded Timeline creator", test_preloaded_timeline_creator_survives_presentation_reset
  ; "timeline no chevron", test_timeline_has_no_chevron
  ; "Timeline four visual lines", test_timeline_body_four_lines
  ; "Timeline Options menu", test_timeline_options_menu
  ; "single image beside body", test_single_image_beside_body
  ; "LUI image gallery and preview", test_images_use_lui_gallery_and_preview
  ; "file card metadata", test_file_cards_use_actual_metadata
  ; "unavailable attachment retry", test_attachment_unavailable_keeps_retry
  ; "empty media", test_empty_media_has_no_attachment_chrome
  ; "timeline media targets", test_timeline_media_targets
  ; "native LUI events", test_native_lui_events
  ]
;;

let () =
  let failed =
    List.filter_map
      (fun (name, run) ->
         Printf.printf "running %s\n%!" name;
         try
           run ();
           None
         with
         | error ->
           Printf.eprintf "%s: %s\n%!" name (Printexc.to_string error);
           Some name)
      tests
  in
  if failed <> [] then fail "Failed: %s" (String.concat ", " failed)
;;
