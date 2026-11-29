(** {1 TLDR}

    Render attachment thumbnails and file rows using the caller's media store.
    Media events request files and hold the selected preview's leases through
    dismissal. The store publishes presentation updates without doing I/O.

    {1 Minimal usage example}

    The caller supplies the body, root, scope, media event handler and mount
    function. After receiving a runtime update, it publishes the new view.
    {[
      let store = Store.create () in
      mount (view ~store ~root ~scope ~on_event body);
      Store.update store ~root (Some updated_media)
    ]}

    {1 Capability details} *)

module Store : sig
  type t

  val create : ?observe:(string -> unit) -> unit -> t

  (* Callers own the returned idempotent unsubscribe function. Notifications are
     indexed by the dependency, not by the global Application model. *)
  val subscribe_structure : t -> string -> (unit -> unit) -> unit -> unit
  val subscribe_item : t -> string -> string -> (unit -> unit) -> unit -> unit
  val find : t -> string -> Journal_media_runtime.view option
  val update : t -> root:string -> Journal_media_runtime.view option -> unit

  (** Data keeps advancing while hidden; each dirty subscription catches up once. *)
  val set_active : t -> bool -> unit
  val set_interactive : t -> bool -> unit

  (* Reset presentation and fence subscribers from the previous graph/session. *)
  val reset : t -> unit
end

type action =
  | Root
  | Asset
  | Preview
  | Retry
  | Next

type event =
  { action : action
  ; root : string
  ; asset : string
  ; visible : bool
  ; slot : string
  }

(** [known_images] reserves thumbnail space before its files are available.
    [preview_roots] lists detail rows in outline order, each paired with
    its own asset file type if it has one. A full-screen preview follows
    the thumbnail order within each row and includes only available files. *)
val view
  :  store:Store.t
  -> ?title:string
  -> ?on_region:(string -> unit)
  -> ?observed_roots:string list
  -> ?asset_root:(string -> string)
  -> ?known_images:(string * string) list
  -> ?preview_roots:(string * string option) list
  -> scope:string
  -> root:string
  -> on_event:(event -> unit)
  -> Journal_view.View.t
  -> Journal_view.View.t

val is_image_type : string -> bool
val is_thumbnail_type : string -> bool

(** [image_children] carries known image and video identities and file types,
    including the root when it has a thumbnail. *)
val row
  :  store:Store.t
  -> ?title:string
  -> ?on_region:(string -> unit)
  -> scope:string
  -> root:string
  -> image_children:(string * string) list
  -> on_event:(event -> unit)
  -> Journal_view.View.t
  -> Journal_view.View.t
