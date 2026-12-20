type content =
  | Loading of bool
  | Missing
  | Failed of string
  | Empty
  | Ready of Journal_detail.t

type props =
  { content : content
  ; scope : string
  ; enabled : bool
  ; copy_enabled : bool
  ; copy_feedback : string option
  ; import_request : Journal_asset_import.request
  ; import_completion : (string * string option) option
  ; render_title : string -> Journal_model.Title.t
  ; status_name : Journal_model.task_state -> string
  ; platform : string
  ; composer_open : bool
  }

type action =
  | Append
  | Open_block of string
  | Open_code of string
  | Delete_block of string
  | Copy_block of string
  | Copy_reference of string
  | Load_more of string
  | Toggle_bot_reply of string
  | Retry
  | Visible_range of int64 * int64
  | Bottom_changed of bool
  | Jump_bottom
  | Import_asset of string

val view
  :  props
  -> render_media:
       (known_images:(string * string) list
        -> title:string
        -> root:string
        -> Journal_view.View.t
        -> Journal_view.View.t)
  -> on_scroll_completed:Journal_view.Event.Handler.t
  -> on_action:(action -> unit)
  -> Journal_view.View.Body.t
