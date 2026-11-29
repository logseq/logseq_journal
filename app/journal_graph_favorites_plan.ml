module Graph = Logseq_db_types.Graph_types
module Error = Logseq_db_worker.Error
module Worker = Journal_worker_coordination.Worker_api
module Data = Worker_pure_data
module Keys = Set.Make (String)
module By_key = Map.Make (String)

(* Both checks on owned targets and admission of pending reads are bounded.
   Keep sizes with the persistent maps so admitting each item remains logarithmic. *)
module Index = struct
  type 'a t = { entries : 'a By_key.t; size : int }

  let empty = { entries = By_key.empty; size = 0 }
  let mem key t = By_key.mem key t.entries
  let add key value t =
    { entries = By_key.add key value t.entries
    ; size = if mem key t then t.size else t.size + 1
    }
  ;;

  let remove key t =
    if mem key t
    then { entries = By_key.remove key t.entries; size = t.size - 1 }
    else t
  ;;
end

type read =
  | List_favorites of Journal_graph_request.favorites_request
  | Favorite_dependency of
      { epoch : int64
      ; sequence : int64
      ; uuid : Graph.Uuid.t
      ; seen : string list
      ; page : bool
      }
  | Favorite_page_candidate of Graph.Uuid.t
  | Favorite_memberships of
      { epoch : int64
      ; sequence : int64
      ; page : Graph.Uuid.t
      ; consumed : int
      ; seen : Data.child_member Worker.continuation list
      ; after : Data.child_member Worker.continuation option
      }

type rejection =
  | Projection_rejection of string
  | Worker_rejection of
      { operation : string; request_id : Graph.Uuid.t; error : Error.t }

type notification =
  | Favorites_loaded of Journal_graph_request.favorites_request * Worker.favorites
  | Favorites_failed of Journal_graph_request.favorites_request * bool * string
  | Favorites_invalidated
  | Diagnostic of { operation : string; request_id : Graph.Uuid.t; error : Error.t }
  | Rejected of rejection

type input_event =
  | Reset
  | Load of Journal_graph_request.favorites_request
  | Abandoned of read
  | Changes of
      { blocks : Graph.Uuid.t list
      ; pages : Graph.Uuid.t list
      ; structures : Data.structure_interest list
      }
  | List_completed of read * Worker.favorites
  | Page_completed of read * Data.page_lookup
  | Block_completed of read * Data.block_lookup
  | Memberships_completed of
      read * Data.child_member list * Data.child_member Worker.continuation option
  | Read_failed of
      { read : read
      ; request_id : Graph.Uuid.t
      ; code : Error.code
      ; message : string
      ; error : Error.t
      }

type demand = Foreground | Background

type reference_snapshot =
  | Page_snapshot of Data.page_lookup
  | Block_snapshot of Data.block_lookup
  | Membership_rows of Data.child_member list

type output_instruction =
  | Read :
      { demand : demand
      ; maximum_items : int
      ; operation : read
      ; query : 'a Worker.query
      }
      -> output_instruction
  | Remember_page of Graph.page
  | Observe_reference of reference_snapshot
  | Respond of notification

type t =
  { epoch : int64
  ; next_read : int64
  ; initialized : bool
  ; favorites_page : Graph.Uuid.t option
  ; dependencies : unit Index.t
  ; members : Keys.t
  ; targets : Data.favorite_target By_key.t
  ; blocks : Data.block_record By_key.t
  ; pages : Graph.page By_key.t
  ; dirty : Keys.t
  ; pending : read Index.t
  ; resolved : Keys.t
  ; loading_changes : unit Index.t
  ; changes_overflow : bool
  }

type config = unit
type init_error = |
type transition =
  { next : t
  ; effects : output_instruction list
  }

let fresh epoch =
  { epoch
  ; next_read = 0L
  ; initialized = false
  ; favorites_page = None
  ; dependencies = Index.empty
  ; members = Keys.empty
  ; targets = By_key.empty
  ; blocks = By_key.empty
  ; pages = By_key.empty
  ; dirty = Keys.empty
  ; pending = Index.empty
  ; resolved = Keys.empty
  ; loading_changes = Index.empty
  ; changes_overflow = false
  }
;;

let initial () = Ok (fresh 0L)
let transition next effects = { next; effects }
let observed snapshot transition =
  { transition with effects = transition.effects @ [ Observe_reference snapshot ] }
;;
let unchanged t = transition t []
let invalidated = Respond Favorites_invalidated
let reject message = Respond (Rejected (Projection_rejection message))
let key = Graph.Uuid.to_string
let membership_key uuid = "memberships:" ^ key uuid

let pending_read t id = By_key.find_opt id t.pending.entries

(* Retries can have identical query parameters within one epoch. *)
let same_slot_read left right =
  match left, right with
  | Favorite_dependency left, Favorite_dependency right ->
    left.epoch = right.epoch && left.sequence = right.sequence
  | Favorite_memberships left, Favorite_memberships right ->
    left.epoch = right.epoch && left.sequence = right.sequence
  | _ -> false
;;

let owns_slot t id read = Option.exists (same_slot_read read) (pending_read t id)

let current t = function
  | Favorite_dependency { epoch; uuid; _ } as read ->
    epoch = t.epoch && owns_slot t (key uuid) read
  | Favorite_memberships { epoch; page; _ } as read ->
    epoch = t.epoch && owns_slot t (membership_key page) read
  | List_favorites _ | Favorite_page_candidate _ -> true
;;

let is_page_target t id =
  match By_key.find_opt id t.targets with
  | Some (Data.V2_favorite_page _) -> true
  | _ -> false
;;

let operation_name = function
  | List_favorites _ -> "listFavorites"
  | Favorite_dependency _ -> "readFavoriteDependency"
  | Favorite_page_candidate _ -> "findFavoritePage"
  | Favorite_memberships _ -> "readFavoriteMemberships"
;;

let accepts_list = function List_favorites _ -> true | _ -> false
let accepts_memberships = function Favorite_memberships _ -> true | _ -> false

let accepts_page t = function
  | Favorite_dependency { epoch; page; uuid; _ } ->
    epoch <> t.epoch || Keys.mem (key uuid) t.dirty || page
  | Favorite_page_candidate _ -> true
  | _ -> false
;;

let accepts_block t = function
  | Favorite_dependency { epoch; page; uuid; _ } ->
    epoch <> t.epoch || Keys.mem (key uuid) t.dirty || not page
  | _ -> false
;;

let maximum_reference_targets = 4096
let register_dependency t uuid =
  let id = key uuid in
  if Index.mem id t.dependencies
  then Ok t
  else if t.dependencies.size >= maximum_reference_targets
  then Error "Favorite dependencies exceed the bounded read limit."
  else Ok { t with dependencies = Index.add id () t.dependencies }
;;

let read demand maximum_items operation query =
  Read { demand; maximum_items; operation; query }
;;

let dependency_read ?(refresh = false) t ~page ~seen uuid =
  match register_dependency t uuid with
  | Error message -> Error (t, message)
  | Ok t ->
    let id = key uuid in
    if Index.mem id t.pending
    then Ok ((if refresh then { t with dirty = Keys.add id t.dirty } else t), None)
    else if not refresh && Keys.mem id t.resolved
    then Ok (t, None)
    else if t.pending.size >= maximum_reference_targets
    then Error (t, "Favorite pending reads exceed the bounded read limit.")
    else
      let operation =
        Favorite_dependency { epoch = t.epoch; sequence = t.next_read; uuid; seen; page }
      in
      let instruction =
        if page
        then read Background 1 operation (Worker.Page { uuid; revision = None })
        else read Background 1 operation (Worker.Outline_block { uuid; revision = None })
      in
      let t =
        { t with next_read = Int64.succ t.next_read; pending = Index.add id operation t.pending }
      in
      Ok (t, Some instruction)
;;

let memberships_read t ~page ~consumed ~seen ~after =
  let operation =
    Favorite_memberships { epoch = t.epoch; sequence = t.next_read; page; consumed; seen; after }
  in
  let t =
    { t with
      next_read = Int64.succ t.next_read
    ; pending = Index.add (membership_key page) operation t.pending
    }
  in
  t, read Background 200 operation (Worker.Child_members { parent = page; revision = None; after })
;;

let release_slot t id =
  { t with pending = Index.remove id t.pending; dirty = Keys.remove id t.dirty }
;;

let clear_loading_changes t =
  { t with loading_changes = Index.empty; changes_overflow = false }
;;

let complete t id effects =
  let t = release_slot t id in
  let t = { t with resolved = Keys.add id t.resolved } in
  if t.pending.size = 0
  then
    let effects = if t.changes_overflow then invalidated :: effects else effects in
    transition (clear_loading_changes t) effects
  else transition t effects
;;

let abandon_slot t id read =
  if not (owns_slot t id read)
  then unchanged t
  else
    let t = release_slot t id in
    unchanged (if t.pending.size = 0 then clear_loading_changes t else t)
;;

let recheck_dirty t ~uuid ~seen ~page =
  let id = key uuid in
  let t = release_slot t id in
  (* Retire the slot holding the old snapshot before reserving its replacement. *)
  match dependency_read ~refresh:true t ~page ~seen uuid with
  | Ok (t, instruction) -> transition t (Option.to_list instruction)
  | Error (t, message) -> complete t id [ reject message ]
;;

let favorite_scope t uuid = Option.exists (Graph.Uuid.equal uuid) t.favorites_page
let membership t uuid = Keys.mem (key uuid) t.members
let dependent t uuid = Index.mem (key uuid) t.dependencies

let changes t ~blocks ~pages ~structures =
  let changed =
    List.exists (membership t) blocks
    || List.exists (favorite_scope t) pages
    || List.exists
         (function
           | Data.V2_children_interest parent | Data.V2_page_tree_interest parent ->
             favorite_scope t parent
           | Data.V2_journal_index_interest -> false)
         structures
  in
  let rec recheck t reversed ~page = function
    | [] -> Ok (t, reversed)
    | uuid :: rest when dependent t uuid && not (membership t uuid) && not (favorite_scope t uuid) ->
      (match dependency_read ~refresh:true t ~page ~seen:[] uuid with
       | Ok (t, Some instruction) -> recheck t (instruction :: reversed) ~page rest
       | Ok (t, None) -> recheck t reversed ~page rest
       | Error (t, message) -> Error (t, reversed, message))
    | _ :: rest -> recheck t reversed ~page rest
  in
  let rechecks =
    match recheck t [] ~page:false blocks with
    | Ok (t, reversed) -> recheck t reversed ~page:true pages
    | Error _ as failure -> failure
  in
  let t, reversed, failure =
    match rechecks with
    | Ok (t, reversed) -> t, reversed, []
    | Error (t, reversed, message) -> t, reversed, [ reject message ]
  in
  let t =
    if t.pending.size = 0
    then t
    else
      let remember t uuid =
        if t.loading_changes.size < maximum_reference_targets
        then { t with loading_changes = Index.add (key uuid) () t.loading_changes }
        else { t with changes_overflow = true }
      in
      List.fold_left remember (List.fold_left remember t blocks) pages
  in
  let candidates =
    if t.initialized && Option.is_none t.favorites_page
    then List.map
        (fun uuid ->
           read Background 1 (Favorite_page_candidate uuid) (Worker.Page { uuid; revision = None }))
        pages
    else []
  in
  transition t
    (List.rev_append reversed (candidates @ failure @ (if changed then [ invalidated ] else [])))
;;

let target_point = function
  | Data.V2_favorite_page { uuid; _ } -> uuid, true
  | Data.V2_favorite_block { uuid; _ } -> uuid, false
;;

let receive_list t (request : Journal_graph_request.favorites_request) (result : Worker.favorites) =
  let first = Option.is_none request.cursor in
  let t = if first then fresh (Int64.succ t.epoch) else t in
  let t = { t with initialized = true; favorites_page = result.favorites_page } in
  let register t uuid = match register_dependency t uuid with
    | Ok t -> Ok t
    | Error message -> Error (t, message)
  in
  (* Admit all dependency keys before reserving any read for the page. *)
  let rec register_items t = function
    | [] -> Ok t
    | (item : Data.favorite_item) :: rest ->
      let uuid, _ = target_point item.target in
      Result.bind (register t item.membership_uuid) (fun t ->
        Result.bind (register t uuid) (fun t -> register_items t rest))
  in
  let fail t message = transition t [ Respond (Favorites_failed (request, false, message)) ] in
  let registered_page = match result.favorites_page with None -> Ok t | Some uuid -> register t uuid in
  match Result.bind registered_page (fun t -> register_items t result.items) with
  | Error (t, message) -> fail t message
  | Ok registered ->
    let rec plan_items t reversed = function
      | [] -> Ok (t, reversed)
      | (item : Data.favorite_item) :: rest ->
        let uuid, page = target_point item.target in
        let t =
          { t with
            members = Keys.add (key item.membership_uuid) t.members
          ; targets = By_key.add (key uuid) item.target t.targets
          }
        in
        (match dependency_read t ~page ~seen:[] uuid with
         | Ok (t, Some instruction) -> plan_items t (instruction :: reversed) rest
         | Ok (t, None) -> plan_items t reversed rest
         | Error (_, message) -> Error message)
    in
    (match plan_items registered [] result.items with
     | Error message -> fail registered message
     | Ok (t, reversed) ->
       let t, reversed =
         match first, result.favorites_page with
         | true, Some page ->
           let t, instruction = memberships_read t ~page ~consumed:0 ~seen:[] ~after:None in
           t, instruction :: reversed
         | _ -> t, reversed
       in
       transition t (List.rev_append reversed [ Respond (Favorites_loaded (request, result)) ]))
;;

let receive_page t operation (lookup : Data.page_lookup) =
  match operation, lookup with
  | Favorite_dependency { uuid; seen; page; _ }, _ when Keys.mem (key uuid) t.dirty ->
    recheck_dirty t ~uuid ~seen ~page
  | Favorite_dependency { uuid; page = true; _ }, Data.V2_present_page { page; _ } ->
    let id = key uuid in
    let changed =
      match By_key.find_opt id t.pages with
      | Some before ->
        before.recycled <> page.recycled || (By_key.mem id t.targets && before.title <> page.title)
      | None ->
        page.recycled
        || (match By_key.find_opt id t.targets with
            | Some (Data.V2_favorite_page target) -> target.title <> page.title
            | _ -> false)
    in
    let completed = complete { t with pages = By_key.add id page t.pages } id
      (if changed then [ invalidated ] else []) in
    { completed with effects = Remember_page page :: completed.effects }
    |> observed (Page_snapshot lookup)
  | Favorite_dependency { uuid; page = true; _ }, Data.V2_missing_page _ ->
    complete t (key uuid) [ invalidated ] |> observed (Page_snapshot lookup)
  | Favorite_page_candidate _, _ ->
    let effects = match lookup with
      | Data.V2_present_page { page; _ }
        when String.equal page.name "$$$favorites" && not page.recycled -> [ invalidated ]
      | _ -> [] in
    transition t effects |> observed (Page_snapshot lookup)
  | _ -> unchanged t
;;

let favorite_deleted (block : Graph.block) =
  List.to_seq block.properties
  |> Seq.filter (fun (property : Graph.property_summary) ->
    String.equal property.ident "logseq.property/deleted-at")
;;

let favorite_block_changed t id (before : Data.block_record) (after : Data.block_record) =
  before.block.parent <> after.block.parent
  || before.block.page <> after.block.page
  || not (Seq.equal ( = ) (favorite_deleted before.block) (favorite_deleted after.block))
  || (By_key.mem id t.targets
      && (before.block.title <> after.block.title || before.task_status <> after.task_status))
;;

let receive_block t operation (lookup : Data.block_lookup) =
  match operation, lookup with
  | Favorite_dependency { uuid; seen; page; _ }, _ when Keys.mem (key uuid) t.dirty ->
    recheck_dirty t ~uuid ~seen ~page
  | Favorite_dependency { uuid; seen; page = false; _ }, Data.V2_present_block { value; _ } ->
    let id = key uuid in
    let parent = value.block.parent in
    if not (Graph.Uuid.equal value.block.uuid uuid)
       || List.length seen >= 256 || List.mem id seen || List.mem (key parent) (id :: seen)
    then complete t id [ reject "Favorite ancestry is cyclic or exceeds the read limit." ]
    else
      let changed =
        match By_key.find_opt id t.blocks with
        | Some before -> favorite_block_changed t id before value
        | None ->
          not (Seq.is_empty (favorite_deleted value.block))
          || (match By_key.find_opt id t.targets with
              | Some (Data.V2_favorite_block target) ->
                target.title <> value.block.title || target.task_status <> value.task_status
              | _ -> false)
      in
      let t = { t with blocks = By_key.add id value t.blocks } in
      (match dependency_read t ~page:(Graph.Uuid.equal parent value.block.page) ~seen:(id :: seen) parent with
       | Ok (t, instruction) ->
         complete t id (Option.to_list instruction @ if changed then [ invalidated ] else [])
       | Error (t, message) -> complete t id [ reject message ])
      |> observed (Block_snapshot lookup)
  | Favorite_dependency { uuid; page = false; _ }, Data.V2_missing_block _ ->
    complete t (key uuid) [ invalidated ] |> observed (Block_snapshot lookup)
  | _ -> unchanged t
;;

let receive_memberships t operation items next =
  match operation with
  | Favorite_memberships { page; consumed; seen; _ } ->
    let id = membership_key page in
    let count = List.length items in
    if count > 200 || consumed + count > 10_000
    then complete t id [ reject "Favorite memberships exceed the bounded read limit." ]
    else
      let rec register_members t changed = function
        | [] -> Ok (t, changed)
        | (item : Data.child_member) :: rest ->
          let uuid = item.value.block.uuid in
          (match register_dependency t uuid with
           | Error message -> Error (t, message)
           | Ok t ->
             let member = key uuid in
             register_members { t with members = Keys.add member t.members }
               (changed || Index.mem member t.loading_changes) rest)
      in
      (match register_members t false items with
       | Error (t, message) -> complete t id [ reject message ]
       | Ok (t, changed) ->
         let effects = if changed then [ invalidated ] else [] in
         let observe_rows result =
           if items = [] then result else observed (Membership_rows items) result in
         (match next with
          | None -> complete t id effects |> observe_rows
          | Some cursor ->
            if List.mem cursor seen || List.length seen >= 128 || consumed + count >= 10_000
            then complete t id [ reject "Favorite membership cursor exceeds the bounded read limit." ]
            else
              let t, instruction = memberships_read t ~page ~consumed:(consumed + count)
                ~seen:(cursor :: seen) ~after:(Some cursor) in
              transition t (instruction :: effects) |> observe_rows))
  | _ -> unchanged t
;;

let fail t operation ~request_id ~code ~message ~error =
  let operation_name = operation_name operation in
  let rejected = Respond (Rejected (Worker_rejection { operation = operation_name; request_id; error })) in
  match operation with
  | List_favorites request ->
    transition t
      [ Respond (Favorites_failed (request, code = Error.Stale_read_cursor, message))
      ; Respond (Diagnostic { operation = operation_name; request_id; error })
      ]
  | Favorite_dependency { uuid; _ } -> complete t (key uuid) [ rejected ]
  | Favorite_memberships { page; _ } -> complete t (membership_key page) [ rejected ]
  | Favorite_page_candidate _ -> transition t [ rejected ]
;;

let step t = function
  | Reset -> unchanged (fresh (Int64.succ t.epoch))
  | Abandoned (Favorite_dependency { uuid; _ } as read) -> abandon_slot t (key uuid) read
  | Abandoned (Favorite_memberships { page; _ } as read) -> abandon_slot t (membership_key page) read
  | Abandoned _ -> unchanged t
  | Load request ->
    transition t [ read Foreground request.limit (List_favorites request) (Worker.Favorites request.cursor) ]
  | Changes { blocks; pages; structures } -> changes t ~blocks ~pages ~structures
  | List_completed (List_favorites request, result) -> receive_list t request result
  | Page_completed (read, lookup) when current t read -> receive_page t read lookup
  | Block_completed (read, lookup) when current t read -> receive_block t read lookup
  | Memberships_completed (read, items, next) when current t read -> receive_memberships t read items next
  | Read_failed { read; request_id; code; message; error } when current t read ->
    fail t read ~request_id ~code ~message ~error
  | List_completed _ | Page_completed _ | Block_completed _ | Memberships_completed _ | Read_failed _ ->
    unchanged t
;;

let show_input_event = function
  | Reset -> "Reset"
  | Abandoned _ -> "Abandoned"
  | Load _ -> "Load"
  | Changes _ -> "Changes"
  | List_completed _ -> "List_completed"
  | Page_completed _ -> "Page_completed"
  | Block_completed _ -> "Block_completed"
  | Memberships_completed _ -> "Memberships_completed"
  | Read_failed _ -> "Read_failed"
;;

let show t =
  Printf.sprintf "Favorites(epoch=%Ld, initialized=%b, dependencies=%d, pending=%d)"
    t.epoch t.initialized t.dependencies.size t.pending.size
;;

module Test = struct
  type nonrec t = t
  type nonrec input_event = input_event
  type nonrec output_instruction = output_instruction
  type nonrec transition = transition = { next : t; effects : output_instruction list }
  type nonrec config = config
  type nonrec init_error = init_error

  let initial = initial
  let step = step
  let show = show
  let show_input_event = show_input_event

  let precond _ = function
    | Reset | Load _ | Changes _ | Abandoned _ -> true
    | List_completed (read, _) -> accepts_list read
    | Page_completed ((Favorite_dependency { page = true; _ } | Favorite_page_candidate _), _)
    | Block_completed (Favorite_dependency { page = false; _ }, _)
    | Memberships_completed (Favorite_memberships _, _, _)
    | Read_failed _ -> true
    | Page_completed _ | Block_completed _ | Memberships_completed _ -> false
  ;;

  let postcond t event { next; effects } =
    let stable = next == t && effects = [] in
    let finished id = next.epoch = t.epoch && Option.is_none (pending_read next id)
      && Keys.mem id next.resolved && not (Keys.mem id next.dirty) in
    let released id read =
      match pending_read t id with
      | Some active when same_slot_read active read ->
        effects = [] && next.epoch = t.epoch && next.resolved == t.resolved
        && next.dependencies == t.dependencies && next.pending.size = t.pending.size - 1
        && next.next_read = t.next_read
        && not (Keys.mem id next.dirty)
        && By_key.equal same_slot_read next.pending.entries (By_key.remove id t.pending.entries)
      | _ -> stable
    in
    let has_invalidation = List.exists (function Respond Favorites_invalidated -> true | _ -> false) effects in
    let retry uuid page seen =
      let id = key uuid in
      let matches operation query_uuid =
        Graph.Uuid.equal uuid query_uuid
        && next.epoch = t.epoch
        && not (Keys.mem id next.dirty)
        && next.pending.size = t.pending.size
        && next.pages == t.pages && next.blocks == t.blocks
        && (match pending_read next id, operation with
            | Some active, Favorite_dependency retry ->
              same_slot_read active operation && not (owns_slot t id operation)
              && retry.epoch = t.epoch && retry.page = page
              && retry.seen = seen && Graph.Uuid.equal retry.uuid uuid
            | _ -> false)
      in
      match effects with
      | [ Read { demand = Background; maximum_items = 1; operation;
                 query = Worker.Page { uuid; revision = None } } ] when page ->
        matches operation uuid
      | [ Read { demand = Background; maximum_items = 1; operation;
                 query = Worker.Outline_block { uuid; revision = None } } ] when not page ->
        matches operation uuid
      | _ -> false
    in
    let last = List.nth_opt (List.rev effects) 0 in
    let publishes snapshot = last = Some (Observe_reference snapshot) in
    let has_snapshot = List.exists (function Observe_reference _ -> true | _ -> false) effects in
    match event with
    | Abandoned (Favorite_dependency { uuid; _ } as read) -> released (key uuid) read
    | Abandoned (Favorite_memberships { page; _ } as read) -> released (membership_key page) read
    | Abandoned _ -> stable
    | Reset ->
      next.epoch = Int64.succ t.epoch && not next.initialized && next.favorites_page = None
      && next.dependencies.size = 0 && next.pending.size = 0 && next.loading_changes.size = 0
      && Keys.is_empty next.members && Keys.is_empty next.dirty && Keys.is_empty next.resolved
      && By_key.is_empty next.targets && By_key.is_empty next.pages && By_key.is_empty next.blocks
      && not next.changes_overflow && effects = []
    | Load request ->
      next == t &&
        (match effects with
         | [ Read { demand = Foreground; maximum_items; operation = List_favorites actual;
                    query = Worker.Favorites cursor } ] ->
           request == actual && request.limit = maximum_items && cursor == request.cursor
         | _ -> false)
    | Changes { blocks; pages; structures } ->
      let observed_change =
        List.exists (membership t) blocks || List.exists (favorite_scope t) pages
        || List.exists (function
             | Data.V2_children_interest id | Data.V2_page_tree_interest id -> favorite_scope t id
             | Data.V2_journal_index_interest -> false) structures
      in
      next.epoch = t.epoch && next.targets == t.targets && next.members == t.members
      && next.pages == t.pages && next.blocks == t.blocks
      && observed_change = has_invalidation
      && List.for_all (function
           | Read { demand = Background; operation; _ } -> current next operation
           | Respond (Favorites_invalidated | Rejected (Projection_rejection _)) -> true
           | _ -> false) effects
    | List_completed (List_favorites request, result) ->
      next.epoch = (if request.cursor = None then Int64.succ t.epoch else t.epoch)
      && next.initialized && next.favorites_page = result.favorites_page
      && (match last with
          | Some (Respond (Favorites_loaded (actual, loaded))) ->
            actual == request && loaded == result
            && List.for_all (fun (item : Data.favorite_item) ->
                 Keys.mem (key item.membership_uuid) next.members
                 && Index.mem (key (fst (target_point item.target))) next.dependencies) result.items
          | Some (Respond (Favorites_failed (actual, false, _))) ->
            actual == request && List.length effects = 1
          | _ -> false)
    | Page_completed (read, _) | Block_completed (read, _)
    | Memberships_completed (read, _, _) | Read_failed { read; _ }
      when not (current t read) -> stable
    | Page_completed (Favorite_dependency { uuid; seen; page; _ }, _)
    | Block_completed (Favorite_dependency { uuid; seen; page; _ }, _)
      when Keys.mem (key uuid) t.dirty -> retry uuid page seen
    | Page_completed (Favorite_dependency { uuid; _ }, (Data.V2_present_page { page; _ } as lookup)) ->
      finished (key uuid) && By_key.find_opt (key uuid) next.pages = Some page
      && publishes (Page_snapshot lookup)
      && (match effects with Remember_page remembered :: _ -> remembered == page | _ -> false)
    | Page_completed (Favorite_dependency { uuid; _ }, (Data.V2_missing_page _ as lookup)) ->
      finished (key uuid) && has_invalidation && publishes (Page_snapshot lookup)
    | Block_completed (Favorite_dependency { uuid; _ }, (Data.V2_missing_block _ as lookup)) ->
      finished (key uuid) && has_invalidation && publishes (Block_snapshot lookup)
    | Page_completed (Favorite_page_candidate _, lookup) ->
      next == t && publishes (Page_snapshot lookup) && (match lookup with
        | Data.V2_present_page { page; _ } when page.name = "$$$favorites" && not page.recycled ->
          has_invalidation
        | _ -> not has_invalidation)
    | Block_completed (Favorite_dependency { uuid; seen; _ }, (Data.V2_present_block { value; _ } as lookup)) ->
      let id = key uuid in
      let accepted =
        Graph.Uuid.equal value.block.uuid uuid
        && List.length seen < 256 && not (List.mem id seen)
        && not (List.mem (key value.block.parent) (id :: seen)) in
      finished (key uuid)
      && (if accepted
          then By_key.find_opt id next.blocks = Some value && publishes (Block_snapshot lookup)
          else not has_snapshot)
      && List.for_all (function
           | Read { demand = Background; operation = Favorite_dependency point; _ } ->
             not (Graph.Uuid.equal uuid point.uuid)
           | Respond (Favorites_invalidated | Rejected (Projection_rejection _)) -> true
           | Observe_reference (Block_snapshot actual) -> actual = lookup
           | _ -> false) effects
    | Memberships_completed (Favorite_memberships { page; _ }, items, cursor) ->
      let rows_published = if items = [] then not has_snapshot else publishes (Membership_rows items) in
      (match cursor, effects with
       | Some expected, Read { demand = Background; maximum_items = 200;
                               query = Worker.Child_members { parent; after = Some actual; _ };
                               operation; _ } :: _ ->
         expected == actual && Graph.Uuid.equal parent page
         && owns_slot next (membership_key page) operation && rows_published
       | _ ->
         let rejected = List.exists (function Respond (Rejected _) -> true | _ -> false) effects in
         finished (membership_key page) && (if rejected then not has_snapshot else rows_published))
    | Read_failed { read; request_id; code; message; error } ->
      (match read, List.rev effects with
       | List_favorites request,
         [ Respond (Diagnostic diagnostic); Respond (Favorites_failed (actual, stale, actual_message)) ] ->
         next == t && request == actual && stale = (code = Error.Stale_read_cursor)
         && message = actual_message && diagnostic.request_id = request_id && diagnostic.error == error
       | _, Respond (Rejected (Worker_rejection rejected)) :: _ ->
         rejected.request_id = request_id && rejected.error == error
         && rejected.operation = operation_name read
         && (match read with
             | Favorite_dependency { uuid; _ } -> finished (key uuid)
             | Favorite_memberships { page; _ } -> finished (membership_key page)
             | Favorite_page_candidate _ -> next == t && List.length effects = 1
             | _ -> false)
       | _ -> false)
    | List_completed _ | Page_completed _ | Block_completed _ | Memberships_completed _ -> stable
  ;;

  let arb_input_event t =
    let load = Load { graph_generation = 1; request_generation = t.epoch; limit = 50; cursor = None } in
    let events =
      By_key.fold
        (fun _ operation events ->
           match operation with
           | Favorite_dependency { uuid; page = true; _ } ->
             Page_completed (operation, Data.V2_missing_page { uuid; revision = "synthetic" })
             :: Changes { blocks = []; pages = [ uuid ]; structures = [] }
             :: Abandoned operation :: events
           | Favorite_dependency { uuid; page = false; _ } ->
             Block_completed (operation, Data.V2_missing_block { uuid; revision = "synthetic" })
             :: Changes { blocks = [ uuid ]; pages = []; structures = [] }
             :: Abandoned operation :: events
           | Favorite_memberships { page; _ } ->
             Memberships_completed (operation, [], None)
             :: Changes { blocks = []; pages = []; structures = [ Data.V2_children_interest page ] }
             :: Abandoned operation :: events
           | List_favorites _ | Favorite_page_candidate _ -> events)
        t.pending.entries [ Reset; load ]
    in
    QCheck.oneof_list ~print:show_input_event events
  ;;
end
