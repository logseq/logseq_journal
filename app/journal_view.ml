[@@@ocaml.warning "-69"]

(* Journal view shim over lui elements.

   This module preserves the shape of the previous BonsaiSwiftUI view API
   (V.*, Ui.Event.*, Ui.Key, Ui.Test_id, Ui.Style, Ui.Text_editing,
   Ui.Native_widget, Ui.View.Native_list, ...) on top of Lui_elements so the
   application layer ports mechanically.  Elements carry their optional key
   and test_id so [For_testing] can recover them like the old widget
   identity did. *)

(* Dynamically bound by the owning Application only while it dispatches a
   mounted event. Restoring the previous handler also handles nested dispatch. *)
let event_error_handler = ref (fun (_ : string) -> ())

let with_event_error_handler handler f =
  let previous = !event_error_handler in
  event_error_handler := handler;
  Fun.protect ~finally:(fun () -> event_error_handler := previous) f
;;

let event_decode_source = function
  | ("invalid UTF-8 field name" | "duplicate JSON field" | "invalid UTF-8 string"
    | "non-finite JSON number" | "nonstandard JSON value" | "JSON exceeds byte budget"
    | "invalid JSON value" | "Native event JSON syntax is invalid") as source -> source
  | _ -> "Native event shape is invalid"
;;

let report_event_error operation source =
  let diagnostic = Logseq_db_types.Failure_diagnostic.create
      ~operation ~reason:"parseFailed" ~source:(event_decode_source source) () in
  !event_error_handler (Logseq_db_types.Failure_diagnostic.encode diagnostic)
;;

type toolbar_control_props = { mode : string; title : string } [@@deriving yojson]

type label_content =
  { title : string
  ; icon : string option
  }

type t =
  { key : string option
  ; test_id : string option
  ; mount : Lui_elements.t
  ; label_content : label_content option
  ; control_label : string option
  }

module Key = struct
  type t = string

  let string s = s
  let int i = string_of_int i
  let int64 i = Int64.to_string i
  let to_string s = s
end

module Test_id = struct
  type t = string

  let string s = s
  let to_string s = s
end

let element ?key ?test_id mount =
  { key; test_id; mount; label_content = None; control_label = None }
;;

let mount t = t.mount
let mount_element view context parent = Lui_elements.mount context ?parent view
let custom_element ?key build = element ?key (Lui_elements.custom build)
let int_of_float_nan v = int_of_float (Float.round v)

(* LUI icon properties accept built-in names or [app:<slug>] custom names.
   Journal registers SF Symbols and app assets under their [app:]-slugged
   form (see JournalIcons.swift). *)
let journal_icon_name name =
  "app:" ^ String.map (fun c -> if c = '.' then '-' else c) name
;;

(* [Lui_elements] icon parameters are typed: Journal icons travel as
   [`app]-registered icons, which [icon_value] writes back as the same
   app:slug [journal_icon_name] produces. *)
let journal_icon name : Lui_elements.icon =
  `app (String.map (fun c -> if c = '.' then '-' else c) name)
;;

(* Navigation-bar controls keep their icon-only system-chrome presentation. *)
let icon_only = ref false

(* [set_leaf_label] records each bar-mounted control that actually collapsed
   its label to an icon; only those get the uniform 40pt control cell — a
   text button like "Close" keeps its natural width. *)
let icon_only_collapsed_nodes : int list ref = ref []

(* Leaf controls carry their label/icon as properties; each kind only accepts
   a subset of them, so apply what the node kind supports. *)
let set_leaf_label context node { title; icon } =
  let kind = Lui_ui.node_kind context node in
  let supported property = Lui_protocol.property_supported kind property in
  if not (!icon_only && Option.is_some icon)
  then (if supported Lui_protocol.TextValue then Lui_ui.text_property context node title)
  else (
    icon_only_collapsed_nodes := node :: !icon_only_collapsed_nodes;
    (* Icon-only controls keep their name on the accessibility channel; the
       schema rejects icon-only buttons with no accessible name. *)
    if supported Lui_protocol.AccessibilityLabel
    then Lui_ui.accessibility_label context node (if title = "" then " " else title);
    (* Bar glyphs render chromeless inside the capsule; the default variant
       now maps to a bordered accent button which would double-frame the
       pill. *)
    if supported Lui_protocol.VariantValue
    then Lui_ui.string_property context node Lui_protocol.VariantValue "ghost";
    if supported Lui_protocol.ForegroundValue
    then Lui_ui.foreground context node "foreground");
  Option.iter
    (fun name ->
       if supported Lui_protocol.InlineIconName
       then
         Lui_ui.string_property
           context
           node
           Lui_protocol.InlineIconName
           (journal_icon_name name))
    icon
;;

(* Element mounts that don't register a standard runtime node (placeholder
   elements, extension nodes) can't carry standard properties. *)
let node_is_standard context node =
  node <> 0
  && Option.is_none (Lui_runtime.extension_identifier context.Lui_ui.ui_application node)
;;

let modify f t =
  { t with
    mount =
      Lui_elements.custom (fun context parent ->
        let node = mount_element t.mount context parent in
        if node_is_standard context node then f context node;
        node)
  }
;;

(* Leaf labels go through [set_leaf_label]'s kind-conditional property
   writes; mounted as an in-place hook under the control's own node so it
   also works for abstract element types like [radio_el]. *)
let leaf_label (content : label_content option) : Lui_elements.t =
  Lui_elements.dynamic (fun context node ->
    Option.iter (set_leaf_label context node) content)
;;

module Event = struct
  module Payload = struct
    type text_selection =
      { start_utf16 : int
      ; end_utf16 : int
      }

    type text_edit =
      { session_id : Journal_ids.Text_input.Session_id.t
      ; local_revision : Journal_ids.Text_input.Local_revision.t
      ; base_document_revision : Journal_ids.Text_input.Document_revision.t
      ; text : string
      ; selection : text_selection
      ; composing : text_selection option
      }

    type scroll =
      { pixels : float
      ; delta : float
      }

    type visible_range =
      { first_index : int64
      ; last_exclusive : int64
      }

    type confirmation_result =
      | Action of string
      | Dismissed

    type confirmation_response =
      { token : int64
      ; result : confirmation_result
      }

    type native_list_outcome =
      | Succeeded
      | Missing_target
      | Cancelled
      | Superseded
      | Positioning_failed

    type native_list_completion =
      { token : int64
      ; outcome : native_list_outcome
      }

    type t =
      | Confirmation_response of confirmation_response
      | Unit
      | Bool of bool
      | Text of string
      | Text_edit of text_edit
      | Int of int
      | Int64 of int64
      | Int64_bool of
          { id : int64
          ; value : bool
          }
      | Int64_pair of
          { first : int64
          ; second : int64
          }
      | Float of float
      | Scroll of scroll
      | Visible_range of visible_range
      | Navigation_path_changed of Journal_ids.Navigation.Page_key.t list
      | Native_list_completion of native_list_completion
      | Event of Lui_protocol.event
  end

  module Handler = struct
    type t =
      { name : string option
      ; invoke : Payload.t -> unit
      }

    let create ?name invoke = { name; invoke }
    let name t = t.name

    module Private = struct
      let same left right = left == right
      let invoke t payload = t.invoke payload
    end
  end

  type handler = Handler.t
end

module Style = struct
  module Color = struct
    type t = string

    let clamp_component value =
      if value < 0 then 0 else if value > 255 then 255 else value
    ;;

    let rgb ~red ~green ~blue =
      Printf.sprintf
        "#%02x%02x%02x"
        (clamp_component red)
        (clamp_component green)
        (clamp_component blue)
    ;;

    let argb ~alpha ~red ~green ~blue =
      if alpha <= 0 then "transparent" else rgb ~red ~green ~blue
    ;;
  end

  module Text_style = struct
    type foreground =
      | Primary
      | Secondary

    type font_weight =
      | Regular
      | Semi_bold

    type t =
      { foreground : foreground option
      ; font_weight : font_weight option
      }

    let create ?foreground ?font_weight () = { foreground; font_weight }
  end
end

module Layout = struct
  module Edge_insets = struct
    type t = float

    let all v = v
  end

  module Alignment = struct
    type t = string
  end

  module Horizontal_alignment = struct
    type t =
      | Leading
      | Center
      | Trailing

    let to_lui : t -> Lui_elements.cross_alignment = function
      | Leading -> `start
      | Center -> `center
      | Trailing -> `end_
    ;;
  end

  module Vertical_alignment = struct
    type t =
      | Top
      | Center
      | Bottom

    let to_lui : t -> Lui_elements.cross_alignment = function
      | Top -> `start
      | Center -> `center
      | Bottom -> `end_
    ;;
  end

  module Frame_limit = struct
    type t =
      | Fixed of float
      | Fill
  end
end

module Semantics = struct
  module Role = struct
    type t =
      | Generic
      | Button
      | Link
      | Image
      | Header
      | Toggle
      | Static_text

    let equal (left : t) right = left = right

    let to_string = function
      | Generic -> "generic"
      | Button -> "button"
      | Link -> "link"
      | Image -> "image"
      | Header -> "header"
      | Toggle -> "toggle"
      | Static_text -> "static_text"
    ;;
  end

  module Children = struct
    type t =
      | Combine
      | Contain
      | Ignore
  end

  module Action = struct
    type t =
      { id : int64
      ; label : string
      }

    let create ~id ~label = { id; label }
    let id t = t.id
    let label t = t.label
    let equal left right = Int64.equal left.id right.id
  end

  type t =
    { label : string option
    ; selected : bool option
    ; live_region : bool
    ; role : Role.t option
    ; children : Children.t option
    ; actions : Action.t list option
    }

  let create
        ?label
        ?hint:_
        ?value:_
        ?role
        ?selected
        ?children
        ?hidden:_
        ?(live_region = false)
        ?heading_level:_
        ?sort_priority:_
        ?identifier:_
        ?actions
        ()
    =
    { label; selected; live_region; role; children; actions }
  ;;

  module Private = struct
    let view t =
      { label = t.label
      ; selected = t.selected
      ; live_region = t.live_region
      ; role = t.role
      ; children = t.children
      ; actions = t.actions
      }
    ;;
  end
end

module Theme = struct
  type mode =
    | System
    | Light
    | Dark

  type t =
    { mode : mode
    ; tokens : (string * Lui_ui.theme_token_value) list
    }

  let create ~mode ?(tokens = []) () = { mode; tokens }
end

module Text_editing = struct
  module Range = struct
    type t =
      { start_utf16 : int
      ; end_utf16 : int
      }

    let create ~text:_ ~start_utf16 ~end_utf16 = { start_utf16; end_utf16 }
    let start_utf16 t = t.start_utf16
    let end_utf16 t = t.end_utf16

    let equal left right =
      left.start_utf16 = right.start_utf16 && left.end_utf16 = right.end_utf16
    ;;
  end

  module Value = struct
    type t =
      { text : string
      ; selection : Range.t
      ; composing : Range.t option
      }

    let create ~text ~selection ?composing () = { text; selection; composing }
    let text t = t.text
    let selection t = t.selection
    let composing t = t.composing

    let equal left right =
      String.equal left.text right.text
      && Range.equal left.selection right.selection
      && Option.equal Range.equal left.composing right.composing
    ;;
  end

  module Utf16 = struct
    let length s =
      let count = ref 0 in
      let i = ref 0 in
      let n = String.length s in
      while !i < n do
        let byte = Char.code (String.unsafe_get s !i) in
        let advance, units =
          if byte < 0x80
          then 1, 1
          else if byte land 0xE0 = 0xC0
          then 2, 1
          else if byte land 0xF0 = 0xE0
          then 3, 1
          else if byte land 0xF8 = 0xF0
          then 4, 2
          else 1, 1
        in
        i := !i + advance;
        count := !count + units
      done;
      !count
    ;;
  end

  type update_mode =
    | Ack
    | Force_replace
    | Initiate
    | Resume

  module Keyboard = struct
    type t =
      | Default
      | Text
  end

  module Submit_label = struct
    type t =
      | Default
      | Go
      | Done
      | Return
      | Send
  end

  module Field_appearance = struct
    type t =
      | Rounded
      | Plain
  end
end

let invoke handler payload = Event.Handler.Private.invoke handler payload

(* The enclosing navigation stack publishes its pop affordance here so a
   toolbar mounted inside the current page can render the model-level back
   button, title and actions in the bar it emulates. *)
type nav_bar =
  { nav_on_change : Event.Handler.t
  ; nav_remaining : Journal_ids.Navigation.Page_key.t list
  ; nav_can_pop : bool
  ; nav_title : string
  }

let nav_bar = ref None

module View = struct
  type nonrec t = t
  type element_ = t

  module For_testing = struct
    let key t = t.key
    let test_id t = t.test_id
  end

  module Button_role = struct
    type t =
      | Normal
      | Destructive
      | Cancel

    (* Element variants are typed; [Normal] writes nothing, matching the
       mount sites that only override the variant for a non-Normal role. *)
    let lui_variant : t -> Lui_elements.variant option = function
      | Destructive -> Some `destructive
      | Cancel -> Some `secondary
      | Normal -> None
    ;;
  end

  module Button_style = struct
    type t =
      | Automatic
      | Plain
      | Bordered
      | Prominent
      | Button

    let lui_variant : t -> Lui_elements.variant = function
      | Plain -> `ghost
      | Bordered -> `outline
      | Prominent -> `primary
      | Button | Automatic -> `default
    ;;
  end

  module Progress_style = struct
    type t =
      | Linear
      | Circular
  end

  let with_test_id test_id t =
    let mount context parent =
      let node = mount_element t.mount context parent in
      (* Extension nodes carry only extension properties; standard props like
         the accessibility identifier don't apply to them. *)
      if node_is_standard context node
      then Lui_ui.accessibility_identifier context node (Test_id.to_string test_id);
      node
    in
    { t with test_id = Some (Test_id.to_string test_id); mount = Lui_elements.custom mount }
  ;;

  let of_lui mount = element mount
  let empty ?key:_ () = custom_element (fun _ _ -> 0)

  let text
        ?key
        ?(style : Style.Text_style.t option)
        ?text_align:_
        ?line_limit:_
        ?truncation:_
        value
    =
    { (element
         ?key
         (Lui_elements.text
            ~value
            ?foreground:
              (match style with
               | Some { Style.Text_style.foreground = Some Style.Text_style.Secondary; _ }
                 -> Some "secondary"
               | _ -> None)
            ?style_class:
              (match style with
               | Some
                   { Style.Text_style.font_weight = Some Style.Text_style.Semi_bold; _ }
                 -> Some "semibold"
               | _ -> None)
            []))
      with
      label_content = Some { title = value; icon = None }
    }
  ;;

  let symbol ?key ?size ?color ?rendering:_ ~name () =
    { (element
         ?key
         (Lui_elements.icon
            ~name:(journal_icon name)
            ?point_size:(Option.map int_of_float_nan size)
            ?foreground:color
            []))
      with
      label_content = Some { title = ""; icon = Some name }
    }
  ;;

  let label ?key ~title ~icon () =
    { (element ?key (Lui_elements.row [ icon.mount; title.mount ])) with
      label_content =
        Some
          { title =
              (match title.label_content with
               | Some content -> content.title
               | None -> "")
          ; icon =
              (match icon.label_content with
               | Some content -> content.icon
               | None -> None)
          }
    }
  ;;

  let divider ?key () = element ?key (Lui_elements.separator ~orientation:`horizontal [])

  let progress ?key ?value ?(style = Progress_style.Linear) () =
    element
      ?key
      (match style, value with
       | Progress_style.Circular, _ -> Lui_elements.spinner []
       | Linear, Some value -> Lui_elements.progress ~value []
       | Linear, None -> Lui_elements.spinner [])
  ;;

  let spacer ?key ?min_length:_ () = element ?key (Lui_elements.spacer [])

  let loading ?key ?(centered = false) ~message () =
    element ?key (Lui_element_combine.loading ~message ~centered ())
  ;;

  let feedback_banner ?key ?(kind = `error) ~message () =
    element ?key (Lui_element_combine.feedback_banner ~kind ~message ())
  ;;

  let row ?key ?(spacing = 16.) ?(alignment = Layout.Vertical_alignment.Center) children =
    element
      ?key
      (Lui_elements.row
         ~gap:(int_of_float_nan spacing)
         ~cross:(Layout.Vertical_alignment.to_lui alignment)
         (List.map (fun child -> child.mount) children))
  ;;

  let column
        ?key
        ?(spacing = 16.)
        ?(alignment = Layout.Horizontal_alignment.Center)
        children
    =
    element
      ?key
      (Lui_elements.column
         ~gap:(int_of_float_nan spacing)
         ~cross:(Layout.Horizontal_alignment.to_lui alignment)
         (List.map (fun child -> child.mount) children))
  ;;

  let stack ?key ?alignment:_ children =
    element ?key (Lui_elements.stack (List.map (fun child -> child.mount) children))
  ;;

  let apply_frame_limit context node _min_prop max_prop limit =
    match limit with
    | Layout.Frame_limit.Fill -> Lui_ui.grow context node 1.0
    | Fixed value -> Lui_ui.int_property context node max_prop (int_of_float_nan value)
  ;;

  let frame
        ?key:frame_key
        ?width
        ?height
        ?min_width
        ?ideal_width:_
        ?max_width
        ?min_height
        ?ideal_height:_
        ?max_height
        ?alignment:_
        t
    =
    modify
      (fun context node ->
         Option.iter (fun v -> Lui_ui.width context node (int_of_float_nan v)) width;
         Option.iter (fun v -> Lui_ui.height context node (int_of_float_nan v)) height;
         Option.iter
           (fun v -> Lui_ui.min_width context node (int_of_float_nan v))
           min_width;
         Option.iter
           (fun v -> Lui_ui.min_height context node (int_of_float_nan v))
           min_height;
         Option.iter
           (fun limit ->
              apply_frame_limit
                context
                node
                Lui_protocol.MinWidth
                Lui_protocol.MaxWidth
                limit)
           max_width;
         Option.iter
           (fun limit ->
              apply_frame_limit
                context
                node
                Lui_protocol.MinHeight
                Lui_protocol.MaxHeight
                limit)
           max_height)
      t
    |> fun result ->
    match frame_key with
    | Some key -> { result with key = Some key }
    | None -> result
  ;;

  let padding ?key:_ ~insets t =
    modify (fun context node -> Lui_ui.padding context node (int_of_float_nan insets)) t
  ;;

  let semantics ?key:_ ~properties t =
    modify
      (fun context node ->
         Option.iter
           (fun label ->
              if
                Lui_protocol.property_supported
                  (Lui_ui.node_kind context node)
                  Lui_protocol.AccessibilityLabel
              then Lui_ui.accessibility_label context node label)
           properties.Semantics.label)
      t
  ;;

  let help ?key:_ ~message:_ t = t
  let text_selection ?key:_ ~enabled:_ t = t
  let opacity ?key:_ value t = modify (fun _ _ -> ignore value) t
  let ignores_safe_area ?regions:_ ?edges:_ t = t
  let safe_area_padding ?key:_ ~insets:_ t = t

  let theme ?key:_ ~data t =
    modify
      (fun context node ->
         let kind = Lui_ui.node_kind context node in
         if
           data.Theme.tokens <> []
           && Lui_protocol.property_supported kind Lui_protocol.ThemeValue
         then Lui_ui.theme context node data.tokens;
         if Lui_protocol.property_supported kind Lui_protocol.ThemeMode
         then
           Lui_ui.theme_mode
             context
             node
             (match data.mode with
              | Theme.System -> `system
              | Theme.Light -> `light
              | Theme.Dark -> `dark))
      t
  ;;

  let background ?key:_ ?corner_radius ~color t =
    modify
      (fun context node ->
         Lui_ui.background context node color;
         Option.iter
           (fun radius -> Lui_ui.corner_radius context node (int_of_float_nan radius))
           corner_radius)
      t
  ;;

  let offset ?key:_ ?x:_ ?y:_ t = t

  let button
        ?key
        ?(enabled = true)
        ?(role = Button_role.Normal)
        ?style
        ?(autofocus = false)
        ~on_press
        ~child
        ()
    =
    let variant =
      match Button_role.lui_variant role with
      | Some _ as variant -> variant
      | None -> Option.map Button_style.lui_variant style
    in
    let result =
      element ?key (Lui_elements.scoped (fun _ ->
        let on_press () = invoke on_press Event.Payload.Unit in
        match child.label_content with
        | Some { title; icon = Some icon } when !icon_only ->
          Lui_elements.icon_button ~label:title ~icon:(journal_icon icon)
            ~disabled:(not enabled) ~autofocus ~variant:`ghost ~foreground:"foreground"
            ~on_press
            [ Lui_elements.dynamic (fun _ node ->
                icon_only_collapsed_nodes := node :: !icon_only_collapsed_nodes) ]
        | label ->
          let text = Option.fold ~none:"" ~some:(fun l -> l.title) label in
          let icon = Option.bind label (fun l -> Option.map journal_icon l.icon) in
          Lui_elements.button ~text ?icon ~disabled:(not enabled)
            ?variant ~autofocus ~on_press []))
    in
    { result with
      control_label = Option.map (fun label -> label.title) child.label_content
    }
  ;;

  let text_edit_handler ~session_id ~document_revision ~accepted_local_revision ~on_edit =
    let local_revision = ref accepted_local_revision in
    fun text ->
      local_revision := Journal_ids.Text_input.Local_revision.succ !local_revision;
      invoke
        on_edit
        (Event.Payload.Text_edit
           { session_id
           ; local_revision = !local_revision
           ; base_document_revision = document_revision
           ; text
           ; selection = { start_utf16 = 0; end_utf16 = 0 }
           ; composing = None
           })
  ;;

  (* The shared composer composite owns the content-sized capsule, bounded
     [composer-input] textarea, attachments, feedback and action row. Journal
     keeps its revision-aware edit payloads by
     translating the composer's text input through per-mount local-revision
     bookkeeping. *)
  let composer
        ?key
        ?accessibility_identifier
        ?(autofocus = false)
        ?label
        ?attachments
        ?feedback
        ~placeholder
        ~session_id
        ~document_revision
        ~accepted_local_revision
        ~value
        ~send_disabled
        ~actions
        ~on_edit
        ~on_submit
        ~on_send
        ()
    =
    element ?key (Lui_elements.scoped (fun context ->
      Lui_element_combine.composer
        ?accessibility_identifier
        ?label
        ?attachments:(Option.map (fun view -> view.mount) attachments)
        ?feedback:(Option.map (fun view -> view.mount) feedback)
        ~placeholder
        ~text:(Text_editing.Value.text value)
        ~autofocus
        ~submit_on_enter:false
        ~send_disabled_signal:(Signal.constant context.Lui_ui.ui_scheduler send_disabled)
        ~actions:(List.map (fun action -> action.mount) actions)
        ~on_input:
          (text_edit_handler
             ~session_id
             ~document_revision
             ~accepted_local_revision
             ~on_edit)
        ~on_submit:(fun () -> invoke on_submit Event.Payload.Unit)
        ~on_send:(fun () -> invoke on_send Event.Payload.Unit)
        ()))
  ;;

  type buttons_action =
    | Press of
        { buttons_action_label : string
        ; buttons_action_icon : string
        ; buttons_action_text : string option
        ; buttons_action_on_press : Event.handler
        }
    | Menu of
        { buttons_action_label : string
        ; buttons_action_icon : string
        ; buttons_action_text : string option
        ; buttons_action_menu : Lui_elements.dropdown_menu_item_el list
        ; buttons_action_on_dismiss : Event.handler option
        }

  let buttons_action ~label ~icon ?text ~on_press () =
    Press
      { buttons_action_label = label
      ; buttons_action_icon = icon
      ; buttons_action_text = text
      ; buttons_action_on_press = on_press
      }
  ;;

  (* The shared [Lui_element_combine.buttons] capsule: a single action gets
     its own capsule, several share one. The composite takes no per-action
     key, identifier, variant, or disabled state — controls that need those
     stay on [button]. *)
  let buttons ?key ~actions () =
    element
      ?key
      (Lui_element_combine.buttons
         ~actions:
           (List.map
              (fun action ->
                 match action with
                 | Press
                     { buttons_action_label = label
                     ; buttons_action_icon = icon
                     ; buttons_action_text = text
                     ; buttons_action_on_press = on_press
                     } ->
                   Lui_element_combine.Press
                     { label
                     ; icon = journal_icon icon
                     ; text
                     ; on_press = (fun _ -> invoke on_press Event.Payload.Unit)
                     }
                 | Menu
                     { buttons_action_label = label
                     ; buttons_action_icon = icon
                     ; buttons_action_text = text
                     ; buttons_action_menu = menu
                     ; buttons_action_on_dismiss = on_dismiss
                     } ->
                   Lui_element_combine.Menu
                     { label
                     ; icon = journal_icon icon
                     ; text
                     ; menu
                     ; on_dismiss =
                         Option.map (fun h _ -> invoke h Event.Payload.Unit) on_dismiss
                     })
              actions))
  ;;

  let secure_field
        ?key
        ~label
        ?(prompt = "")
        ?keyboard:_
        ?submit_label:_
        ?appearance:_
        ?(autofocus = false)
        ?(enabled = true)
        ?read_only:_
        ?submit_on_return:_
        ?max_utf8_bytes:_
        ~session_id
        ~document_revision
        ~accepted_local_revision
        ~update_mode:_
        ~value
        ~on_edit
        ~on_submit
        ~on_focus_changed:_
        ?on_limit_reached:_
        ()
    =
    element ?key (Lui_elements.scoped (fun _ ->
      Lui_elements.secure_field
        ~text:(Text_editing.Value.text value)
        ~placeholder:prompt
        ~label
        ~disabled:(not enabled)
        ~autofocus
        ~on_input:
          (text_edit_handler
             ~session_id
             ~document_revision
             ~accepted_local_revision
             ~on_edit)
        ~on_submit:(fun () -> invoke on_submit Event.Payload.Unit)
        []))
  ;;

  let labeled_content ?key ~label ~value () =
    element
      ?key
      (match label.label_content, value.label_content with
       (* Two plain texts mount the shared labeled settings row. *)
       | ( Some { title = label_text; icon = None }
         , Some { title = value_text; icon = None } ) ->
         Lui_element_combine.labeled_row ~label:label_text ~value:value_text ()
       | _ -> Lui_elements.row [ label.mount; Lui_elements.spacer []; value.mount ])
  ;;

  let content_unavailable ?key ~label ?description ?actions () =
    (* An all-text label/description maps onto the shared empty-state
       composite; richer content keeps the hand-rolled centered column. *)
    let description_text =
      match description with
      | None -> Some None
      | Some description ->
        (match description.label_content with
         | Some { title; icon = None } -> Some (Some title)
         | _ -> None)
    in
    (match label.label_content, description_text with
     | Some { title; icon }, Some description ->
       Lui_element_combine.empty_state
         ?icon:(Option.map journal_icon icon)
         ~title
         ?description
         ?actions:(Option.map (fun actions -> [ actions.mount ]) actions)
         ()
     | _ ->
       (* Grow so the column fills the page: without it the column shrinks to
          its content and the centered children end up leading-aligned. *)
       Lui_elements.column
         ~grow:1.0
         ((Lui_elements.spacer []
           :: (* The label is already a full-width row: center its own content
                 rather than nesting it (a wrapper would split the free space
                 with the label's own trailing spacer and leave the text
                 off-center). *)
              (modify (fun context node -> Lui_ui.main context node "center") label).mount
           :: Option.fold
                ~none:[]
                ~some:(fun description ->
                  [ (modify
                       (fun context node ->
                          Lui_ui.string_property
                            context
                            node
                            Lui_protocol.TextAlignment
                            "center")
                       description)
                      .mount
                  ])
                description)
          (* Center content via per-child mechanics. A cross=center column
               keeps its natural width and lands leading under the stretch
               parent's topLeading frame, so horizontal centering instead
               goes through a main=center row: the row expands to the
               offered width and packs its child between leading/trailing
               spacers. Text needs no wrapper — a set text-alignment already
               stretches it to full width. *)
          @ Option.fold
              ~none:[]
              ~some:(fun actions ->
                [ Lui_elements.row ~gap:0 ~main:`center ~cross:`center [ actions.mount ] ])
              actions
          @ [ Lui_elements.spacer [] ]))
    |> element ?key
  ;;

  let overlay ?key:_ ?alignment:_ ~overlay t =
    element ?key:t.key (Lui_elements.stack [ t.mount; overlay.mount ])
  ;;

  (* A transparent, full-area press target: PressEnabled gives the column a
     contentShape + tap gesture covering its whole bounds (the backend's
     LUIColumnPressModifier). The spacer child expands the column to fill the
     overlay stack — grow/container_relative_frame alone leave it a
     zero-height strip. *)
  let tap_area ?key ~on_press () =
    custom_element ?key (fun context parent ->
      let node =
        mount_element (Lui_elements.column ~grow:1.0 [ Lui_elements.spacer [] ]) context parent
      in
      Lui_ui.bool_property context node Lui_protocol.PressEnabled true;
      Lui_ui.on_event context node (fun event ->
        if Lui_elements.is_press event then invoke on_press Event.Payload.Unit);
      node)
  ;;

  module Keyed = struct
    type widget = t

    type nonrec t =
      { key : string
      ; view : t
      }

    let create ~key view = { key; view }
  end

  module Section = struct
    let create ?key ?header_text ?footer entries =
      custom_element ?key (fun context parent ->
        let card =
          mount_element (Lui_element_combine.settings_section
            ?title:header_text
            ~rows:(List.map (fun (entry : Keyed.t) -> entry.view.mount) entries)
            ())
            context
            parent
        in
        Option.iter (fun footer -> ignore (mount_element footer.mount context parent)) footer;
        card)
    ;;
  end

  module Form = struct
    let vertical ?key entries =
      element
        ?key
        (Lui_elements.list (List.map (fun (entry : Keyed.t) -> entry.view.mount) entries))
    ;;
  end

  module Toolbar = struct
    type placement =
      | Principal
      | Primary_action
      | Secondary_action
      | Cancellation_action

    type item =
      { item_key : string
      ; placement : placement option
      ; content : t
      }

    let item ~key ?placement content = { item_key = key; placement; content }

    (* System-chrome emulation: on iOS the previous renderer put toolbar items
       into real navigation bars — leading back affordance, centered
       principal title, and trailing icon-only actions grouped in a capsule.
       lui has no chrome node, so the shim reproduces that layout inline. *)
    let mount_icon_only (item : item) : Lui_elements.t =
      Lui_elements.custom (fun context parent ->
      let previous = !icon_only
      and previous_nodes = !icon_only_collapsed_nodes in
      icon_only := true;
      icon_only_collapsed_nodes := [];
      Fun.protect
        ~finally:(fun () ->
          icon_only := previous;
          icon_only_collapsed_nodes := previous_nodes)
        (fun () ->
           let mounted = mount_element item.content.mount context parent in
           if mounted <> 0
           then (
             Lui_ui.key context mounted item.item_key;
             (* Uniform 40pt control cell so capsule widths are predictable —
                 applied to each leaf control that collapsed to its icon. *)
             List.iter
               (fun node ->
                  if node_is_standard context node then Lui_ui.width context node 40)
               !icon_only_collapsed_nodes);
           mounted))
    ;;

    (* Cancellation glyphs retain the original accessible label and action.
       Give the native button a full 44pt target before entering the bar. *)
    let mount_cancellation (item : item) : Lui_elements.t =
      let child context parent =
        let previous = !icon_only
        and previous_nodes = !icon_only_collapsed_nodes in
        icon_only := true;
        icon_only_collapsed_nodes := [];
        Fun.protect
          ~finally:(fun () ->
            icon_only := previous;
            icon_only_collapsed_nodes := previous_nodes)
          (fun () ->
             let node = mount_element item.content.mount context parent in
             if node_is_standard context node
             then (
               Lui_ui.width context node 44;
               Lui_ui.height context node 44);
             node)
      in
      Journal_lui_native.mount
        ~key:item.item_key
        ~payload:
          (toolbar_control_props_to_yojson
             { mode = "toolbar-control"; title = Option.value item.content.control_label ~default:"Close" }
           |> Yojson.Safe.to_string)
        ~children:[ Lui_elements.custom child ]
        Journal_lui_native.chrome_identifier
    ;;

    let nav_button ~icon ~label ~on_press =
      Lui_elements.toolbar_icon_button
        ~label
        ~icon:(journal_icon icon)
        ~variant:`ghost
        ~foreground:"foreground"
        ~on_press
        []
    ;;

    let flexible_space : Lui_elements.t = Lui_elements.spacer ~grow:1.0 []

    let mount_items items =
      element (Lui_elements.scoped (fun _ ->
        (* Items hoist into the platform chrome by placement: each
           `placement` toolbar emits its children as system ToolbarItems
           (the navigation bar's leading/principal/trailing areas on iOS,
           the window toolbar on macOS).
           Hosts without chrome hoisting render the toolbar's inline row
           content instead, so this row keeps the emulated arrangement. *)
        let emit_custom_bar placement children =
          (* Journal's native chrome extensions are valid runtime children
             but are outside the built-in toolbar element capability. *)
          Lui_elements.custom (fun context parent ->
            let node = Lui_ui.toolbar context in
            Lui_ui.accessibility_label context node "navigation";
            Lui_ui.int_property context node Lui_protocol.Gap 16;
            Lui_ui.placement context node placement;
            Lui_elements.attach context parent node;
            Lui_elements.mount_children context node children;
            node)
        in
        let of_placement p =
          List.filter (fun (item : item) -> item.placement = Some p) items
        in
        let cancellation = of_placement Cancellation_action
        and principal = of_placement Principal in
        let nav_can_pop =
          match !nav_bar with
          | Some { nav_can_pop = true; _ } -> true
          | _ -> false
        in
        Lui_elements.row
          ~gap:8
          ~cross:`center
          ~padding_horizontal:10
          ~padding_vertical:4
          ((if nav_can_pop
            then
              [ Lui_elements.toolbar ~label:"navigation" ~toolbar_gap:16 ~placement:`navigation
                  (match !nav_bar with
                   | Some { nav_can_pop = true; nav_on_change; nav_remaining; _ } ->
                     [ nav_button ~icon:"chevron.left" ~label:"Back" ~on_press:(fun () ->
                         invoke
                           nav_on_change
                           (Event.Payload.Navigation_path_changed nav_remaining))
                     ]
                   | _ -> [])
              ]
            else [])
           @ (if cancellation <> []
              then
                [ emit_custom_bar
                    "cancellation-action"
                    (List.map mount_cancellation cancellation)
                ]
              else [])
           @ [ flexible_space ]
           @ (match principal, !nav_bar with
              | [], Some { nav_title = title; _ } when title <> "" ->
                [ Lui_elements.toolbar ~label:"navigation" ~toolbar_gap:16 ~placement:`principal
                    [ Lui_elements.toolbar_text ~value:title ~style_class:"semibold" [] ]
                ]
              | [], _ -> []
              | _ :: _, _ ->
                [ emit_custom_bar
                    "principal"
                    (List.map
                       (fun (item : item) -> Lui_elements.custom (fun context parent ->
                          let mounted = mount_element item.content.mount context parent in
                          if mounted <> 0
                          then (
                            Lui_ui.key context mounted item.item_key;
                            if node_is_standard context mounted
                            then Lui_ui.style_class context mounted "semibold");
                          mounted))
                       principal)
                ])
           @ [ flexible_space ]
           @ List.concat_map
               (fun (placement, items) ->
                  if items <> []
                  then [ emit_custom_bar placement (List.map mount_icon_only items) ]
                  else [])
               [ "primary-action", of_placement Primary_action
               ; "automatic", List.filter (fun (i : item) -> i.placement = None) items
               ; "secondary-action", of_placement Secondary_action
               ])))
    ;;

    let create ?key ~items t =
      element ?key (Lui_elements.scoped (fun _ ->
        Lui_elements.column
          ~grow:1.0
          ((if
              items <> []
              || Option.fold ~none:false ~some:(fun bar -> bar.nav_can_pop) !nav_bar
            then [ (mount_items items).mount ]
            else [])
           @ [ Lui_elements.custom (fun context parent ->
                 let body = mount_element t.mount context parent in
                 if node_is_standard context body then Lui_ui.grow context body 1.0;
                 body)
             ])))
    ;;
  end

  let parent_overlay = overlay

  module Body = struct
    type nonrec t = t
    type widget = t

    let with_size ~width ~height t = frame ~width ~height t
    let static t = t
    let with_test_id id t = with_test_id id t
    let padding ~insets t = padding ~insets t
    let background ?corner_radius ~color t = background ?corner_radius ~color t
    let semantics ~properties t = semantics ~properties t
    let ignores_safe_area ?regions ?edges t = ignores_safe_area ?regions ?edges t
    let safe_area_padding ~insets t = safe_area_padding ~insets t
    let theme ~data t = theme ~data t
    let toolbar ?key:_ ~items t = Toolbar.create ~items t
    let overlay ?key ?alignment ~overlay t = parent_overlay ?key ?alignment ~overlay t

    module Vertical = struct
      type child = t

      let fixed t = t

      let fill ?(weight = 1.) t =
        modify (fun context node -> Lui_ui.grow context node weight) t
      ;;

      let create ?key children = column ?key children
    end

    module Private = struct
      let to_widget t = t
    end
  end

  module Viewport = struct
    module Vertical = struct
      type nonrec t = t

      let with_test_id id t = with_test_id id t
      let padding ~insets t = padding ~insets t
      let background ?corner_radius ~color t = background ?corner_radius ~color t
      let semantics ~properties t = semantics ~properties t
      let ignores_safe_area ?regions ?edges t = ignores_safe_area ?regions ?edges t
      let safe_area_padding ~insets t = safe_area_padding ~insets t
      let theme ~data t = theme ~data t
      let overlay ?key ?alignment ~overlay t = parent_overlay ?key ?alignment ~overlay t
      let with_height ~height t = frame ~height t
    end
  end

  module Context_menu = struct
    type role =
      | Normal
      | Destructive

    type action =
      { key : string
      ; enabled : bool
      ; role : role
      ; symbol : string option
      ; title : string
      ; on_press : Event.handler
      }

    type nonrec t = action list

    let action ~key ?(enabled = true) ?(role = Normal) ?symbol ~title ~on_press () =
      { key; enabled; role; symbol; title; on_press }
    ;;

    let create ?enabled:_ ~actions () = actions
  end

  module Confirmation = struct
    type action =
      { key : string
      ; title : string
      ; enabled : bool
      ; role : Button_role.t
      }

    type request =
      { token : int64
      ; title : string
      ; message : string option
      ; actions : action list
      }

    let action ~key ~title ?(enabled = true) ?(role = Button_role.Normal) () =
      { key; title; enabled; role }
    ;;

    let request ~token ~title ?message actions = { token; title; message; actions }

    let alert ?key:_ ~request ~on_response (view : element_) =
      let respond token result =
        invoke on_response (Event.Payload.Confirmation_response { token; result })
      in
      custom_element ?key:view.key (fun context parent ->
        match request with
        | None -> mount_element view.mount context parent
        | Some request ->
          let node =
            match parent with
            | Some parent -> parent
            | None -> mount_element view.mount context None
          in
          ignore (mount_element view.mount context (Some node));
          let cancels, confirms =
            List.partition
              (fun (action : action) -> action.role = Button_role.Cancel)
              request.actions
          in
          let dialog_mount =
            match cancels, confirms with
            (* The cancel + single-confirm request is exactly the shared
               confirm-dialog composite. *)
            | [ cancel ], [ confirm ] when cancel.enabled && confirm.enabled ->
              Lui_element_combine.confirm_dialog
                ~title:request.title
                ?message:request.message
                ~cancel_label:cancel.title
                ~confirm_label:confirm.title
                ~destructive:(confirm.role = Button_role.Destructive)
                ~on_dismiss:(fun _ -> respond request.token Dismissed)
                ~on_cancel:(fun _ -> respond request.token (Action cancel.key))
                ~on_confirm:(fun _ -> respond request.token (Action confirm.key))
                ()
            | _ ->
              Lui_elements.dialog
                ~text:request.title
                ?description:request.message
                ~on_dismiss:(fun _ -> respond request.token Dismissed)
                (List.map
                   (fun (action : action) ->
                      Lui_elements.button
                        ~text:action.title
                        ~disabled:(not action.enabled)
                        ?variant:(Button_role.lui_variant action.role)
                        ~on_press:(fun _ -> respond request.token (Action action.key))
                        [])
                   request.actions)
          in
          ignore (mount_element dialog_mount context (Some node));
          node)
    ;;

    let dialog ?key ~request ~on_response view = alert ?key ~request ~on_response view
  end

  module Native_list = struct
    type anchor =
      | Top
      | Center
      | Bottom

    type target =
      { section : string
      ; row_path : string list
      }

    type scroll_request =
      { token : int64
      ; target : target
      ; anchor : anchor option
      ; animated : bool option
      }

    type outcome = Event.Payload.native_list_outcome
    type completion = Event.Payload.native_list_completion

    let target ~section ~row_path = { section; row_path }

    let scroll_request ~token ~target ?anchor ?animated () =
      { token; target; anchor; animated }
    ;;

    let completion_of_payload = function
      | Event.Payload.Native_list_completion completion -> Some completion
      | _ -> None
    ;;

    type style =
      | Plain
      | Inset
      | Inset_grouped
      | Detail

    let style_name = function
      | Plain -> "plain"
      | Inset -> "inset"
      | Inset_grouped -> "inset_grouped"
      | Detail -> "detail"
    ;;

    type separator =
      | Automatic
      | Hidden
      | Visible

    let separator_name = function
      | Automatic -> "automatic"
      | Hidden -> "hidden"
      | Visible -> "visible"
    ;;

    type leading_rule =
      | Single
      | Start
      | Middle
      | End

    let leading_rule_name = function
      | Single -> "single"
      | Start -> "start"
      | Middle -> "middle"
      | End -> "end"
    ;;

    type row_kind =
      | Row
      | Disclosure of
          { expanded : bool
          ; children : row list
          }

    and row =
      { key : string
      ; test_id : string option
      ; separator : separator
      ; context_menu : Context_menu.t option
      ; leading_rule : leading_rule option
      ; kind : row_kind
      ; flat_expanded : bool option
      ; expansion_test_id : string option
      ; expansion_label : string option
      ; expansion_owner : string option
      ; hidden : bool
      ; content : t
      ; on_expanded_changed : Event.handler option
      }

    type section =
      { section_key : string
      ; header : t option
      ; footer : t option
      ; separator : separator
      ; rows : row list
      }

    let row ~key ?test_id ?(separator = Automatic) ?context_menu ?leading_rule ?expansion_owner ?(hidden = false) content =
      { key
      ; test_id
      ; separator
      ; context_menu
      ; leading_rule
      ; kind = Row
      ; flat_expanded = None
      ; expansion_test_id = None
      ; expansion_label = None
      ; expansion_owner
      ; hidden
      ; content
      ; on_expanded_changed = None
      }
    ;;

    let expansion_row
          ~key
          ?test_id
          ?(separator = Automatic)
          ?context_menu
          ?leading_rule
          ~expanded
          ?expansion_test_id
          ?expansion_label
          ?expansion_owner
          ?(hidden = false)
          ~on_expanded_changed
          content
      =
      { key
      ; test_id
      ; separator
      ; context_menu
      ; leading_rule
      ; kind = Row
      ; flat_expanded = Some expanded
      ; expansion_test_id
      ; expansion_label
      ; expansion_owner
      ; hidden
      ; content
      ; on_expanded_changed = Some on_expanded_changed
      }
    ;;

    let disclosure_row
          ~key
          ?test_id
          ?(separator = Automatic)
          ?context_menu
          ~expanded
          ~on_expanded_changed
          ~label
          children
      =
      { key
      ; test_id
      ; separator
      ; context_menu
      ; leading_rule = None
      ; kind = Disclosure { expanded; children }
      ; flat_expanded = None
      ; expansion_test_id = None
      ; expansion_label = None
      ; expansion_owner = None
      ; hidden = false
      ; content = label
      ; on_expanded_changed = Some on_expanded_changed
      }
    ;;

    let section ~key ?header ?footer ?(separator = Automatic) rows =
      { section_key = key; header; footer; separator; rows }
    ;;

    module Json = struct
      type action = { key : string; enabled : bool; role : string; symbol : string option [@default None]; title : string }
      [@@deriving yojson]
      type menu = { actions : action list } [@@deriving yojson]
      type row =
        { row_type : string [@key "type"]; key : string; content_index : int; separator : string
        ; test_id : string option [@default None]; context_menu : menu option [@default None]
        ; leading_rule : string option [@default None]
        ; expanded : bool option [@default None]; children : row list option [@default None]
        ; expansion_test_id : string option [@default None]; expansion_label : string option [@default None]
        ; expansion_owner : string option [@default None]; hidden : bool option [@default None] }
      [@@deriving yojson]
      type section =
        { key : string; separator : string; header_index : int option [@default None]; footer_index : int option [@default None]; rows : row list }
      [@@deriving yojson]
      type target = { section : string; row_path : string list } [@@deriving yojson]
      type scroll = { token : int64; target : target; anchor : string option [@default None]; animated : bool option [@default None] }
      [@@deriving yojson]
      type props =
        { style : string; sections : section list
        ; track_visible_range : bool; track_scroll_completion : bool; track_bottom : bool
        ; sync_enabled : bool; retention_key : string option [@default None] }
      [@@deriving yojson]
      type row_event = { row : string; key : string } [@@deriving yojson]
      type event =
        { event_type : string [@key "type"]; first : int64 option [@default None]; last : int64 option [@default None]
        ; token : int64 option [@default None]; outcome : string option [@default None]; key : string option [@default None]; expanded : bool option [@default None]
        ; at_bottom : bool option [@default None]; payload : string option [@default None] }
      [@@deriving yojson]
    end

    let context_menu_wire (actions : Context_menu.t) : Json.menu =
      { actions = List.map (fun (a : Context_menu.action) -> Json.
          { key = a.key; enabled = a.enabled
          ; role = (match a.role with Normal -> "normal" | Destructive -> "destructive")
          ; symbol = a.symbol; title = a.title }) actions }
    ;;

    (* Content indexes retain the native child ownership order. *)
    let build sections ~style ~track_visible ~track_scroll ~track_bottom ~sync_enabled ~retention_key =
      let contents = ref Rrbvec.empty in
      let next_content_index = ref 0 in
      let push element =
        let index = !next_content_index in
        incr next_content_index;
        contents := Rrbvec.push_back !contents element;
        index
      in
      let rec row_wire (row : row) : Json.row =
        let content_index = push row.content in
        let row_type, expanded, children = match row.kind with
          | Row -> "row", row.flat_expanded, None
          | Disclosure { expanded; children } -> "disclosure", Some expanded, Some (List.map row_wire children)
        in
        { row_type; key = row.key; content_index; separator = separator_name row.separator
        ; test_id = row.test_id; context_menu = Option.map context_menu_wire row.context_menu
        ; leading_rule = Option.map leading_rule_name row.leading_rule
        ; expanded; children
        ; expansion_test_id = row.expansion_test_id; expansion_label = row.expansion_label
        ; expansion_owner = row.expansion_owner; hidden = if row.hidden then Some true else None }
      in
      let section_wire (section : section) : Json.section =
        let header_index = Option.map push section.header in
        let footer_index = Option.map push section.footer in
        { key = section.section_key; separator = separator_name section.separator
        ; header_index; footer_index; rows = List.map row_wire section.rows }
      in
      let wire : Json.props =
        { style = style_name style; sections = List.map section_wire sections
        ; track_visible_range = track_visible; track_scroll_completion = track_scroll; track_bottom
        ; sync_enabled; retention_key }
      in
      Json.props_to_yojson wire |> Yojson.Safe.to_string, Rrbvec.to_list !contents
    ;;

    let encode_scroll_request = function
      | None -> "null"
      | Some (request : scroll_request) ->
        let wire : Json.scroll =
          { token = request.token
          ; target = { section = request.target.section; row_path = request.target.row_path }
          ; anchor = Option.map (function Top -> "top" | Center -> "center" | Bottom -> "bottom") request.anchor
          ; animated = request.animated }
        in
        Json.scroll_to_yojson wire |> Yojson.Safe.to_string
    ;;

    let decode_outcome = function
      | "succeeded" -> Some Event.Payload.Succeeded
      | "missing_target" -> Some Missing_target
      | "cancelled" -> Some Cancelled
      | "superseded" -> Some Superseded
      | "positioning_failed" -> Some Positioning_failed
      | _ -> None
    ;;

    let read_json decoder payload =
      try Logseq_db_types.Json_codec.decode decoder (Yojson.Safe.from_string payload) with Yojson.Json_error _ -> Error "Native event JSON syntax is invalid"
    ;;

    let vertical
          ?key
          ~style
          ?scroll_request
          ?scroll_request_signal
          ?on_scroll_completed
          ?on_visible_range
          ?on_bottom_changed
          ?on_sync
          ?retention_key
          sections
      =
      let payload, contents =
        build
          sections
          ~style
          ~track_visible:(Option.is_some on_visible_range)
          ~track_scroll:(Option.is_some on_scroll_completed)
          ~track_bottom:(Option.is_some on_bottom_changed)
          ~sync_enabled:(Option.is_some on_sync)
          ~retention_key
      in
      (* Expansion state arrives as {"type":"expanded","key":..,"expanded":bool};
       the owning row's handler receives Bool like the old disclosure callback. *)
      let expanded_handlers =
        let rec collect acc (row : row) =
          let acc =
            match row.on_expanded_changed with
            | Some _ -> (row.key, row.on_expanded_changed) :: acc
            | None -> acc
          in
          match row.kind with
          | Row -> acc
          | Disclosure { children; _ } -> List.fold_left collect acc children
        in
        List.fold_left
          (fun acc section -> List.fold_left collect acc section.rows)
          []
          sections
      in
      (* Actions belong to the current mounted snapshot, including only the
         visible children of expanded rows. Disabled/removed actions have no
         callback entry, so a late host event cannot resurrect them. *)
      let row_actions = Hashtbl.create 16 in
      let rec register (row : row) =
        Option.iter
          (List.iter (fun (action : Context_menu.action) ->
             if action.enabled
             then Hashtbl.replace row_actions (row.key, action.key) action.on_press))
          row.context_menu;
        match row.kind with
        | Disclosure { expanded = true; children } -> List.iter register children
        | Row | Disclosure { expanded = false; _ } -> ()
      in
      List.iter (fun section -> List.iter register section.rows) sections;
      let dispatch_row payload =
        match read_json Json.row_event_of_yojson payload with
        | Ok wire -> Option.iter (fun handler -> invoke handler Event.Payload.Unit)
            (Hashtbl.find_opt row_actions (wire.row, wire.key))
        | Error source -> report_event_error "decodeListRowEvent" source
      in
      let on_event (event : Journal_lui_native.event) =
        match read_json Json.event_of_yojson event.payload with
        | Error source -> report_event_error "decodeListEvent" source
        | Ok wire ->
          match wire.event_type with
          | "sync" -> Option.iter (fun handler -> invoke handler Event.Payload.Unit) on_sync
          | "visible_range" ->
            (match wire.first, wire.last with
             | Some first_index, Some last_exclusive
               when first_index >= 0L && last_exclusive >= first_index ->
               Option.iter (fun handler -> invoke handler
                 (Event.Payload.Visible_range { first_index; last_exclusive })) on_visible_range
             | _ -> ())
          | "scroll_completed" ->
            (match wire.token, Option.bind wire.outcome decode_outcome with
             | Some token, Some outcome when token >= 0L ->
               Option.iter (fun handler -> invoke handler
                 (Event.Payload.Native_list_completion { token; outcome })) on_scroll_completed
             | _ -> ())
          | "expanded" ->
            (match wire.key, wire.expanded with
             | Some key, Some expanded -> List.iter
                 (fun (row_key, handler) -> if String.equal row_key key then
                   Option.iter (fun handler -> invoke handler (Event.Payload.Bool expanded)) handler)
                 expanded_handlers
             | _ -> ())
          | "bottom_changed" ->
            (match wire.at_bottom with
             | Some value ->
               Option.iter (fun handler -> invoke handler (Event.Payload.Bool value)) on_bottom_changed
             | None -> ())
          | "row_event" -> Option.iter dispatch_row wire.payload
          | _ -> ()
      in
      element ?key (Lui_elements.scoped (fun context ->
        let requests = Option.map (fun source ->
          let mapped = Signal.map encode_scroll_request source in
          Signal.on_dispose context.Lui_ui.ui_scope (fun () -> Signal.dispose_signal mapped);
          mapped) scroll_request_signal in
        Journal_lui_native.list
          ?key
          ~payload
          ~scroll_request:(encode_scroll_request scroll_request)
          ?scroll_request_signal:requests
          ~on_event
          (List.map (fun element -> element.mount) contents)))
    ;;
  end

  module Navigation_link = struct
    let create
          ?key
          ~activation_id:_
          ?(enabled = true)
          ?enabled_signal
          ?(disclosure = true)
          ~on_activate
          ~label
          ()
      =
      element
        ?key
        (Lui_elements.scoped (fun context ->
         let disabled_signal = Option.map (fun source ->
           let mapped = Signal.map not source in
           Signal.on_dispose context.Lui_ui.ui_scope (fun () -> Signal.dispose_signal mapped);
           mapped) enabled_signal in
         Lui_elements.list_item
           ~disabled:(not enabled) ?disabled_signal
           ?on_press:
             (if enabled || Option.is_some enabled_signal
              then Some (fun _ -> invoke on_activate Event.Payload.Unit)
              else None)
             (* Callers choose whether the native list item carries a disclosure icon. *)
           ?icon:(if disclosure then Some (journal_icon "chevron.right") else None)
           ~icon_placement:`trailing
           (* A list-item must carry text or children; mount the label as the
              item content so composite labels render too. *)
           [ label.mount ]))
    ;;
  end

  module Navigation_stack = struct
    type destination =
      { page_key : string
      ; title : string
      ; can_pop : bool
      ; content : t
      }

    let destination ~page_key ~title ~can_pop content =
      { page_key; title; can_pop; content }
    ;;

    (* The lui widget set has no navigation-stack node.  The router stays in the
       model: the topmost destination renders, and the pop affordance
       [Toolbar.mount_items] renders from [nav_bar].  [title] maps to the
       system navigation title, which the chrome hides — an empty title
       renders no bar content. *)
    let create ?key ~title ~on_path_change ~path root =
      custom_element ?key (fun context parent ->
        let top =
          match List.rev path with
          | [] -> None
          | top :: _ -> Some top
        in
        let keys = List.map (fun (d : destination) -> d.page_key) path in
        let remaining =
          match List.rev keys with
          | [] -> []
          | _ :: rest -> List.rev rest
        in
        let previous = !nav_bar in
        nav_bar
        := Some
             { nav_on_change = on_path_change
             ; nav_remaining =
                 List.map Journal_ids.Navigation.Page_key.of_string remaining
             ; nav_can_pop =
                 (match top with
                  | Some destination -> destination.can_pop
                  | None -> false)
             ; nav_title =
                 (match top with
                  | Some destination -> destination.title
                  | None -> title)
             };
        Fun.protect
          ~finally:(fun () -> nav_bar := previous)
          (fun () ->
             (* Fill the hosting column so the emulated bar rows pin to the top
             instead of the whole page centering vertically. *)
             mount_element (Lui_elements.column
               ~grow:1.0
               [ Lui_elements.custom (fun context parent ->
                   let mounted =
                     match top with
                     | None -> mount_element root.mount context parent
                     | Some destination -> mount_element destination.content.mount context parent
                   in
                   (* Extension nodes live outside the standard prop store —
                    set_prop on one raises; they expand through their own
                    SwiftUI views. *)
                   if node_is_standard context mounted
                   then Lui_ui.grow context mounted 1.0;
                   mounted)
               ])
               context
               parent))
    ;;
  end

  module Sheet = struct
    type sizing =
      | Automatic
      | Form
      | Fitted

    type detent =
      | Medium
      | Large

    let create
          ?key
          ~presented
          ~on_presented_changed
          ?(interactive_dismiss = true)
          ?sizing
          ?detents
          ?(title = "")
          ~content
          base
      =
      element ?key
        (
        Lui_elements.column
          ~grow:1.0
          (base.mount
           ::
           (if presented
            then
              [ Lui_elements.sheet
                  ~title:(if String.equal title "" then "Sheet" else title)
                  ~style_class:"navigation-content navigation-inline-title"
                  ?sizing:
                    (Option.bind sizing (function
                       | Automatic -> None
                       | Form -> Some `form
                       | Fitted -> Some `fitted))
                  ?detents:
                    (Option.map
                       (fun values ->
                          String.concat
                            ","
                            (List.map
                               (function
                                 | Medium -> "medium"
                                 | Large -> "large")
                               values))
                       detents)
                  ?on_dismiss:
                    (if interactive_dismiss
                     then
                       Some
                         (fun _ -> invoke on_presented_changed (Event.Payload.Bool false))
                     else None)
                  [ content.mount ]
              ]
            else [])))
    ;;
  end

  module Picker = struct
    type style = Inline

    type choice =
      { id : int64
      ; enabled : bool
      ; label : t
      }

    let option ~id ?(enabled = true) ?(label = empty ()) () = { id; enabled; label }

    let create
          ?key
          ?label
          ?style:(_ = Inline)
          ?(enabled = true)
          ~selected_id
          ~on_select
          choices
          ()
      =
      custom_element ?key (fun context parent ->
        let choice_radio (choice : choice) : Lui_elements.radio_el =
          Lui_elements.radio
            ~key:(Int64.to_string choice.id)
            ~disabled:(not choice.enabled)
            ?checked:
              (match selected_id with
               | Some selected when selected = choice.id -> Some true
               | _ -> None)
            ~on_change:(fun _ -> invoke on_select (Event.Payload.Int64 choice.id))
            ~on_press:(fun _ -> invoke on_select (Event.Payload.Int64 choice.id))
            ~on_toggle:(fun checked ->
              if checked then invoke on_select (Event.Payload.Int64 choice.id))
            ?accessibility_identifier:choice.label.test_id
            [ leaf_label choice.label.label_content ]
        in
        let node =
          mount_element
            (Lui_elements.radio_group ~label:(Option.value label ~default:"Options")
               (List.map choice_radio choices)) context parent
        in
        if not enabled then Lui_ui.disabled context node true;
        node)
    ;;
  end

  module Menu = struct
    type entry =
      { id : int64
      ; title : string
      ; icon : string option
      ; enabled : bool
      ; enabled_signal : bool Signal.signal option
      ; role : Button_role.t
      ; test_id : Test_id.t option
      }

    let action ~id ~title ?icon ?(enabled = true) ?enabled_signal ?(role = Button_role.Normal) ?test_id () =
      { id; title; icon; enabled; enabled_signal; role; test_id }
    ;;

    let to_elements ~on_select entries =
      List.map
        (fun entry -> Lui_elements.scoped_dropdown_menu_item (fun context ->
           let disabled_signal = Option.map (fun source ->
             let mapped = Signal.map not source in
             Signal.on_dispose context.Lui_ui.ui_scope (fun () -> Signal.dispose_signal mapped);
             mapped) entry.enabled_signal in
           Lui_elements.dropdown_menu_item
             ~key:(Int64.to_string entry.id)
             ?accessibility_identifier:entry.test_id
             ~text:(if String.length entry.title = 0 then " " else entry.title)
             ?icon:(Option.map journal_icon entry.icon)
             ~disabled:(not entry.enabled) ?disabled_signal
             ?variant:(Button_role.lui_variant entry.role)
             ~on_press:(fun _ -> invoke on_select (Event.Payload.Int64 entry.id))
             []))
        entries
    ;;
  end

  (* Account's flat menu entries use the shared buttons capsule trigger. *)
  let buttons_menu_action ~label ~icon ?text ~on_select ?on_dismiss entries =
    Menu
      { buttons_action_label = label
      ; buttons_action_icon = icon
      ; buttons_action_text = text
      ; buttons_action_menu = Menu.to_elements ~on_select entries
      ; buttons_action_on_dismiss = on_dismiss
      }
  ;;
end

module Native_widget = struct
  module Extension = struct
    type ('props, 'event) t =
      { identifier : string
      ; encode_props : 'props -> bytes
      ; decode_event :
          event_id:Journal_ids.Native_widget.Event_id.t
          -> bytes
          -> ('event, string) result
      }

    let identifier_of_kind_id kind_id =
      match Journal_ids.Native_widget.Kind_id.to_int kind_id with
      | 2103 -> Journal_lui_native.chrome_identifier
      | 2104 -> Journal_lui_native.asset_import_identifier
      | 2106 -> Journal_lui_native.asset_settings_identifier
      | other -> invalid_arg ("unregistered journal extension kind " ^ string_of_int other)
    ;;

    let create ~kind_id ~encode_props ~decode_event () =
      { identifier = identifier_of_kind_id kind_id
      ; encode_props
      ; decode_event
      }
    ;;
  end

  let decode extension event =
    extension.Extension.decode_event
      ~event_id:
        (Journal_ids.Native_widget.Event_id.of_int event.Journal_lui_native.event_id)
      (Bytes.of_string event.Journal_lui_native.payload)
  ;;

  let mount extension ?key ~props ~on_event ~children context parent =
    let payload = Bytes.to_string (extension.Extension.encode_props props) in
    mount_element (Journal_lui_native.mount
      ?key
      ~payload
      ~children:(List.map (fun child -> child.mount) children)
      ~on_event:(fun event ->
        match decode extension event with
        | Ok decoded -> on_event decoded
        | Error source -> report_event_error "decodeExtensionEvent" source)
      extension.Extension.identifier)
      context
      parent
  ;;

  let widget extension ?key ~props ?props_signal ~on_event ?(children = []) () =
    custom_element ?key (fun context parent ->
      let node = mount extension ?key ~props ~on_event ~children context parent in
      Option.iter
        (fun source ->
           let payload =
             Signal.map
               (fun props ->
                  Lui_protocol.StringValue
                    (Bytes.to_string (extension.Extension.encode_props props)))
               source
           in
           Signal.on_dispose context.Lui_ui.ui_scope (fun () ->
             Signal.dispose_signal payload);
           Lui_ui.extension_property_signal context node "payload" payload)
        props_signal;
      node)
  ;;
end
