(**
    Compose Journals and Favorites page chrome around caller-owned content.
    The caller owns navigation and composer state and handles control actions.
    Use {!view} for a static presentation or {!reactive_view} to update
    controls without remounting the page. *)

module Context : sig
  type t

  val favorites : t
  val journals : t
  val semantics_label : t -> string
end

type account_action =
  | Open_settings
  | Open_diagnostics
  | Switch_graph
  | Open_feature_demos
  | Request_local_cache_reset
  | Sign_out

type presentation =
  { sync_phase : Logseq_db_worker_lui.Logseq_db_worker_lui_service.sync_phase option
  ; sync_error : string option
  ; error_available : bool
  ; local_deletion_available : bool
  ; capture_enabled : bool
  ; composer_open : bool
  ; scroll_visible : bool
  }

(** Set [composer_open] while the inline composer occupies the bottom of the
    iOS page. *)

val view
  :  key:Journal_view.Key.t
  -> platform:string
  -> context:Context.t
  -> sync_phase:Logseq_db_worker_lui.Logseq_db_worker_lui_service.sync_phase option
  -> sync_error:string option
  -> on_error_info:Journal_view.Event.Handler.t option
  -> on_account_action:(account_action -> unit) option
  -> local_deletion_available:bool
  -> filter_control:Journal_view.View.t option
  -> on_journals:Journal_view.Event.Handler.t
  -> on_favorites:Journal_view.Event.Handler.t
  -> on_capture:Journal_view.Event.Handler.t
  -> scroll_visible:bool
  -> on_scroll_down:Journal_view.Event.Handler.t option
  -> capture_enabled:bool
  -> capture_expanded:Journal_view.View.t option
  -> body:Journal_view.View.Body.t
  -> Journal_view.View.Body.t

val reactive_view
  :  presentation_signal:presentation Signal.signal
  -> key:Journal_view.Key.t
  -> platform:string
  -> context:Context.t
  -> sync_phase:Logseq_db_worker_lui.Logseq_db_worker_lui_service.sync_phase option
  -> sync_error:string option
  -> on_error_info:Journal_view.Event.Handler.t option
  -> on_account_action:(account_action -> unit) option
  -> local_deletion_available:bool
  -> filter_control:Journal_view.View.t option
  -> on_journals:Journal_view.Event.Handler.t
  -> on_favorites:Journal_view.Event.Handler.t
  -> on_capture:Journal_view.Event.Handler.t
  -> scroll_visible:bool
  -> on_scroll_down:Journal_view.Event.Handler.t option
  -> capture_enabled:bool
  -> capture_expanded:Journal_view.View.t option
  -> body:Journal_view.View.Body.t
  -> Journal_view.View.Body.t

val feedback
  :  key:Journal_view.Key.t
  -> top:bool
  -> visible:bool
  -> compact:Journal_view.View.t
  -> expanded:Journal_view.View.t
  -> Journal_view.View.Body.t
  -> Journal_view.View.Body.t

val date_header : ?relative_label:string -> title:string -> unit -> Journal_view.View.t

val detail_text
  :  ?title:Journal_model.Title.t
  -> ?quoted:bool
  -> ?on_reference:(string -> unit)
  -> id:string
  -> depth:int
  -> string
  -> Journal_view.View.t
val bounded_text
  :  ?quoted:bool
  -> ?max_lines:int
  -> child:bool
  -> Journal_model.Title.t
  -> Journal_view.View.t

(** Show the original source of a block with the [code] tag in a native code
    card. A [quote] tag also gives the card a quote rail. *)
val code_language : Journal_model.t -> string option

(** [on_open] fires when the reader expand control or expanded preview is
    activated; its presence marks the card expandable. *)
val code_block : ?on_open:(unit -> unit) -> Journal_model.t -> Journal_view.View.t option

val detail_row : depth:int -> Journal_view.View.t -> Journal_view.View.t

val detail
  :  ?platform:string
  -> ?on_scroll_down:Journal_view.Event.Handler.t
  -> ?scroll_visible:bool
  -> ?title:string
  -> ?capture_available:bool
  -> capture_enabled:bool
  -> on_capture:Journal_view.Event.Handler.t
  -> copy_enabled:bool
  -> on_copy:Journal_view.Event.Handler.t
  -> copy_feedback:string option
  -> Journal_view.View.Body.t
  -> Journal_view.View.Body.t

(** Stable native startup surface; action remains reachable during waiting. *)
val startup : ?on_choose:(unit -> unit) -> loading:bool -> initial:bool -> active:bool -> ?value:float
  -> message:string -> Journal_view.View.t -> Journal_view.View.Body.t

(** Full-canvas native list with floating close and catalog controls. *)
val graph_picker
  :  leading:Journal_view.View.t
  -> controls:Journal_view.View.t
  -> Journal_view.View.Body.t
  -> Journal_view.View.Body.t

(** A bounded keyed collection of persistent graph presentation hosts. *)
val graph_pages : payload_signal:string Signal.signal -> on_event:(string -> unit)
  -> children:Lui_elements.t list -> Journal_view.View.t

val timeline_host : owner:string -> Journal_view.View.t -> Journal_view.View.t
