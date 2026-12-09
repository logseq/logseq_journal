(** [creator_name] returns [None] to hide the creator, or a mount-scoped signal
    whose name stays empty until the profile arrives. [on_open] receives [Text]
    with the block ID. Code rows keep their card controls independently
    interactive. [actions_enabled] gates row interaction even when [on_open] is
    supplied. *)

val view
  :  ?status_name:(Journal_model.task_state -> string)
  -> ?creator_name:(Lui_ui.ui_context -> string -> string Signal.signal option)
  -> ?render_source:(string -> string)
  -> ?render_title:(string -> Journal_model.Title.t)
  -> ?on_open:Journal_view.Event.Handler.t
  -> ?on_open_code:Journal_view.Event.Handler.t
  -> ?actions_enabled:bool
  -> render_media:
       (title:string
        -> root:string
        -> image_children:(string * string) list
        -> Journal_view.View.t
        -> Journal_view.View.t)
  -> Journal_graph_projection.timeline_entry
  -> Journal_view.View.t

(** Shared row status and inline tags. Timeline shows its tags in a separate rail. *)
val metadata
  :  ?status_name:(Journal_model.task_state -> string)
  -> ?show_tags:bool
  -> Journal_model.t
  -> Journal_view.View.t list

val reactions : Journal_model.t -> Journal_view.View.t list
val bot_background : Journal_model.t -> Journal_view.View.t -> Journal_view.View.t
