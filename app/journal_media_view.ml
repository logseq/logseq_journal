module Ui = Journal_view
module L = Lui_elements

module Json = struct
  type preview_item = { path : string; video : bool } [@@deriving yojson]

  type preview =
    { items : preview_item list
    ; selected_index : int
    ; document : bool option [@default None]
    ; title : string option [@default None]
    }
  [@@deriving yojson]

  type thumbnail = { path : string; width : int; height : int; accessibility_id : string }
  [@@deriving yojson]
  type image_source = { path : string; checksum : string option } [@@deriving yojson]
  type image_dimensions = { width : int; height : int } [@@deriving yojson]
  type transfer = { label : string; value : float option } [@@deriving yojson]
  type event = { event_type : string [@key "type"] } [@@deriving yojson]
  let dismissed payload =
    try match Logseq_db_types.Json_codec.decode event_of_yojson (Yojson.Safe.from_string payload) with
      | Ok { event_type = "dismiss" } -> true
      | _ -> false
    with Yojson.Json_error _ -> false
end

module Store = struct
  module Runtime = Journal_media_runtime

  type listener =
    { epoch : int
    ; mutable active : bool
    ; callback : unit -> unit
    ; mutable pending : string option
    }

  type image_dimension_cache =
    { entries : (string, Json.image_dimensions) Hashtbl.t
    ; mutable order : string list
    }

  type t =
    { views : (string, Runtime.view) Hashtbl.t
    ; structure : (string, (int, listener) Hashtbl.t) Hashtbl.t
    ; items : (string * string, (int, listener) Hashtbl.t) Hashtbl.t
    ; observe : string -> unit
    ; mutable epoch : int
    ; mutable active : bool
    ; mutable interactive : bool
    ; interactions : (int, unit -> unit) Hashtbl.t
    ; mutable serial : int
    ; image_dimensions : image_dimension_cache
    }

  let image_dimension_capacity = 100

  let create ?(observe = fun _ -> ()) () =
    { views = Hashtbl.create 64
    ; structure = Hashtbl.create 64
    ; items = Hashtbl.create 64
    ; observe
    ; epoch = 0
    ; active = true
    ; interactive = true
    ; interactions = Hashtbl.create 8
    ; serial = 0
    ; image_dimensions = { entries = Hashtbl.create image_dimension_capacity; order = [] }
    }
  ;;

  let promote_image_dimensions cache key =
    cache.order <- key :: List.filter (fun existing -> not (String.equal existing key)) cache.order
  ;;

  let evict_oldest_image_dimensions cache =
    let rec loop kept = function
      | [] -> ()
      | [ oldest ] ->
        Hashtbl.remove cache.entries oldest;
        cache.order <- List.rev kept
      | key :: rest -> loop (key :: kept) rest
    in
    loop [] cache.order
  ;;

  let rec trim_image_dimensions cache =
    if List.length cache.order > image_dimension_capacity
    then (
      evict_oldest_image_dimensions cache;
      trim_image_dimensions cache)
  ;;

  let cached_image_dimensions t key =
    match Hashtbl.find_opt t.image_dimensions.entries key with
    | Some dimensions ->
      promote_image_dimensions t.image_dimensions key;
      Some dimensions
    | None -> None
  ;;

  let remember_image_dimensions t key dimensions =
    Hashtbl.replace t.image_dimensions.entries key dimensions;
    promote_image_dimensions t.image_dimensions key;
    trim_image_dimensions t.image_dimensions
  ;;

  let find t root = Hashtbl.find_opt t.views root

  let item t root token =
    Option.bind (find t root) (fun view ->
      List.find_opt (fun (item : Runtime.item) -> item.token = token) view.items)
  ;;

  let listen t table key callback =
    let bucket =
      match Hashtbl.find_opt table key with
      | Some bucket -> bucket
      | None ->
        let bucket = Hashtbl.create 2 in
        Hashtbl.add table key bucket;
        bucket
    in
    t.serial <- t.serial + 1;
    let id = t.serial in
    let listener = { epoch = t.epoch; active = true; callback; pending=None } in
    Hashtbl.add bucket id listener;
    fun () ->
      if listener.active
      then (
        listener.active <- false;
        Hashtbl.remove bucket id;
        if Hashtbl.length bucket = 0 then Hashtbl.remove table key)
  ;;

  let subscribe_structure t root callback = listen t t.structure root callback
  let subscribe_item t root token callback = listen t t.items (root, token) callback

  let notify t name table key =
    match Hashtbl.find_opt table key with
    | None -> ()
    | Some bucket ->
      let listeners = Hashtbl.fold (fun _ listener acc -> listener :: acc) bucket [] in
      List.iter
        (fun (listener:listener) ->
           if listener.active && listener.epoch = t.epoch
           then (
             if t.active then (t.observe name;listener.callback ())
             else listener.pending <- Some name))
        listeners
  ;;

  let set_active t active =
    if t.active <> active then (
      t.active <- active;
      if active then (
        let collect table = Hashtbl.fold (fun _ bucket rest->
          Hashtbl.fold (fun _ listener rest->listener::rest) bucket rest) table [] in
        let pending=collect t.structure @ collect t.items in
        List.iter (fun listener->match listener.pending with
          | Some name when listener.active && listener.epoch=t.epoch && t.active ->
            listener.pending<-None;t.observe name;listener.callback ()
          | _ when not listener.active || listener.epoch<>t.epoch ->listener.pending<-None
          | _->()) pending))
  ;;

  let interactive t = t.interactive

  let subscribe_interaction t callback =
    t.serial<-t.serial+1;let id=t.serial in
    Hashtbl.add t.interactions id callback;
    fun ()->Hashtbl.remove t.interactions id
  ;;

  let set_interactive t interactive =
    if t.interactive<>interactive then (
      t.interactive<-interactive;
      let listeners=Hashtbl.to_seq t.interactions |> List.of_seq in
      List.iter(fun(id,callback)->if Hashtbl.mem t.interactions id then callback ()) listeners)
  ;;

  let shape = function
    | None -> [], false, None
    | Some (view : Runtime.view) ->
      ( List.map
          (fun (item : Runtime.item) -> item.token, item.asset.uuid, item.file_type)
          view.items
      , view.more
      , view.error )
  ;;

  let update t ~root view =
    let previous = find t root in
    if previous <> view
    then (
      (match view with
       | None -> Hashtbl.remove t.views root
       | Some view -> Hashtbl.replace t.views root view);
      t.observe "media-structure-compare";
      if shape previous <> shape view
      then notify t "media-structure-notify" t.structure root;
      let changed = Hashtbl.create 16 in
      Option.iter
        (fun (view : Runtime.view) ->
           List.iter
             (fun (item : Runtime.item) ->
                Hashtbl.replace changed item.token (Some item, None))
             view.items)
        previous;
      Option.iter
        (fun (view : Runtime.view) ->
           List.iter
             (fun (item : Runtime.item) ->
                let old =
                  match Hashtbl.find_opt changed item.token with
                  | Some (old, _) -> old
                  | None -> None
                in
                Hashtbl.replace changed item.token (old, Some item))
             view.items)
        view;
      Hashtbl.iter
        (fun token (old, current) ->
           t.observe "media-item-compare";
           if old <> current then notify t "media-item-notify" t.items (root, token))
        changed)
  ;;

  let reset t =
    t.epoch <- t.epoch + 1;
    Hashtbl.clear t.views
  ;;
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

let is_image_type = Journal_model.is_image_file_type

let is_video_type value =
  match String.lowercase_ascii (String.trim value) with
  | "mp4" | "mov" | "m4v" -> true
  | _ -> false
;;

let is_thumbnail_type value = is_image_type value || is_video_type value

type image_preset = Square | Portrait | Landscape

let image_preset (dimensions : Json.image_dimensions) =
  let ratio = Float.of_int dimensions.width /. Float.of_int dimensions.height in
  (* Adjacent crops retain the same area at the geometric mean of their ratios. *)
  let squared_ratio = ratio *. ratio in
  if squared_ratio < 0.75 then Portrait
  else if squared_ratio > 4. /. 3. then Landscape
  else Square
;;

let image_size ~gallery = function
  | Square -> if gallery then 90, 90 else 102, 102
  | Portrait -> if gallery then 68, 90 else 90, 120
  | Landscape -> 120, 90
;;

let video_size ~gallery = if gallery then 190, 90 else 102, 102

let asset_id (item : Journal_media_runtime.item) =
  Logseq_db_types.Graph_types.Uuid.to_string item.asset.uuid
;;

let asset_dimension_key (item : Journal_media_runtime.item) =
  let module Asset = Logseq_db_types.Asset_descriptor in
  let version_key =
    match item.asset.source with
    | Asset.Managed (Some version) -> "managed:" ^ version.checksum
    | Asset.Managed None ->
      (match item.asset.current_checksum with
       | Some checksum -> "current:" ^ checksum
       | None -> "unversioned")
    | Asset.External url -> "external:" ^ url
  in
  Printf.sprintf "%s\031%s\031%s" (asset_id item) item.file_type version_key
;;

let ordered_thumbnail_slots ~known thumbnails =
  (* Graph identity/type reserves a slot even before its file is available. *)
  let by_id = Hashtbl.create (List.length thumbnails) in
  List.iter (fun item -> Hashtbl.replace by_id (asset_id item) item) thumbnails;
  let known_ids = Hashtbl.create (List.length known) in
  let known_slots =
    List.filter_map
      (fun (id, file_type) ->
         if (not (is_thumbnail_type file_type)) || Hashtbl.mem known_ids id
         then None
         else (
           Hashtbl.add known_ids id ();
           Some (id, file_type, Hashtbl.find_opt by_id id)))
      known
  in
  List.filter_map
    (fun item ->
       let id = asset_id item in
       if Hashtbl.mem known_ids id then None else Some (id, item.file_type, Some item))
    thumbnails
  @ known_slots
;;

type preview_member =
  { owner : string
  ; token : string
  ; slot : string
  ; file : Json.preview_item
  }

let preview_slot : Json.preview option Signal.state_slot =
  Signal.state_slot "journal-media-preview"
;;

let size_text size =
  if size < 1000L
  then Printf.sprintf "%Ld B" size
  else if size < 1_000_000L
  then Printf.sprintf "%.1f KB" (Int64.to_float size /. 1000.)
  else if size < 1_000_000_000L
  then Printf.sprintf "%.1f MB" (Int64.to_float size /. 1_000_000.)
  else Printf.sprintf "%.1f GB" (Int64.to_float size /. 1_000_000_000.)
;;

let view_content
      ~store
      ?title
      ?(on_region = fun _ -> ())
      ?(observed_roots = [])
      ?asset_root
      ?known_images:(known_thumbnails = [])
      ?(preview_roots = [])
      ~scope
      ~root
      ~media
      ~on_event
      child
  =
  let asset_root = Option.value asset_root ~default:(fun _ -> root) in
  let observed_roots = if observed_roots = [] then [ root ] else observed_roots in
  let emit ?(target_root = root) ?(asset = "") ?(visible = true) ?(slot = root) action =
    on_event { action; root = target_root; asset; visible; slot }
  in
  let items, more, error =
    match media with
    | None -> [], false, None
    | Some view -> view.Journal_media_runtime.items, view.more, view.error
  in
  let thumbnails, files =
    List.partition
      (fun (i : Journal_media_runtime.item) -> is_thumbnail_type i.file_type)
      items
  in
  let thumbnail_slots = ordered_thumbnail_slots ~known:known_thumbnails thumbnails in
  Ui.View.of_lui (L.custom (fun context parent ->
    let context = Lui_ui.child_context context ("media:" ^ scope ^ ":" ^ root) in
    let preview =
      Signal.state_at context.ui_scheduler context.ui_state_scope preview_slot None
    in
    let selected_preview = ref [] in
    let unsubscribe_preview = ref (fun () -> ()) in
    let close_preview () =
      let selected = !selected_preview in
      selected_preview := [];
      !unsubscribe_preview ();
      (unsubscribe_preview := fun () -> ());
      Signal.set preview None;
      List.iter
        (fun { owner; token; slot; _ } ->
           emit ~target_root:owner ~asset:token ~slot ~visible:false Preview)
        selected
    in
    let preview_file (item : Journal_media_runtime.item) path =
      let owner = asset_root item.token in
      let current owner token = Store.item store owner token in
      let unchanged { owner; token; file; _ } =
        Option.map
          (fun (item : Journal_media_runtime.item) -> item.presentation)
          (current owner token)
        = Some (Journal_media.File file.path)
      in
      let member owner (item : Journal_media_runtime.item) path =
        { owner; token = item.token; slot = root ^ ":" ^ item.token
        ; file = { path; video = is_video_type item.file_type } }
      in
      let selected = member owner item path in
      if Store.interactive store && unchanged selected
      then (
        let document = not (is_thumbnail_type item.file_type) in
        let group =
          if document then [ selected ]
          else (
            let candidates =
              match preview_roots with
              | [] ->
                List.filter_map
                  (fun (_, _, candidate) ->
                     Option.bind candidate (fun (candidate : Journal_media_runtime.item) ->
                       let owner = asset_root candidate.token in
                       Option.map
                         (fun (current : Journal_media_runtime.item) ->
                            owner, { current with file_type = candidate.file_type })
                         (current owner candidate.token)))
                  thumbnail_slots
              | roots ->
                List.concat_map
                  (fun (owner, file_type) ->
                     match Store.find store owner with
                     | None -> []
                     | Some media ->
                       let thumbnails =
                         List.filter
                           (fun (item : Journal_media_runtime.item) ->
                              is_thumbnail_type item.file_type)
                           media.items
                       in
                       let known =
                         List.map (fun file_type -> owner, file_type) (Option.to_list file_type)
                       in
                       ordered_thumbnail_slots ~known thumbnails
                       |> List.filter_map (fun (_, _, item) ->
                         Option.map (fun item -> owner, item) item))
                  roots
            in
            let seen = Hashtbl.create 16 in
            List.filter_map
              (fun (owner, (candidate : Journal_media_runtime.item)) ->
                 let id = asset_id candidate in
                 match candidate.presentation with
                 | Journal_media.File path
                   when is_thumbnail_type candidate.file_type && not (Hashtbl.mem seen id) ->
                   Hashtbl.add seen id ();
                   Some (if id = asset_id item then selected else member owner candidate path)
                 | _ -> None)
              candidates)
        in
        let group =
          if List.exists (fun entry -> entry.token = selected.token) group
          then group
          else selected :: group
        in
        (* Acquire every new preview reference before releasing previous ones.
           Each member has a separate runtime slot, so swiping never relinquishes
           a sibling's only file lease when the source row leaves the viewport. *)
        let previous = !selected_preview in
        !unsubscribe_preview ();
        (unsubscribe_preview := fun () -> ());
        selected_preview := group;
        List.iter
          (fun { owner; token; slot; _ } ->
             emit ~target_root:owner ~asset:token ~slot Preview)
          group;
        let retained = Hashtbl.create (List.length group) in
        List.iter (fun member -> Hashtbl.replace retained member.slot ()) group;
        List.iter
          (fun { owner; token; slot; _ } ->
             if not (Hashtbl.mem retained slot)
             then emit ~target_root:owner ~asset:token ~slot ~visible:false Preview)
          previous;
        let rec index position = function
          | [] -> 0
          | { token; _ } :: _ when token = item.token -> position
          | _ :: rest -> index (position + 1) rest
        in
        Signal.set preview
          (Some
             { items = List.map (fun member -> member.file) group
             ; selected_index = index 0 group
             ; document = (if document then Some true else None)
             ; title
             });
        let subscriptions =
          List.map
            (fun ({ owner; token; _ } as member) ->
               Store.subscribe_item store owner token (fun () ->
                 if not (unchanged member) then close_preview ()))
            group
        in
        unsubscribe_preview
        := fun () -> List.iter (fun unsubscribe -> unsubscribe ()) subscriptions)
    in
    let stop_interaction=Store.subscribe_interaction store (fun ()->
      if not(Store.interactive store) && (!selected_preview<>[] || Signal.sample(Signal.value preview)<>None)
      then close_preview ()) in
    Signal.on_dispose context.ui_scope (fun ()->stop_interaction ();close_preview ());
    let reactive_item (item : Journal_media_runtime.item) render =
      L.scoped (fun context ->
      let owner = asset_root item.token in
      let find () = Store.item store owner item.token in
      let metadata_key = function
        | Some (item : Journal_media_runtime.item) -> Some (asset_dimension_key item)
        | None -> None
      in
      let cached_preset item =
        Option.bind item (fun item ->
          Option.map image_preset
            (Store.cached_image_dimensions store (asset_dimension_key item)))
      in
      let initial = find () in
      let current =
        Signal.state context.Lui_ui.ui_scheduler (initial, cached_preset initial)
      in
      let source = Signal.value current in
      let unsubscribe =
        Store.subscribe_item store owner item.token (fun () ->
          let next = find () in
          Signal.update current (fun (previous, preset) ->
            next, (if metadata_key previous = metadata_key next then preset else cached_preset next)))
      in
      let publish_preset item dimensions =
        let key = metadata_key (Some item) in
        if key <> None && key = metadata_key (find ()) then (
          Store.remember_image_dimensions store (asset_dimension_key item) dimensions;
          Signal.update current (fun (selected, previous) ->
            selected, (if key = metadata_key selected then Some (image_preset dimensions) else previous)))
      in
      Signal.on_dispose context.ui_scope (fun () ->
        unsubscribe ();
        Signal.dispose_signal source);
      L.dyn
        ~equal:( = )
        (fun (selected, preset) ->
           on_region "media-item-build";
           let selected =
             Option.value
               selected
               ~default:{ item with presentation = Journal_media.Hidden; transfer = None }
           in
           render { selected with file_type = item.file_type } preset publish_preset)
        source)
    in
    let transfer_bar = function
      | None -> []
      | Some (transfer : Journal_media_runtime.transfer) ->
        let label, value =
          match transfer with
          | Uploading value -> "Uploading attachment", value
          | Downloading value -> "Downloading attachment", value
        in
        let payload = Json.transfer_to_yojson { label; value } |> Yojson.Safe.to_string in
        [ Journal_lui_native.transfer_progress ~payload ]
    in
    let thumbnail_progress ~width (item : Journal_media_runtime.item) thumbnail =
      match transfer_bar item.transfer with
      | [] -> thumbnail
      | bars ->
        L.overlay ~key:item.token ~alignment:`bottom
          [ thumbnail
          ; L.column ~width:(width - 12) ~margin_bottom:6 ~padding:5
              ~background:"#FFFFFFDC" ~corner_radius:6 bars
          ]
    in
    let render_item ?(size = (102, 102)) (item : Journal_media_runtime.item) =
      let visible _ = emit ~target_root:(asset_root item.token) ~asset:item.token Asset in
      let id = "journal-media:" ^ item.token in
      let width, height = size in
      match item.presentation with
      | Journal_media.File path when is_image_type item.file_type ->
        L.file_image
          ~key:item.token
          ~path
          ~max_pixel_size:1024
          ~width
          ~height
          ~fit:`fill
          ~corner_radius:10
          ~accessibility_identifier:id
          ~on_appear:visible
          ~on_press:(fun _ -> preview_file item path)
          []
        |> thumbnail_progress ~width item
      | File path when is_video_type item.file_type ->
        let payload =
          Json.thumbnail_to_yojson { path; width; height; accessibility_id = id }
          |> Yojson.Safe.to_string
        in
        L.column
          ~key:item.token
          ~on_appear:visible
          [ Journal_lui_native.video_thumbnail
              ~payload
              ~on_event:(fun event ->
                if event.payload = "play" then preview_file item path)
          ]
        |> thumbnail_progress ~width item
      | File path ->
        let typ =
          if item.file_type = "" then "File" else String.uppercase_ascii item.file_type
        in
        let detail =
          match item.asset.size with
          | None -> typ
          | Some size -> typ ^ " · " ^ size_text size
        in
        L.column
          ~key:item.token
          ~padding:10
          ~background:"#839B7F0B"
          ~corner_radius:10
          ~on_appear:visible
          ([ L.row
              ~gap:10
              ~cross:`start
              [ L.icon
                  ~name:(`app (if item.file_type = "pdf" then "doc-text" else "doc"))
                  ~point_size:24
                  ~foreground:"secondary"
                  []
              ; L.column
                  ~gap:3
                  ~cross:`start
                  ~grow:1.
                  [ L.text
                      ~value:(typ ^ " attachment")
                      ~style_class:"footnote"
                      ~accessibility_identifier:id
                      ~on_press:(fun _ -> preview_file item path)
                      []
                  ; L.text ~value:detail ~style_class:"caption" ~foreground:"secondary" []
                  ]
              ]
          ] @ transfer_bar item.transfer)
      | External url ->
        L.link
          ~key:item.token
          ~url
          ~text:"Open external attachment"
          ~accessibility_identifier:id
          ~on_appear:visible
          []
      | Placeholder message | Failed message | Network_failed message ->
        L.column
          ~key:item.token
          ~gap:6
          ~padding:10
          ~cross:`start
          ~background:"#839B7F0B"
          ~corner_radius:10
          ~on_appear:visible
          ([ L.text ~value:message ~style_class:"caption" ~foreground:"secondary" [] ]
           @ transfer_bar item.transfer
           @
           match item.presentation with
           | Network_failed _ ->
             [ L.text
                 ~value:"Retry"
                 ~style_class:"caption"
                 ~on_press:(fun _ ->
                   emit ~target_root:(asset_root item.token) ~asset:item.token Retry)
                 []
             ]
           | _ -> [])
      | Hidden ->
        L.text
          ~key:item.token
          ~value:"Waiting for file"
          ~style_class:"caption"
          ~foreground:"secondary"
          ~on_appear:visible
          []
    in
    let render_slot ~gallery (id, file_type, item) =
      let is_image = is_image_type file_type in
      let read_dimensions (item : Journal_media_runtime.item) path publish_preset =
        let payload =
          Json.image_source_to_yojson { path; checksum = item.asset.current_checksum }
          |> Yojson.Safe.to_string
        in
        let on_event (event : Journal_lui_native.event) =
          try
            match Json.image_dimensions_of_yojson (Yojson.Safe.from_string event.payload) with
            | Ok dimensions when dimensions.width > 0 && dimensions.height > 0 ->
              publish_preset item dimensions
            | _ -> ()
          with Yojson.Json_error _ -> ()
        in
        Journal_lui_native.image_dimensions ~payload ~on_event
      in
      let render_content size (item : Journal_media_runtime.item option) =
        match item with
        | Some ({ presentation = File _ | External _; _ } as item) ->
          render_item ~size item
        | Some item ->
          let message =
            match item.presentation with
            | Placeholder message | Failed message | Network_failed message -> message
            | Hidden -> "Waiting for file"
            | External _ | File _ -> "Waiting for file"
          in
          L.column
            ~gap:6
            ~padding:10
            ~cross:`start
            ~on_appear:(fun _ ->
              emit ~target_root:(asset_root item.token) ~asset:item.token Asset)
            ([ L.text
                 ~value:message
                 ~style_class:"caption line-clamp-3"
                 ~foreground:"secondary"
                 []
             ]
             @ transfer_bar item.transfer
             @
             match item.presentation with
             | Network_failed _ ->
               [ L.text
                   ~value:"Retry"
                   ~style_class:"caption"
                   ~on_press:(fun _ ->
                     emit ~target_root:(asset_root item.token) ~asset:item.token Retry)
                   []
               ]
             | _ -> [])
        | None ->
          L.column
            ~padding:10
            ~cross:`start
            [ L.text
                ~value:"Waiting for file"
                ~style_class:"caption line-clamp-3"
                ~foreground:"secondary"
                []
            ]
      in
      let render item preset publish_preset =
        let (width, height) as size =
          if is_image
          then image_size ~gallery (Option.value preset ~default:Square)
          else video_size ~gallery
        in
        let content = render_content size item in
        let children =
          match item, preset with
          | Some ({ presentation = File path; _ } as item), None when is_image ->
            [ content; read_dimensions item path publish_preset ]
          | _ -> [ content ]
        in
        L.column
          ~key:("image-slot:" ^ id)
          ~width
          ~height
          ~cross:`start
          ~background:"#839B7F0B"
          ~corner_radius:10
          ~accessibility_identifier:("journal-image-slot:" ^ id)
          children
      in
      match item with
      | None -> render None None (fun _ _ -> ())
      | Some item ->
        reactive_item item (fun selected preset publish_preset ->
          render (Some selected) preset publish_preset)
    in
    let gallery =
      match thumbnail_slots with
      | [] | [ _ ] -> []
      | slots ->
        [ L.scroll
            ~orientation:`horizontal
            [ L.row ~gap:8 (List.map (render_slot ~gallery:true) slots) ]
        ]
    in
    let body =
      match thumbnail_slots with
      | [ slot ] ->
        L.row
          ~gap:15
          ~cross:`start
          [ L.column ~grow:1. ~cross:`start [ Ui.mount child ]
          ; render_slot ~gallery:false slot
          ]
      | [] | _ :: _ :: _ -> Ui.mount child
    in
    let file_rows =
      List.map (fun item -> reactive_item item (fun item _ _ -> render_item item)) files
    in
    let errors =
      match error with
      | None -> []
      | Some message ->
        [ L.text ~value:message ~style_class:"caption" ~foreground:"secondary" [] ]
    in
    let more_rows =
      if more
      then [ L.text ~value:"Next attachments" ~on_press:(fun _ -> emit Next) [] ]
      else []
    in
    let content =
      L.column
        ~key:("media:" ^ scope ^ ":" ^ root)
        ~gap:12
        ~cross:`start
        ~on_appear:(fun _ -> emit Root)
        ([ body ] @ gallery @ file_rows @ errors @ more_rows)
    in
    (* A modal preview is an overlay, not a spacing child of the row body. *)
    let content =
      L.stack
        [ content
        ; L.dyn
            ~equal:( = )
            (function
              | None -> L.column ~width:0 ~height:0 []
              | Some preview ->
                let payload = Json.preview_to_yojson preview |> Yojson.Safe.to_string in
                Journal_lui_native.image_preview
                  ~payload
                  ~on_event:(fun event ->
                    if Json.dismissed event.payload then close_preview ())
                  [])
            (Signal.value preview)
        ]
    in
    let observers =
      List.filter_map
        (fun target_root ->
           if target_root = root
           then None
           else
             Some
               (L.column
                  ~key:("observe-media:" ^ target_root)
                  ~height:0
                  ~on_appear:(fun _ -> emit ~target_root Root)
                  []))
        observed_roots
    in
    let content =
      if observers = []
      then content
      else
        (* Each new child has its own native appearance lifecycle. A retained
           parent's onAppear alone does not run when lazy children arrive. The
           zero-height overlay does not add gallery gaps or intercept presses. *)
        L.stack [ content; L.column ~key:"media-observers" ~gap:0 ~height:0 observers ]
    in
    L.mount context ?parent content))
;;

let reactive_structure store ~roots ~on_region build =
  Ui.View.of_lui (L.scoped (fun context ->
    let version = Signal.state context.Lui_ui.ui_scheduler 0 in
    let seen = Hashtbl.create (List.length roots) in
    List.iter
      (fun root ->
         if not (Hashtbl.mem seen root)
         then (
           Hashtbl.add seen root ();
           let unsubscribe =
             Store.subscribe_structure store root (fun () ->
               Signal.update version (fun current -> current + 1))
           in
           Signal.on_dispose context.ui_scope unsubscribe))
      roots;
    Signal.on_dispose context.ui_scope (fun () ->
      Signal.dispose_signal (Signal.value version));
    L.dyn
      ~equal:Int.equal
      (fun _ ->
         on_region "media-structure-build";
         Ui.mount (build ()))
      (Signal.value version)))
;;

let view
      ~store
      ?title
      ?(on_region = fun _ -> ())
      ?(observed_roots = [])
      ?asset_root
      ?(known_images = [])
      ?(preview_roots = [])
      ~scope
      ~root
      ~on_event
      child
  =
  let roots = if observed_roots = [] then [ root ] else observed_roots in
  reactive_structure store ~roots ~on_region (fun () ->
    view_content
      ~store
      ?title
      ~on_region
      ~observed_roots
      ?asset_root
      ~known_images
      ~preview_roots
      ~scope
      ~root
      ~media:(Store.find store root)
      ~on_event
      child)
;;

(* Aggregate the known root thumbnail and direct thumbnail assets. Their own descriptors
   keep their lease/event owner, even when the parent references the same asset. *)
let row_content
      ~store
      ?title
      ?(on_region = fun _ -> ())
      ~scope
      ~root
      ~image_children:thumbnail_children
      ~on_event
      child
  =
  let module Runtime = Journal_media_runtime in
  let uuid (item : Runtime.item) =
    Logseq_db_types.Graph_types.Uuid.to_string item.asset.uuid
  in
  let child_ids = Hashtbl.create (List.length thumbnail_children) in
  let thumbnail_children =
    List.filter
      (fun (id, _) ->
         if Hashtbl.mem child_ids id
         then false
         else (
           Hashtbl.add child_ids id ();
           true))
      thumbnail_children
  in
  let parent = Store.find store root in
  let parent_items =
    Option.fold ~none:[] ~some:(fun (v : Runtime.view) -> v.items) parent
  in
  let parent_by_asset = Hashtbl.create (List.length parent_items) in
  List.iter (fun item -> Hashtbl.replace parent_by_asset (uuid item) item) parent_items;
  let owners = Hashtbl.create 16 in
  let seen = Hashtbl.create 16 in
  let add acc owner (item : Runtime.item) =
    let id = uuid item in
    if Hashtbl.mem seen id
    then acc
    else (
      Hashtbl.add seen id ();
      Hashtbl.replace owners item.token owner;
      item :: acc)
  in
  let initial =
    List.fold_left
      (fun acc item ->
         if Hashtbl.mem child_ids (uuid item) then acc else add acc root item)
      []
      parent_items
  in
  let items, errors =
    List.fold_left
      (fun (items, errors) (id, file_type) ->
         let media = if id = root then parent else Store.find store id in
         let own =
           Option.bind media (fun (v : Runtime.view) ->
             List.find_opt (fun item -> uuid item = id) v.items)
         in
         let own, owner =
           match own with
           | Some item -> Some item, id
           | None -> Hashtbl.find_opt parent_by_asset id, root
         in
         let items =
           match own with
           | None -> items
           | Some item -> add items owner { item with file_type }
         in
         let errors =
           match
             if id = root
             then None
             else Option.bind media (fun (v : Runtime.view) -> v.error)
           with
           | None -> errors
           | Some message -> message :: errors
         in
         items, errors)
      (initial, [])
      thumbnail_children
  in
  let base =
    Option.value parent ~default:{ Runtime.items = []; more = false; error = None }
  in
  let errors = Option.to_list base.error @ List.rev errors in
  let media =
    Some
      { base with
        items = List.rev items
      ; error = (if errors = [] then None else Some (String.concat "\n" errors))
      }
  in
  view_content
    ~store
    ?title
    ~on_region
    ~known_images:thumbnail_children
    ~observed_roots:(root :: List.map fst thumbnail_children)
    ~asset_root:(fun token -> Hashtbl.find_opt owners token |> Option.value ~default:root)
    ~scope
    ~root
    ~media
    ~on_event
    child
;;

let row
      ~store
      ?title
      ?(on_region = fun _ -> ())
      ~scope
      ~root
      ~image_children:thumbnail_children
      ~on_event
      child
  =
  reactive_structure
    store
    ~roots:(root :: List.map fst thumbnail_children)
    ~on_region
    (fun () ->
       row_content ~store ?title ~on_region ~scope ~root ~image_children:thumbnail_children ~on_event child)
;;
