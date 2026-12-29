
open Lui_protocol
open Lui_elements

type model =
  { observed : string
  ; expanded : bool
  }

type action =
  | Observe of string
  | Expand of bool

let initial = { observed = "No action"; expanded = true }

let reducer model = function
  | Observe value -> { model with observed = value }
  | Expand value ->
    { observed = "expanded:parent:" ^ string_of_bool value; expanded = value }
;;

let outline_list ~expanded send : Lui_elements.t =
  let module Ui = Journal_view in
  let module V = Ui.View in
  let module N = V.Native_list in
  let label value = V.of_lui (text ~value []) in
  let row id title =
    let action = V.Context_menu.action ~key:(Ui.Key.string "delete")
      ~role:Destructive ~title:"Delete"
      ~on_press:(Ui.Event.Handler.create (fun _ -> ignore (send (Observe ("delete:" ^ id))))) ()
    in
    N.row ~key:(Ui.Key.string id) ~separator:Hidden
      ~context_menu:(V.Context_menu.create ~actions:[action] ()) (label title)
  in
  let parent = N.disclosure_row ~key:(Ui.Key.string "parent") ~separator:Hidden
    ~expanded ~on_expanded_changed:(Ui.Event.Handler.create (function
      | Ui.Event.Payload.Bool value -> ignore (send (Expand value))
      | _ -> ())) ~label:(label "Parent row")
    [row "child" "Child row"; row "branch" "Unloaded branch row"]
  in
  N.vertical ~key:(Ui.Key.string "outline") ~style:Plain
    [N.section ~key:(Ui.Key.string "rows") ~separator:Hidden
      [parent; row "sibling" "Sibling row"]]
  |> Ui.mount
;;

let view _context model_source send =
  column
    ~gap:16
    [ text
        ~value_signal:(map (fun (model : model) -> "Observed: " ^ model.observed) model_source)
        []
    ; dyn
        ~equal:(fun (left : model) (right : model) -> left.expanded = right.expanded)
        (fun model -> outline_list ~expanded:model.expanded send)
        model_source
    ]
;;


let latest_patch = ref ""
let current_app : (model, action) Lui_app.reducer_app option ref = ref None

let backend profile =
  { backend_profile = profile
  ; apply_batch =
      (fun batch ->
        latest_patch := Lui_wire.encode_batch batch;
        true)
  }
;;

let app () =
  match !current_app with
  | Some value -> value
  | None -> invalid_arg "Outline probe is not started"
;;

let init platform_code host_code _payload =
  latest_patch := "";
  let value =
    Lui_app.create_with_extensions
      ~virtual_rows:(Lui_native_bridge.virtual_rows_supported host_code)
      (backend (Lui_native_bridge.profile platform_code host_code))
      Journal_lui_native.registry
      initial
      reducer
      view
  in
  current_app := Some value;
  ignore (Lui_app.start value);
  ignore (Lui_app.flush value);
  !latest_patch
;;

let dispatch event =
  latest_patch := "";
  ignore (Lui_app.dispatch_event (app ()) event);
  ignore (Lui_app.flush (app ()));
  !latest_patch
;;

let extension_event node name payload =
  latest_patch := "";
  match !current_app with
  | None -> ""
  | Some value ->
    let runtime = Lui_app.runtime value in
    (match Lui_runtime.extension_identifier runtime node with
     | None -> ""
     | Some identifier ->
       (match Lui_json.parse_values payload with
        | exception Lui_json.Parse_error _ -> ""
        | values ->
          (match Lui_extension.schema runtime.runtime_extension_registry identifier with
           | Some schema
             when String.equal identifier schema.Lui_extension.extension_identifier
                  && Lui_extension.event_payload_supported schema name values ->
             ignore
               (Lui_app.dispatch_event value
                  (Lui_protocol.ExtensionEvent (node, identifier, name, values)));
             ignore (Lui_app.flush value);
             !latest_patch
           | Some _ | None -> "")))
;;

let pump () =
  latest_patch := "";
  ignore (Lui_app.flush (app ()));
  !latest_patch
;;

let dispose () =
  latest_patch := "";
  Option.iter (fun value -> ignore (Lui_app.dispose value)) !current_app;
  current_app := None;
  !latest_patch
;;

let root_node () = Lui_app.root_node (app ())

let native_hooks : Journal_bridge.hooks =
  { init
  ; dispatch
  ; extension_event
  ; pump
  ; platform_event = (fun _ -> ())
  ; platform_response = (fun _ -> ())
  ; platform_failure = (fun _ -> ())
  ; dispose
  ; root_node
  }
;;

let () = Journal_bridge.register native_hooks
