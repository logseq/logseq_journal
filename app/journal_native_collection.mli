(**
    Present timeline metadata and matching children in a native vertical list.
    The caller may provide [empty_state] when the entire timeline is empty. *)

module Ui = Journal_view

type row =
  { id : string
  ; section : string
  ; header : bool
  ; slot_index : int option
  ; block_id : string option
  }

val view
  :  key:Ui.Key.t
  -> test_id:Ui.Test_id.t
  -> rows:row list
  -> scroll_target:(int64 * string * string * Journal_view.View.Native_list.anchor * bool) option
  -> ?scroll_target_signal:(int64 * string * string * Journal_view.View.Native_list.anchor * bool) option Signal.signal
  -> ?on_sync:Ui.Event.Handler.t
  -> ?empty_state:Ui.View.t
  -> ?link_rows:bool
  -> on_scroll_completed:Ui.Event.Handler.t
  -> actions_enabled:bool
  -> on_visible_range:Ui.Event.Handler.t
  -> on_open:Ui.Event.Handler.t
  -> on_status:Ui.Event.Handler.t
  -> on_delete:Ui.Event.Handler.t
  -> on_copy:Ui.Event.Handler.t
  -> on_copy_reference:Ui.Event.Handler.t
  -> children:Ui.View.t list
  -> unit
  -> Ui.View.Viewport.Vertical.t

(** By default [view] wraps each block row with {!open_link}. Set [link_rows]
    to [false] when children provide their own navigation. *)

val open_link
  :  enabled:bool
  -> on_open:Ui.Event.Handler.t
  -> id:string
  -> Ui.View.t
  -> Ui.View.t
