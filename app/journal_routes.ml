module Owners = Map.Make (String)
module Drafts = Map.Make (String)
module Path = Lui_navigation.Path

type destination =
  | Journals
  | Favorites

type route =
  | Timeline
  | Detail_loading
  | Detail
  | Missing_detail
  | Failed_detail of string

type detail_route = string

type view =
  | Timeline_view
  | Detail_loading_view of
      { block_id : string
      ; request_generation : int64
      ; session_number : int64
      ; draft_owner : string option
      ; loading_indicator : bool
      ; staged_detail : Journal_detail.t option
      }
  | Detail_view of
      { block_id : string
      ; request_generation : int64
      ; detail : Journal_detail.t
      }
  | Failed_detail_view of
      { block_id : string
      ; request_generation : int64
      ; message : string
      ; draft_owner : string option
      }
  | Missing_detail_view of
      { block_id : string
      ; request_generation : int64
      ; draft_owner : string option
      }

type detached =
  { block_id : string
  ; request_generation : int64
  ; rank : int64
  ; composer : Journal_detail.retained_composer
  }

type t =
  { destination : destination
  ; path : detail_route Path.t
  ; owners : view Owners.t
  ; focus : string option
  ; next_session : int64
  ; next_retained : int64
  ; drafts : detached Drafts.t
  }

let create () =
  { destination = Journals
  ; path = Path.empty
  ; owners = Owners.empty
  ; focus = None
  ; next_session = 1L
  ; next_retained = 1L
  ; drafts = Drafts.empty
  }
;;

let destination t = t.destination

let select_destination t destination =
  if t.destination = destination then t else { t with destination }
;;

let path t = t.path

let active_entry_id t =
  match t.focus with
  | Some id -> Some id
  | None ->
    Option.map
      (fun (entry : detail_route Lui_navigation.entry) -> entry.id)
      (List.nth_opt (List.rev (Path.entries t.path)) 0)
;;

let at_entry t ~entry_id =
  if Owners.mem entry_id t.owners then Some { t with focus = Some entry_id } else None
;;

let current_view t =
  Option.bind (active_entry_id t) (fun id -> Owners.find_opt id t.owners)
  |> Option.value ~default:Timeline_view
;;

let view_route = function
  | Timeline_view -> Timeline
  | Detail_loading_view _ -> Detail_loading
  | Detail_view _ -> Detail
  | Missing_detail_view _ -> Missing_detail
  | Failed_detail_view { message; _ } -> Failed_detail message
;;

let route t = view_route (current_view t)

let loading_indicator t =
  match current_view t with
  | Detail_loading_view owner -> owner.loading_indicator
  | _ -> false
;;

let loading_requests t =
  Owners.fold
    (fun entry_id view requests ->
       match view with
       | Detail_loading_view owner when not owner.loading_indicator ->
         (entry_id, owner.request_generation) :: requests
       | _ -> requests)
    t.owners
    []
;;

let observe_loading_delay t ~entry_id ~request_generation ~elapsed =
  match Owners.find_opt entry_id t.owners with
  | Some (Detail_loading_view owner)
    when owner.request_generation = request_generation
         && elapsed >= 0.1 && not owner.loading_indicator ->
    { t with
      owners = Owners.add entry_id
        (Detail_loading_view { owner with loading_indicator = true }) t.owners
    }
  | _ -> t
;;

let view_block_id = function
  | Timeline_view -> None
  | Detail_loading_view { block_id; _ }
  | Detail_view { block_id; _ }
  | Failed_detail_view { block_id; _ }
  | Missing_detail_view { block_id; _ } -> Some block_id
;;

let view_generation = function
  | Timeline_view -> 0L
  | Detail_loading_view { request_generation; _ }
  | Detail_view { request_generation; _ }
  | Failed_detail_view { request_generation; _ }
  | Missing_detail_view { request_generation; _ } -> request_generation
;;

let detail_block_id t = view_block_id (current_view t)
let detail_request_generation t = view_generation (current_view t)

let initial_load t =
  match current_view t with
  | Detail_loading_view { staged_detail = Some detail; _ } ->
    (match Journal_detail.initial_staging detail with
     | `Load id -> Some (Journal_detail.session_id detail, id)
     | `Waiting | `Ready -> None)
  | _ -> None
;;

let detail t =
  match current_view t with
  | Detail_view { detail; _ } -> Some detail
  | _ -> None
;;

let track_detail_session t detail =
  let session =
    match Journal_detail.child_capture detail with
    | None -> Journal_detail.session_id detail
    | Some capture -> Journal_capture.session_id capture
  in
  let next_session =
    Int64.max
      t.next_session
      (Int64.succ (Journal_ids.Text_input.Session_id.to_int64 session))
  in
  if next_session = t.next_session then t else { t with next_session }
;;

let retain_owner t owner_id =
  match Owners.find_opt owner_id t.owners with
  | Some (Detail_view { block_id; detail; request_generation }) ->
    let t = track_detail_session t detail in
    (match Journal_detail.retain_composer detail with
     | None -> { t with drafts = Drafts.remove owner_id t.drafts }
     | Some composer ->
       { t with
         drafts =
           Drafts.add
             owner_id
             { block_id; request_generation; composer; rank = t.next_retained }
             t.drafts
       ; next_retained = Int64.succ t.next_retained
       })
  | _ -> t
;;

let retain_live_composers t =
  List.fold_left
    (fun t (entry : detail_route Lui_navigation.entry) -> retain_owner t entry.id)
    t
    (Path.entries t.path)
;;

type retained_drafts =
  { composers : detached Drafts.t
  ; next_editor_session : int64
  ; next_rank : int64
  }

let recovery_captures retained =
  Drafts.fold(fun _ draft latest->
    match Drafts.find_opt draft.block_id latest with
    |Some previous when previous.rank>=draft.rank->latest
    |None|Some _->Drafts.add draft.block_id draft latest)retained.composers Drafts.empty
  |> Drafts.bindings |> List.map(fun (block_id,draft)->
    block_id,Journal_detail.retained_capture draft.composer)
;;

let recover_captures captures =
  let composers=List.mapi(fun index (block_id,capture)->
    let rank=Int64.of_int(index+1) in
    "recovered-" ^ Int64.to_string rank,
    {block_id;request_generation=0L;rank;composer=Journal_detail.recover_composer ~parent:block_id capture})captures
    |> List.to_seq |> Drafts.of_seq in
  {composers;next_editor_session=Int64.of_int(List.length captures+1);
    next_rank=Int64.of_int(List.length captures+1)}
;;

let retained_attachments retained =
  Drafts.fold
    (fun _ draft items ->
       List.rev_append (Journal_detail.retained_attachments draft.composer) items)
    retained.composers
    []
;;

let pending_attachments t =
  let items =
    Drafts.fold
      (fun _ draft items ->
         List.rev_append (Journal_detail.retained_attachments draft.composer) items)
      t.drafts
      []
  in
  Owners.fold
    (fun _ view items ->
       match view with
       | Detail_view { detail; _ } ->
         Option.fold
           ~none:items
           ~some:(fun capture ->
             List.rev_append (Journal_capture.pending_attachments capture) items)
           (Journal_detail.child_capture detail)
       | _ -> items)
    t.owners
    items
;;

let child_capture_at t ~entry_id ~request_generation =
  match Owners.find_opt entry_id t.owners with
  | Some (Detail_view owner) when owner.request_generation = request_generation ->
    Journal_detail.child_capture owner.detail
  | _ ->
    Option.bind (Drafts.find_opt entry_id t.drafts) (fun draft ->
      if draft.request_generation = request_generation
      then Some (Journal_detail.retained_capture draft.composer)
      else None)
;;

let child_saving_at t ~entry_id ~request_generation =
  match Owners.find_opt entry_id t.owners with
  | Some (Detail_view owner) when owner.request_generation = request_generation ->
    Journal_detail.mode owner.detail = Saving_child
  | _ ->
    Option.fold
      ~none:false
      ~some:(fun draft ->
        draft.request_generation = request_generation
        && Journal_detail.retained_saving draft.composer)
      (Drafts.find_opt entry_id t.drafts)
;;

let map_child_capture_at t ~entry_id ~request_generation ~f =
  match Owners.find_opt entry_id t.owners with
  | Some (Detail_view owner) when owner.request_generation = request_generation ->
    let next = Journal_detail.map_child_capture owner.detail ~f in
    if next == owner.detail
    then t
    else
      { t with
        owners = Owners.add entry_id (Detail_view { owner with detail = next }) t.owners
      }
  | _ ->
    (match Drafts.find_opt entry_id t.drafts with
     | Some draft when draft.request_generation = request_generation ->
       let composer = Journal_detail.map_retained_capture draft.composer ~f in
       if composer == draft.composer
       then t
       else { t with drafts = Drafts.add entry_id { draft with composer } t.drafts }
     | _ -> t)
;;

let child_attachment_imports t ~child ~parent =
  let found =
    Drafts.fold
      (fun _ draft found ->
         match found with
         | Some _ -> found
         | None ->
           Journal_detail.retained_attachment_imports draft.composer ~child ~parent)
      t.drafts
      None
  in
  Owners.fold
    (fun _ view found ->
       match found, view with
       | None, Detail_view { detail; _ } ->
         Journal_detail.child_attachment_imports detail ~child ~parent
       | _ -> found)
    t.owners
    found
;;

let retain_drafts ~interrupted t =
  let t = retain_live_composers t in
  { composers =
      (if interrupted
       then
         Drafts.map
           (fun draft ->
              { draft with
                composer = Journal_detail.interrupt_retained_composer draft.composer
              })
           t.drafts
       else t.drafts)
  ; next_editor_session = t.next_session
  ; next_rank = t.next_retained
  }
;;

let restore_drafts t retained =
  { t with
    drafts = retained.composers
  ; next_session = Int64.max t.next_session retained.next_editor_session
  ; next_retained = Int64.max t.next_retained retained.next_rank
  }
;;

let latest_detached t block_id =
  Drafts.fold
    (fun id (draft : detached) found ->
       if draft.block_id <> block_id
       then found
       else (
         match found with
         | Some (_, old) when old.rank >= draft.rank -> found
         | _ -> Some (id, draft)))
    t.drafts
    None
;;

let open_detail t ~block_id ~request_generation =
  let t =
    Owners.fold
      (fun _ view t ->
         match view with
         | Detail_view { detail; _ } -> track_detail_session t detail
         | _ -> t)
      t.owners
      t
  in
  let has_live =
    Owners.exists (fun _ view -> view_block_id view = Some block_id) t.owners
  in
  let draft_owner =
    if has_live then None else Option.map fst (latest_detached t block_id)
  in
  let path = Path.push block_id t.path in
  let owner_id = (List.hd (List.rev (Path.entries path))).id in
  let session_number = Int64.max t.next_session (Int64.succ request_generation) in
  { t with
    path
  ; focus = None
  ; next_session = Int64.succ session_number
  ; owners =
      Owners.add
        owner_id
        (Detail_loading_view { block_id; request_generation; session_number; draft_owner
          ; loading_indicator = false; staged_detail = None
          })
        t.owners
  }
;;

let open_favorite
      t
      ~request_generation
      (item : Worker_pure_data.favorite_item)
  =
  match item.target with
  | Worker_pure_data.V2_favorite_page { uuid; _ } | Worker_pure_data.V2_favorite_block { uuid; _ } ->
    let block_id = Logseq_db_types.Graph_types.Uuid.to_string uuid in
    ( open_detail t ~block_id ~request_generation
    , Some
        (Journal_graph_request.Load_detail
           { block_id; after = None; limit = 128; request_generation }) )
;;

let settle_initial t ~entry_id =
  match Owners.find_opt entry_id t.owners with
  | Some (Detail_loading_view ({ staged_detail = Some detail; _ } as loading))
    when Journal_detail.initial_staging detail = `Ready ->
    let draft =
      Option.bind loading.draft_owner (fun id -> Drafts.find_opt id t.drafts)
    in
    let detail =
      match draft with
      | None -> detail
      | Some draft -> Journal_detail.restore_composer detail draft.composer
    in
    let t = track_detail_session t detail in
    { t with
      drafts =
        (match loading.draft_owner with
         | None -> t.drafts
         | Some id -> Drafts.remove id t.drafts)
    ; owners =
        Owners.add entry_id
          (Detail_view
             { block_id = loading.block_id
             ; request_generation = loading.request_generation
             ; detail
             })
          t.owners
    }
  | _ -> t
;;

let update_detail_at t ~entry_id detail =
  match Owners.find_opt entry_id t.owners with
  | Some (Detail_view owner) when owner.detail == detail -> t
  | Some (Detail_view owner) ->
    let t = track_detail_session t detail in
    { t with owners = Owners.add entry_id (Detail_view { owner with detail }) t.owners }
  | Some (Detail_loading_view ({ staged_detail = Some old; _ } as owner)) ->
    if old == detail
    then t
    else
      settle_initial
        { t with
          owners = Owners.add entry_id
            (Detail_loading_view { owner with staged_detail = Some detail }) t.owners
        }
        ~entry_id
  | _ -> t
;;

let load_initial t =
  match active_entry_id t, current_view t with
  | Some entry_id, Detail_loading_view { staged_detail = Some detail; _ } ->
    let { Journal_detail.next; effects } = Journal_detail.step detail Load_initial_next in
    update_detail_at t ~entry_id next, effects
  | _ -> t, []
;;

let update_detail t detail =
  match active_entry_id t with
  | None -> t
  | Some entry_id -> update_detail_at t ~entry_id detail
;;

let map_details t ~f =
  Owners.fold
    (fun entry_id view t ->
       match view with
       | Detail_view { detail; _ } -> update_detail_at t ~entry_id (f detail)
       | Detail_loading_view { staged_detail = Some detail; _ } ->
         let next = Journal_detail.account_initial_update ~previous:detail (f detail) in
         update_detail_at t ~entry_id next
       | _ -> t)
    t.owners
    t
;;

let child_consumed t command ~detail ~draft =
  let found,accepted=Owners.fold(fun _ view (found,accepted)->
    let owner=match view with Detail_view{detail;_}->Some detail
      | Detail_loading_view{staged_detail;_}->staged_detail|_->None in
    match owner with Some owner when Journal_detail.has_child_request owner command ->true,accepted && detail owner
      | _->found,accepted) t.owners (false,true) in
  let found,accepted=Drafts.fold(fun _ owner(found,accepted)->
    if Journal_detail.retained_has_child_request owner.composer command then true,accepted && draft owner.composer
    else found,accepted) t.drafts (found,accepted) in
  found && accepted
;;
let has_child_request t command = child_consumed t command ~detail:(fun _->true) ~draft:(fun _->true)
let preview_child_created t ~command ~child ~parent ~error =
  let drafts=Drafts.map(fun draft->
    let composer=Journal_detail.preview_retained_child draft.composer ~command ~child ~parent ~error in
    if composer==draft.composer then draft else {draft with composer})t.drafts in
  map_details {t with drafts} ~f:(fun detail->Journal_detail.preview_child_created detail ~command ~child ~parent ~error)
;;
let preview_child_failure t ~command ~message =
  let drafts=Drafts.map(fun draft->
    let composer=Journal_detail.preview_retained_failure draft.composer ~command ~message in
    if composer==draft.composer then draft else {draft with composer})t.drafts in
  map_details {t with drafts} ~f:(fun detail->Journal_detail.preview_child_failure detail ~command ~message)
;;
let child_projection_applied t ~command ~child ~parent ~error =
  child_consumed t command
    ~detail:(fun detail->Journal_detail.child_projection_applied detail ~command ~child ~parent ~error)
    ~draft:(fun draft->Journal_detail.retained_projection_applied draft ~command ~child ~parent ~error)
;;
let child_failure_applied t ~command ~message = child_consumed t command
  ~detail:(fun detail->Journal_detail.child_failure_applied detail ~command ~message)
  ~draft:(fun draft->Journal_detail.retained_failure_applied draft ~command ~message)
;;
let release_rejected_child t ~command ~message =
  let drafts=Drafts.map(fun draft->
    let composer=Journal_detail.release_rejected_retained draft.composer ~command ~message in
    if composer==draft.composer then draft else {draft with composer})t.drafts in
  map_details {t with drafts} ~f:(fun detail->Journal_detail.release_rejected_child detail ~command ~message)
;;

let apply_detail_response t ~request_generation projection =
  Owners.fold
    (fun entry_id view t ->
       match view with
       | Detail_loading_view ({ staged_detail = None; _ } as loading)
         when loading.request_generation = request_generation
              && loading.block_id
                 = Journal_model.id projection.Journal_graph_projection.root ->
         let detail =
           Journal_detail.create ~session_number:loading.session_number projection
         in
         settle_initial
           { t with
             owners = Owners.add entry_id
               (Detail_loading_view { loading with staged_detail = Some detail }) t.owners
           }
           ~entry_id
       | Detail_loading_view { staged_detail = Some detail; _ } ->
         let { Journal_detail.next; _ } =
           Journal_detail.step detail (Loaded (request_generation, projection))
         in
         update_detail_at t ~entry_id next
       | Detail_view { detail; _ } ->
         let { Journal_detail.next; _ } =
           Journal_detail.step detail (Loaded (request_generation, projection))
         in
         update_detail_at t ~entry_id next
       | _ -> t)
    t.owners
    t
;;

let apply_detail_failure
      ?block_id
      ?(stale_cursor = false)
      t
      ~request_generation
      ~missing
      ~message
  =
  Owners.fold
    (fun entry_id view t ->
       match view with
       | Detail_loading_view ({ staged_detail = None; _ } as loading)
         when loading.request_generation = request_generation
              && (block_id = None || block_id = Some loading.block_id) ->
         let view =
           if missing
           then Missing_detail_view { block_id = loading.block_id; request_generation
             ; draft_owner = loading.draft_owner }
           else
             Failed_detail_view
               { block_id = loading.block_id; request_generation; message
               ; draft_owner = loading.draft_owner
               }
         in
         { t with owners = Owners.add entry_id view t.owners }
       | Detail_loading_view ({ staged_detail = Some detail; _ } as loading) ->
         let { Journal_detail.next; _ } =
           Journal_detail.step detail
             (Load_failed (request_generation, stale_cursor, message))
         in
         if next == detail
         then t
         else
           { t with
             owners = Owners.add entry_id
               (Failed_detail_view
                  { block_id = loading.block_id
                  ; request_generation = loading.request_generation
                  ; message
                  ; draft_owner = loading.draft_owner
                  })
               t.owners
           }
       | Detail_view { detail; _ } ->
         let { Journal_detail.next; _ } =
           Journal_detail.step
             detail
             (Load_failed (request_generation, stale_cursor, message))
         in
         if next = detail then t else update_detail_at t ~entry_id next
       | _ -> t)
    t.owners
    t
;;

let apply_missing_detail t ~request_generation =
  apply_detail_failure t ~request_generation ~missing:true ~message:"Block unavailable"
;;

let apply_child_created t ~child ~parent =
  let drafts =
    Drafts.filter_map
      (fun _ draft ->
         Option.map
           (fun composer -> { draft with composer })
           (Journal_detail.complete_retained_composer draft.composer ~child ~parent))
      t.drafts
  in
  let t = if drafts = t.drafts then t else { t with drafts } in
  map_details t ~f:(fun detail ->
    Journal_detail.apply_child_created detail ~child ~parent)
;;

let apply_child_failure t ~block_id ~message =
  let drafts =
    Drafts.map
      (fun draft ->
         let composer =
           Journal_detail.fail_retained_composer draft.composer ~block_id ~message
         in
         if composer == draft.composer then draft else { draft with composer })
      t.drafts
  in
  let t = if drafts = t.drafts then t else { t with drafts } in
  map_details t ~f:(fun detail ->
    (Journal_detail.step detail (Append_failed (block_id, message))).next)
;;

let await_child_confirmation t ~block_id =
  let drafts=Drafts.map(fun draft->
    let composer=Journal_detail.await_retained_confirmation draft.composer ~block_id in
    if composer==draft.composer then draft else {draft with composer})t.drafts in
  let t=if drafts==t.drafts then t else {t with drafts}in
  map_details t ~f:(fun detail->Journal_detail.await_child_confirmation detail ~block_id)
;;

let accept_path t path =
  let original = Path.entries t.path
  and next = Path.entries path in
  let rec prefix before after =
    match before, after with
    | _, [] -> true
    | ( (a : detail_route Lui_navigation.entry) :: rest
      , (b : detail_route Lui_navigation.entry) :: tail )
      when a.id = b.id -> prefix rest tail
    | _ -> false
  in
  if not (prefix original next)
  then t
  else if List.length original = List.length next
  then t
  else (
    let kept =
      List.fold_left
        (fun kept (entry : detail_route Lui_navigation.entry) ->
           Owners.add entry.id Timeline_view kept)
        Owners.empty
        next
    in
    let t =
      List.fold_left
        (fun t (entry : detail_route Lui_navigation.entry) ->
           if Owners.mem entry.id kept
           then t
           else (
             let t = retain_owner t entry.id in
             { t with owners = Owners.remove entry.id t.owners }))
        t
        original
    in
    { t with path; focus = None })
;;

let back t = accept_path t (Path.pop t.path)
let pop_to_root t = accept_path t (Path.pop_to_root t.path)

let retry_detail_at t ~entry_id ~request_generation =
  match Owners.find_opt entry_id t.owners with
  | None | Some Timeline_view -> t, None
  | Some view ->
    let block_id = Option.get (view_block_id view) in
    let t = retain_owner t entry_id in
    let session_number = Int64.max t.next_session (Int64.succ request_generation) in
    let draft_owner =
      if Drafts.mem entry_id t.drafts
      then Some entry_id
      else (
        match view with
        | Detail_loading_view loading -> loading.draft_owner
        | Failed_detail_view failed -> failed.draft_owner
        | Missing_detail_view missing -> missing.draft_owner
        | _ -> None)
    in
    ( { t with
        owners =
          Owners.add
            entry_id
            (Detail_loading_view
               { block_id; request_generation; session_number; draft_owner
          ; loading_indicator = false; staged_detail = None
          })
            t.owners
      ; next_session = Int64.succ session_number
      ; focus = None
      }
    , Some
        (Journal_graph_request.Load_detail
           { block_id; after = None; limit = 128; request_generation }) )
;;

let retry_detail t ~request_generation =
  match active_entry_id t with
  | None -> t, None
  | Some entry_id -> retry_detail_at t ~entry_id ~request_generation
;;

let background t = t
let graph_unavailable t = restore_drafts (create ()) (retain_drafts ~interrupted:true t)

let runtime_replaced t =
  let generation =
    Owners.fold (fun _ view n -> Int64.max n (view_generation view)) t.owners 0L
  in
  let t, _ =
    List.fold_left
      (fun (t, generation) (entry : detail_route Lui_navigation.entry) ->
         let generation = Int64.succ generation in
         let next, _ =
           retry_detail_at t ~entry_id:entry.id ~request_generation:generation
         in
         next, generation)
      (t, generation)
      (Path.entries t.path)
  in
  t
;;

let commit_delete t ~block_id =
  let t =
    Owners.fold
      (fun entry_id view t ->
         match view with
         | Detail_view owner when owner.block_id = block_id -> retain_owner t entry_id
         | _ -> t)
      t.owners
      t
  in
  let t =
    Owners.fold
      (fun entry_id view t ->
         match view with
         | Detail_view owner when owner.block_id = block_id ->
           { t with
             owners =
               Owners.add
                 entry_id
                 (Missing_detail_view
                    { block_id = owner.block_id
                    ; request_generation = owner.request_generation
                    ; draft_owner = None
                    })
                 t.owners
           }
         | Detail_loading_view owner when owner.block_id = block_id ->
           { t with
             owners =
               Owners.add
                 entry_id
                 (Missing_detail_view
                    { block_id = owner.block_id
                    ; request_generation = owner.request_generation
                    ; draft_owner = None
                    })
                 t.owners
           }
         | Detail_view owner ->
           (match Journal_detail.remove_block owner.detail ~block_id with
            | None -> t
            | Some detail -> update_detail_at t ~entry_id detail)
         | Detail_loading_view { staged_detail = Some detail; _ } ->
           (match Journal_detail.remove_block detail ~block_id with
            | None -> t
            | Some detail -> update_detail_at t ~entry_id detail)
         | _ -> t)
      t.owners
      t
  in
  let retired, kept =
    Drafts.partition (fun _ draft -> draft.block_id = block_id) t.drafts
  in
  let files =
    Drafts.fold
      (fun _ draft files ->
         List.rev_append (Journal_detail.retained_attachments draft.composer) files)
      retired
      []
  in
  if Drafts.is_empty retired then t, [] else { t with drafts = kept }, files
;;

module Favorites = struct
  module Hidden = Set.Make (String)
  module G = Logseq_db_types.Graph_types

  module Machine = struct
    type output_instruction = Journal_graph_request.favorites_request

    type page =
      { items : Worker_pure_data.favorite_item list
      ; next : Journal_graph_request.favorites_cursor option
      }

    type query_error =
      | Stale_cursor
      | Read_failed of string

    type input_event =
      | Select of bool
      | Invalidate
      | Hide_target of string
      | Retry
      | Visible of
          { first_index : int
          ; last_exclusive : int
          }
      | Completed of output_instruction * (page, query_error) result

    type rows = Worker_pure_data.favorite_item Rrbvec.t

    type read_mode =
      | Append_page
      | Collect_pages of rows

    type query_status =
      | Idle
      | Reading of { ticket : output_instruction; mode : read_mode }
      | Failed of string

    type t =
      { graph_generation : int
      ; next_request : int64
      ; revision : int
      ; active : bool
      ; dirty : bool
      ; initialized : bool
      ; items : rows
      ; hidden_targets : Hidden.t
      ; cursor : Journal_graph_request.favorites_cursor option
      ; query_status : query_status
      ; refresh_count : int
      }

    type config = { graph_generation : int }
    type init_error = |
    type transition = { next : t; effects : output_instruction list }

    let initial ({ graph_generation } : config) =
      Ok
        { graph_generation
        ; next_request = 1L
        ; revision = 0
        ; active = false
        ; dirty = true
        ; initialized = false
        ; items = Rrbvec.empty
        ; hidden_targets = Hidden.empty
        ; cursor = None
        ; query_status = Idle
        ; refresh_count = 0
        }
    ;;

    let revision t = t.revision

    let block_target (item : Worker_pure_data.favorite_item) =
      match item.target with
      | V2_favorite_page _ -> None
      | V2_favorite_block { uuid; _ } -> Some (G.Uuid.to_string uuid)
    ;;

    let items t =
      Rrbvec.filter
        (fun item ->
           match block_target item with
           | None -> true
           | Some id -> not (Hidden.mem id t.hidden_targets))
        t.items
    ;;

    let loading t = match t.query_status with Reading _ -> true | _ -> false
    let error t = match t.query_status with Failed message -> Some message | _ -> None
    let initialized t = t.initialized
    let has_more t = Option.is_some t.cursor

    let loaded ticket (result : Journal_worker_coordination.Worker_api.favorites) =
      Completed (ticket, Ok { items = result.items; next = result.next })
    ;;

    let no_effect next = { next; effects = [] }

    let request (t : t) ~mode cursor =
      let ticket : output_instruction =
        { graph_generation = t.graph_generation
        ; request_generation = t.next_request
        ; limit = 50
        ; cursor
        }
      in
      { next =
          { t with
            query_status = Reading { ticket; mode }
          ; next_request = Int64.succ t.next_request
          }
      ; effects = [ ticket ]
      }
    ;;

    let refresh t =
      request
        { t with dirty = false; refresh_count = Rrbvec.length t.items }
        ~mode:(Collect_pages Rrbvec.empty)
        None
    ;;

    let start_if_needed t =
      match t.query_status with
      | Idle when t.active ->
        if t.dirty || not t.initialized
        then refresh t
        else (
          match t.cursor with
          | Some _ when Rrbvec.is_empty (items t) -> request t ~mode:Append_page t.cursor
          | _ -> no_effect t)
      | _ -> no_effect t
    ;;

    let publish_page t mode (page : page) =
      let rows, needs_more =
        match mode with
        | Append_page -> Rrbvec.append_list t.items page.items, page.items = []
        | Collect_pages staged ->
          let rows = Rrbvec.append_list staged page.items in
          rows, Rrbvec.length rows < max 1 t.refresh_count
      in
      let t = { t with cursor = page.next } in
      match page.next with
      | Some _ when needs_more -> request t ~mode:(Collect_pages rows) page.next
      | _ ->
        start_if_needed
          { t with
            items = rows
          ; query_status = Idle
          ; initialized = true
          ; revision = t.revision + 1
          }
    ;;

    let complete t ticket result =
      match t.query_status with
      | Reading read when read.ticket = ticket ->
        (match result with
         | Ok page -> publish_page t read.mode page
         | Error Stale_cursor ->
           let t = { t with query_status = Idle; dirty = true; cursor = None } in
           if t.active then refresh t else no_effect t
         | Error (Read_failed message) ->
           no_effect { t with query_status = Failed message; dirty = true })
      | _ -> no_effect t
    ;;

    let step t = function
      | Select active -> start_if_needed { t with active }
      | Invalidate -> start_if_needed { t with dirty = true }
      | Hide_target id ->
        if Hidden.mem id t.hidden_targets
        then no_effect t
        else
          start_if_needed
            { t with hidden_targets = Hidden.add id t.hidden_targets; revision = t.revision + 1 }
      | Retry -> if loading t then no_effect t else refresh t
      | Visible { first_index = _; last_exclusive } ->
        (match t.query_status, t.cursor with
         | Idle, Some _ when t.active && last_exclusive + 12 >= Rrbvec.length (items t) ->
           request t ~mode:Append_page t.cursor
         | _ -> no_effect t)
      | Completed (ticket, result) -> complete t ticket result
    ;;

    let show_input_event = function
      | Select true -> "select"
      | Select false -> "deselect"
      | Invalidate -> "invalidate"
      | Hide_target _ -> "hide target"
      | Retry -> "retry"
      | Visible { first_index; last_exclusive } ->
        Printf.sprintf "visible [%d,%d)" first_index last_exclusive
      | Completed (_, Ok _) -> "page loaded"
      | Completed (_, Error Stale_cursor) -> "stale cursor"
      | Completed (_, Error (Read_failed _)) -> "read failed"
    ;;

    let show t =
      let status =
        match t.query_status with Idle -> "idle" | Reading _ -> "reading" | Failed _ -> "failed"
      in
      Printf.sprintf
        "favorites(%s, active=%b, dirty=%b, initialized=%b, rows=%d, revision=%d)"
        status t.active t.dirty t.initialized (Rrbvec.length t.items) t.revision
    ;;
  end

  include Machine

  module Test :
    Stm_spec.TEST
      with type t = t
       and type config = config
       and type init_error = init_error
       and type input_event = input_event
       and type output_instruction = output_instruction
       and type transition = transition = struct
    include Machine

    let precond _ = function
      | Visible { first_index; last_exclusive } ->
        first_index >= 0 && first_index <= last_exclusive && last_exclusive <= max_int - 12
      | Completed (ticket, result) ->
        ticket.limit = 50
        && Int64.compare ticket.request_generation 1L >= 0
        && (match result with Ok page -> List.length page.items <= ticket.limit | Error _ -> true)
      | Hide_target id -> id <> ""
      | Select _ | Invalidate | Retry -> true
    ;;

    let postcond (before : t) event { next; effects } =
      let query cursor =
        match effects with
        | [ ticket ] -> ticket.cursor = cursor
        | _ -> false
      in
      let cache_kept =
        next.items = before.items
        && next.initialized = before.initialized
      in
      let effect_binding =
        match effects, next.query_status with
        | [], _ -> next.next_request = before.next_request
        | [ ticket ], Reading read ->
          read.ticket = ticket
          && ticket.graph_generation = before.graph_generation
          && ticket.request_generation = before.next_request
          && ticket.limit = 50
          && next.next_request = Int64.succ before.next_request
        | _ -> false
      in
      let check_refresh count =
        query None && not next.dirty && next.refresh_count = count
        &&
        match next.query_status with
        | Reading { mode = Collect_pages staged; _ } -> Rrbvec.is_empty staged
        | _ -> false
      in
      let check_append cursor dirty =
        query (Some cursor) && next.dirty = dirty
        &&
        match next.query_status with
        | Reading { mode = Append_page; _ } -> true
        | _ -> false
      in
      let auto_query status ~dirty =
        match status, next.active, next.cursor with
        | Idle, true, _ when dirty || not next.initialized ->
          check_refresh (Rrbvec.length next.items)
        | Idle, true, Some cursor when Rrbvec.is_empty (items next) ->
          check_append cursor dirty
        | _ -> effects = [] && next.query_status = status && next.dirty = dirty
      in
      let expected_active = match event with Select active -> active | _ -> before.active in
      let expected_hidden =
        match event with Hide_target id -> Hidden.add id before.hidden_targets | _ -> before.hidden_targets
      in
      next.graph_generation = before.graph_generation
      && next.active = expected_active
      && Hidden.equal next.hidden_targets expected_hidden
      && effect_binding
      &&
      match event with
      | Select _ | Invalidate | Hide_target _ ->
        let dirty = event = Invalidate || before.dirty in
        let hidden_changed = not (Hidden.equal expected_hidden before.hidden_targets) in
        cache_kept && next.cursor = before.cursor
        && next.revision = before.revision + Bool.to_int hidden_changed
        &&
        (match event with
         | Hide_target _ when not hidden_changed -> next == before && effects = []
         | _ -> auto_query before.query_status ~dirty)
      | Retry ->
        cache_kept && next.cursor = before.cursor && next.revision = before.revision
        && (if loading before then next == before && effects = []
            else check_refresh (Rrbvec.length before.items))
      | Visible { last_exclusive; _ } ->
        cache_kept && next.cursor = before.cursor && next.revision = before.revision
        &&
        (match before.query_status, before.cursor with
         | Idle, Some cursor
           when before.active && Rrbvec.length (items before) - last_exclusive <= 12 ->
           check_append cursor before.dirty
         | _ -> next == before && effects = [])
      | Completed (ticket, result) ->
        (match before.query_status with
         | Reading read when read.ticket = ticket ->
           (match result with
            | Error Stale_cursor ->
              cache_kept && next.revision = before.revision && next.cursor = None
              && (if before.active then check_refresh (Rrbvec.length before.items)
                  else effects = [] && next.query_status = Idle && next.dirty)
            | Error (Read_failed message) ->
              cache_kept && next.revision = before.revision && next.cursor = before.cursor
              && effects = [] && next.query_status = Failed message && next.dirty
            | Ok page ->
              let previous, minimum =
                match read.mode with
                | Append_page -> before.items, Rrbvec.length before.items + 1
                | Collect_pages staged -> staged, max 1 before.refresh_count
              in
              let rows = Rrbvec.to_list previous @ page.items in
              next.cursor = page.next
              &&
              (match page.next with
               | Some cursor when List.length rows < minimum ->
                 cache_kept && next.revision = before.revision
                 && next.dirty = before.dirty && next.refresh_count = before.refresh_count
                 && query (Some cursor)
                 &&
                 (match next.query_status with
                  | Reading { mode = Collect_pages staged; _ } -> Rrbvec.to_list staged = rows
                  | _ -> false)
               | _ ->
                 Rrbvec.to_list next.items = rows && next.initialized
                 && next.revision = before.revision + 1
                 && auto_query Idle ~dirty:before.dirty))
         | _ -> next == before && effects = [])
    ;;

    let uuid generation index =
      Printf.sprintf "00000000-0000-4000-8000-%08Lx%04x"
        (Int64.logand generation 0xffff_ffffL)
        index
      |> G.Uuid.of_string
      |> Result.get_ok
    ;;

    let generated_page (ticket : output_instruction) count =
      let items =
        List.init count (fun i ->
          let uuid index = uuid ticket.request_generation index in
          let target : Worker_pure_data.favorite_target =
            if i mod 2 = 0
            then V2_favorite_block { uuid = uuid (2 * i); title = ""; revision = "block"; task_status = None }
            else V2_favorite_page { uuid = uuid (2 * i); title = ""; revision = "page" }
          in
          Worker_pure_data.
            { membership_uuid = uuid (2 * i + 1)
            ; membership_order = string_of_int i
            ; membership_revision = "member"
            ; target
            })
      in
      { items; next = None }
    ;;

    let arb_input_event state =
      let open QCheck.Gen in
      let visible_count = Rrbvec.length (items state) in
      let visible =
        map
          (fun last_exclusive -> Visible { first_index = 0; last_exclusive })
          (oneof_list [ 0; visible_count ])
      in
      let targets = List.filter_map block_target (Rrbvec.to_list state.items) in
      let hide =
        map (fun id -> Hide_target id)
          (oneof_list (G.Uuid.to_string (uuid 0L 0) :: targets))
      in
      let stale_ticket : output_instruction =
        match state.query_status with
        | Reading { ticket; _ } when ticket.request_generation > 1L ->
          { ticket with request_generation = Int64.pred ticket.request_generation }
        | _ ->
          { graph_generation = state.graph_generation lxor 1
          ; request_generation = 1L
          ; limit = 50
          ; cursor = None
          }
      in
      let reply ticket result = Completed (ticket, result) in
      let common =
        [ 3, return (Select (not state.active))
        ; 2, return Invalidate
        ; 1, return Retry
        ; 1, return (reply stale_ticket (Error Stale_cursor))
        ; 2, visible
        ; 2, hide
        ]
      in
      let choices =
        match state.query_status with
        | Reading { ticket; _ } ->
          (6, map (fun count -> reply ticket (Ok (generated_page ticket count))) (int_range 0 4))
          :: (2, return (reply ticket (Error (Read_failed "Read failed"))))
          :: (1, return (reply ticket (Error Stale_cursor)))
          :: common
        | Idle | Failed _ -> common
      in
      QCheck.make ~print:show_input_event (oneof_weighted choices)
    ;;
  end
end

let child_chain t ~command =
  let active=Owners.to_seq t.owners |> Seq.find_map(fun(_,view)->match view with
    | Detail_view{detail;_}|Detail_loading_view{staged_detail=Some detail;_}->Journal_detail.child_chain detail ~command
    | _->None) in
  match active with Some _->active|None->Drafts.to_seq t.drafts |> Seq.find_map(fun(_,draft)->
    Journal_detail.retained_child_chain draft.composer ~command)
let retain_child_chain t ~command chain =
  let drafts=Drafts.fold(fun key draft drafts->
    let composer=Journal_detail.retain_retained_child_chain draft.composer ~command chain in
    if composer==draft.composer then drafts else Drafts.add key {draft with composer} drafts)
    t.drafts t.drafts in
  let t=if drafts==t.drafts then t else {t with drafts} in
  map_details t ~f:(fun detail->Journal_detail.retain_child_chain detail ~command chain)
;;

let observation_missing t ~entry_id ~request_generation ~block_id =
  match Owners.find_opt entry_id t.owners with
  | Some view when view_generation view=request_generation && view_block_id view=Some block_id ->
    let t=retain_owner t entry_id in
    {t with owners=Owners.add entry_id (Missing_detail_view{block_id;request_generation;draft_owner=Some entry_id})t.owners}
  | _->t
;;
let observation_recover t ~entry_id ~request_generation ~block_id =
  match Owners.find_opt entry_id t.owners with
  | Some (Missing_detail_view _|Failed_detail_view _) as found
    when Option.fold ~none:false ~some:(fun view->view_generation view=request_generation && view_block_id view=Some block_id) found ->
    {t with next_session=Int64.succ t.next_session;
      owners=Owners.add entry_id(Detail_loading_view{block_id;request_generation;session_number=t.next_session;
        draft_owner=Some entry_id;loading_indicator=false;staged_detail=None})t.owners}
  | _->t
;;

let pending_child_submissions t =
  let remember submissions ((command:Journal_graph_projection.create_child),chain) =
    match Drafts.find_opt command.Journal_graph_projection.mutation_id submissions with
    |Some((previous:Journal_graph_projection.create_child),_) when previous.status_intent_revision>=command.status_intent_revision->submissions
    |_->Drafts.add command.mutation_id(command,chain)submissions in
  let submissions=Owners.fold(fun _ view submissions->
    let pending=match view with
      |Detail_view{detail;_}|Detail_loading_view{staged_detail=Some detail;_}->Journal_detail.pending_submission detail
      |_->None in
    Option.fold ~none:submissions ~some:(remember submissions)pending)t.owners Drafts.empty in
  let submissions=Drafts.fold(fun _ draft submissions->
    Option.fold ~none:submissions ~some:(remember submissions)
      (Journal_detail.retained_pending_submission draft.composer))t.drafts submissions in
  Drafts.fold(fun _ submission out->Rrbvec.push_back out submission)submissions Rrbvec.empty
