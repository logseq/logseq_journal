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
      (** iOS Capture only: camera and Photos pending images use the editable
          Journal card and native editor; Append, macOS, documents and Files
          attachments keep the locked LUI attachment preview. *)
  }

type action =
  | Edit of Journal_view.Event.Payload.text_edit
  | Toggle_task of bool
  | Save
  | Retry
  | Reuse_draft
  | Close
  | Select_bot of bot_page option
  | Reload_bots
  | Attach of Journal_asset_import.source
  | Remove_attachment of string
  | Edit_attachment of string

val content : props -> on_action:(action -> unit) -> Journal_view.View.t
val page : props -> on_action:(action -> unit) -> Journal_view.View.Body.t
