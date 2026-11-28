(** {1 TLDR}

   Journal-specific LUI extension components. The Apple host provides the
   native views, while the caller supplies their properties and handles events.

   Components ship their content as one [payload] string field holding
   the JSON object decoded by the Swift view. Native lists carry their
   independent scroll command in a separate [scroll_request] string property.

   {1 Minimal usage example}

   Compose a video cover for the caller's leased [path] and play handler:
   {[
     let payload = Yojson.Safe.to_string (`Assoc
       [ "path", `String path
       ; "width", `Int 102
       ; "height", `Int 102
       ; "accessibility_id", `String accessibility_id
       ]) in
     let tile = video_thumbnail ~payload ~on_event in
     Lui_elements.column [tile]
   ]}

   {1 Capability details} *)

(** Lui extension identifiers (slugs). *)
val chrome_identifier : string

val asset_import_identifier : string
val asset_settings_identifier : string
val list_identifier : string

(** Extension schemas shared with the Apple iOS/macOS hosts. *)
val registry : Lui_extension.extension_registry

(** A journal extension event decoded from the lui event stream. *)
type event =
  { identifier : string
  ; node : int
  ; event_id : int
  ; payload : string
  }

(** Low-level mount helper shared by the element constructors and the
    [Journal_view.Native_widget] shim.  [payload] is the JSON-encoded
    properties object (the same JSON the previous [~encode_props] produced);
    [on_event] receives decoded journal extension events. *)
val mount
  :  ?key:string
  -> payload:string
  -> ?payload_signal:string Signal.signal
  -> children:Lui_elements.t list
  -> ?on_event:(event -> unit)
  -> string
  -> Lui_elements.t

(** Native virtualized collection (grouped sections, scroll positioning,
    visible-range paging, context actions). Section and row structure rides in
    [payload]; each row's content element mounts as an extension child in the
    order described by the payload's content indexes. *)
val list
  :  ?key:string
  -> payload:string
  -> ?scroll_request:string
  -> ?scroll_request_signal:string Signal.signal
  -> ?on_event:(event -> unit)
  -> Lui_elements.t list
  -> Lui_elements.t

(** Native local-file presentation. Image groups use display order and a
    selected index. Documents and videos use one path. *)
val image_preview
  :  ?key:string
  -> payload:string
  -> ?on_event:(event -> unit)
  -> Lui_elements.t list
  -> Lui_elements.t

(** Native video tile. The JSON payload requires [path] (local file path),
    [width] and [height] (tile dimensions in points), and [accessibility_id]
    (string). The event payload is [play] when its button is pressed. *)
val video_thumbnail : payload:string -> on_event:(event -> unit) -> Lui_elements.t
