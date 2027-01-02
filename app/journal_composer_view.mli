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
  | Open_bots
  | Bot_page of int
  | Close_bots
  | Attach of Journal_asset_import.source
  | Remove_attachment of string
  | Edit_attachment of string

val bot_page_size : int
val bot_page_options : bot_page Rrbvec.t -> page:int -> bot_page list
val clamp_bot_page : bot_page Rrbvec.t -> int -> int

(** Resolve a bot choice against the loaded catalog. Clearing is accepted without
    a catalog; choosing a bot requires a loaded catalog and returns its current
    UUID match. *)
val resolve_bot_choice
  :  bots:(bot_page Rrbvec.t, string) result option
  -> bot_page option
  -> bot_page option option

val content : props -> on_action:(action -> unit) -> Journal_view.View.t

(** Native paged bot selection sheet for lists larger than {!bot_page_size}.
    It renders one bounded page at a time without flattening the catalog. [Select_bot]
    chooses or clears using the existing action; [Close_bots] cancels back to the
    draft. [page] is clamped to the available pages. *)
val bot_sheet
  :  props
  -> page:int
  -> on_action:(action -> unit)
  -> Journal_view.View.Body.t

val page : props -> on_action:(action -> unit) -> Journal_view.View.Body.t
