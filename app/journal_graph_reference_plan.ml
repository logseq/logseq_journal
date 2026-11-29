module Graph = Logseq_db_types.Graph_types
module By_id = Map.Make (String)

type lookup = Page_lookup | Outline_lookup
type read = { block_id : string; depth : int; lookup : lookup }
type source =
  | Block of Graph.block
  | Missing_outline of Graph.Uuid.t
  | Page of { page : Graph.page; detail_owner : bool }
  | Missing_page of Graph.Uuid.t
type known = { id : string; text : string option; page_kind : bool }
type change =
  | Block_changed of { id : string; journal_block_known : bool }
  | Page_changed of { id : string; detail_page_owned : bool }
type label = { text : string; references : string list }
type page_result = Page_title of label | Page_recycled | Page_missing

type observation =
  | Block_source of string * label
  | Outline_absent of string
  | Page_source of { id : string; label : label option; detail_owner : bool }
  | Page_absent of string

type fragment =
  { observations : observation Rrbvec.t
  ; changes : (string * label option * bool) Rrbvec.t
  ; property_references : string list Rrbvec.t
  ; property_pages : (string * label option option) Rrbvec.t
  }

type input_event =
  | Fragment of { source_epoch : int64; fragment : fragment }
  | Creators of { ids : Graph.Uuid.t Rrbvec.t }
  | Refresh_creators of { source_epoch : int64; ids : Graph.Uuid.t Rrbvec.t }
  | Fence of { id : string; source_epoch : int64 }
  | Changed of { source_epoch : int64; change : change }
  | Page_completed of { source_epoch : int64; read : read; result : page_result }
  | Outline_completed of { source_epoch : int64; read : read; label : label option }
  | Read_failed of { source_epoch : int64; read : read }
  | Shared_read_failed of { source_epoch : int64; block_id : string }
  | Abandoned of { source_epoch : int64; read : read }
  | Reset

type output_instruction =
  | Track_target of string
  | Read of { source_epoch : int64 option; uuid : Graph.Uuid.t; read : read }
  | Publish of (string * string option) Rrbvec.t

type 'a index = { entries : 'a By_id.t; size : int }

let empty_index = { entries = By_id.empty; size = 0 }
let find id index = By_id.find_opt id index.entries
let contains id index = By_id.mem id index.entries
let put id value index =
  { entries = By_id.add id value index.entries
  ; size = if contains id index then index.size else index.size + 1
  }
;;

type reference_source = Source_text of label | Source_missing | Source_retryable
type pending = { read : read; explicit_epoch : int64 option; dirty : bool }
type t =
  { sources : (int64 * reference_source) index
  ; pages : unit index
  ; depths : int index
  ; pending : pending By_id.t
  }

type transition = { next : t; effects : output_instruction list }
type config = unit
type init_error = |

let empty_state =
  { sources = empty_index; pages = empty_index; depths = empty_index; pending = By_id.empty }
;;

let initial () = Ok empty_state
let tracks state id = contains id state.depths

let maximum_reference_targets = 4096
let maximum_reference_sources = 8192

let block_source ~localtime (block : Graph.block) =
  if String.trim block.title <> ""
  then block.title
  else
    List.find_map
      (fun (p : Graph.property_summary) ->
         if p.ident = "logseq.property/value"
         then (
           match
             Journal_model.property_sources
               ~localtime
               [ { p with schema = { p.schema with hidden = false } } ]
           with
           | (_, source) :: _ -> Some source
           | [] -> None)
         else None)
      block.properties
    |> Option.value ~default:block.title
;;

let capture_label ?(terminal = false) text =
  let references = if terminal then [] else Journal_model.reference_ids text in
  { text; references }
;;

let capture_block_label ?terminal ~localtime block = capture_label ?terminal (block_source ~localtime block)

let page_source (page : Graph.page) = if page.recycled then None else Some (capture_label page.title)

let capture_fragment ~localtime ~known_page ~sources ~changes ~property_blocks =
  let observations =
    Rrbvec.map
      (function
        | Block block ->
          Block_source (Graph.Uuid.to_string block.uuid, capture_block_label ~localtime block)
        | Missing_outline uuid -> Outline_absent (Graph.Uuid.to_string uuid)
        | Page { page; detail_owner } ->
          Page_source { id = Graph.Uuid.to_string page.uuid; label = page_source page; detail_owner }
        | Missing_page uuid -> Page_absent (Graph.Uuid.to_string uuid))
      sources
  in
  let changes =
    Rrbvec.map (fun { id; text; page_kind } -> id, Option.map capture_label text, page_kind) changes
  in
  let seen_pages = Hashtbl.create 16 in
  let property_references, property_pages =
    Seq.fold_left
      (fun (references, pages) (block : Graph.block) ->
         let pages =
           List.fold_left
             (fun pages (property : Graph.property_summary) ->
                if property.schema.hidden
                   || property.ident = "block/tags"
                   || property.ident = "logseq.property/status"
                then pages
                else
                  List.fold_left
                    (fun pages -> function
                       | Graph.Page_value uuid | Class_value uuid ->
                         let id = Graph.Uuid.to_string uuid in
                         if Hashtbl.mem seen_pages id
                         then pages
                         else (
                           Hashtbl.add seen_pages id ();
                           Rrbvec.push_back pages (id, Option.map page_source (known_page id)))
                       | _ -> pages)
                    pages property.values)
             pages block.properties
         in
         let references =
           List.fold_left
             (fun references (_, text) -> Rrbvec.push_back references (Journal_model.reference_ids text))
             references
             (Journal_model.property_sources ~localtime block.properties)
         in
         references, pages)
      (Rrbvec.empty, Rrbvec.empty) property_blocks
  in
  { observations; changes; property_references; property_pages }
;;

type plan =
  { state : t
  ; reversed : output_instruction list
  ; updates : (string * string option) Rrbvec.t
  }

let plan state = { state; reversed = []; updates = Rrbvec.empty }
let finish { state; reversed; updates } =
  let publish = if Rrbvec.is_empty updates then [] else [ Publish updates ] in
  { next = state; effects = List.rev_append reversed publish }
;;

let update plan id text = { plan with updates = Rrbvec.push_back plan.updates (id, text) }

let issue ?(lookup = Page_lookup) ?source_epoch plan block_id depth =
  if By_id.mem block_id plan.state.pending
  then plan
  else (
    let uuid = Graph.Uuid.of_string block_id |> Result.get_ok in
    let read = { block_id; depth; lookup } in
    { plan with
      state =
        { plan.state with
          pending = By_id.add block_id { read; explicit_epoch = source_epoch; dirty = false } plan.state.pending
        }
    ; reversed = Read { source_epoch; uuid; read } :: plan.reversed
    })
;;

let put_source state id epoch source = { state with sources = put id (epoch, source) state.sources }
let clear_pending state id = { state with pending = By_id.remove id state.pending }
let mark_dirty state id =
  { state with pending = By_id.update id (Option.map (fun pending -> { pending with dirty = true })) state.pending }
;;

let dirty state id = Option.exists (fun pending -> pending.dirty) (By_id.find_opt id state.pending)
let fence state ~source_epoch id =
  if contains id state.sources || tracks state id
  then put_source state id source_epoch Source_retryable
  else state
;;

let invalidate state ~source_epoch id =
  let state = fence state ~source_epoch id in
  match find id state.depths with
  | None -> plan state
  | Some depth ->
    if By_id.mem id state.pending then plan (mark_dirty state id)
    else issue (plan state) id depth
;;

let remember_page state id = { state with pages = put id () state.pages }
let remember_observed_page state id =
  if state.pages.size < maximum_reference_targets then remember_page state id else state
;;

let source_text = function
  | Source_text label -> Some label.text
  | Source_missing | Source_retryable -> None
;;

let install_sources ~missing_is_final ~source_epoch plan values =
  (* Install the whole fragment before discovery. Epochs describe request
     issuance, so even an unchanged title advances its fence. *)
  Seq.fold_left
    (fun (plan, installed) ((id, label) as value) ->
       let previous = find id plan.state.sources in
       let accept = match previous with
         | Some (epoch, _) -> Int64.compare source_epoch epoch >= 0
         | None -> tracks plan.state id || plan.state.sources.size < maximum_reference_sources
       in
       if accept
       then (
         let source = match label with
           | Some label -> Source_text label
           | None -> if missing_is_final then Source_missing else Source_retryable
         in
         let text = Option.map (fun label -> label.text) label in
         let plan = { plan with state = put_source plan.state id source_epoch source } in
         let changed = match previous with
           | None | Some (_, Source_retryable) -> true
           | Some (_, previous) -> source_text previous <> text
         in
         let plan = if changed && tracks plan.state id then update plan id text else plan in
         plan, Rrbvec.push_back installed value)
       else plan, installed)
    (plan, Rrbvec.empty) values
;;

let rec discover depth plan references =
  if depth < Journal_model.maximum_reference_depth
  then List.fold_left (discover_id depth) plan references
  else plan

and discover_id depth plan id =
  let next_depth = depth + 1 in
  let previous = find id plan.state.depths in
  let source = find id plan.state.sources in
  let needs_read = match source with
    | None | Some (_, Source_retryable) -> true
    | Some (_, (Source_text _ | Source_missing)) -> false
  in
  let should_discover = match previous with
    | Some depth ->
      next_depth < depth
      || (next_depth = depth && needs_read && not (By_id.mem id plan.state.pending))
    | None -> plan.state.depths.size < maximum_reference_targets
  in
  if should_discover
  then (
    let reversed = if Option.is_none previous then Track_target id :: plan.reversed else plan.reversed in
    let state = { plan.state with depths = put id next_depth plan.state.depths } in
    let plan = { plan with state; reversed } in
    match source with
    | Some (_, Source_text label) ->
      discover next_depth (update plan id (Some label.text)) label.references
    | Some (_, Source_missing) -> update plan id None
    | Some (_, Source_retryable) | None -> issue plan id next_depth)
  else plan
;;

let observe_sources ?(missing_is_final = false) ~source_epoch plan depth values =
  let plan, installed = install_sources ~missing_is_final ~source_epoch plan values in
  Rrbvec.fold_left
    (fun plan (_, label) ->
       match label with None -> plan | Some label -> discover depth plan label.references)
    plan installed
;;

let observe_fragment state ~source_epoch fragment =
  let state, values =
    Rrbvec.fold_left
      (fun (state, values) -> function
         | Block_source (id, text) -> state, Rrbvec.push_back values (id, Some text)
         | Outline_absent id when not (contains id state.pages) ->
           state, Rrbvec.push_back values (id, None)
         | Page_source { id; label; detail_owner } when contains id state.pages || detail_owner ->
           remember_observed_page state id, Rrbvec.push_back values (id, label)
         | Page_absent id when contains id state.pages -> state, Rrbvec.push_back values (id, None)
         | _ -> state, values)
      (state, Rrbvec.empty) fragment.observations
  in
  let state, values =
    Rrbvec.fold_left
      (fun (state, values) (id, label, page_kind) ->
         let state = if page_kind then remember_observed_page state id else state in
         state, Rrbvec.push_front values (id, label))
      (state, values) fragment.changes
  in
  let state, known_pages =
    Rrbvec.fold_left
      (fun (state, known_pages) (id, known_page) ->
         let is_page = contains id state.pages in
         if not is_page && state.pages.size >= maximum_reference_targets
         then state, known_pages
         else (
           let state =
             if is_page
             then state
             else (
               (* A generic block miss is not a page miss. Semantic metadata
                  refines the lookup kind and fences an older in-flight read. *)
               let state = remember_page state id in
               let state = match find id state.sources with
                 | Some (epoch, (Source_missing | Source_retryable)) ->
                   put_source state id (Int64.max epoch source_epoch) Source_retryable
                 | Some (_, Source_text _) | None -> state
               in
               mark_dirty state id)
           in
           let known_pages = match known_page with
             | Some text when not (contains id state.sources) -> Rrbvec.push_back known_pages (id, text)
             | _ -> known_pages
           in
           state, known_pages))
      (state, Rrbvec.empty) fragment.property_pages
  in
  let values = Seq.append (Rrbvec.to_seq values) (Rrbvec.to_seq known_pages) in
  let plan = observe_sources ~source_epoch (plan state) 0 values in
  Rrbvec.fold_left (discover 0) plan fragment.property_references
;;

let observe_creators state ids =
  (* Profile labels are terminal even when the text contains reference syntax. *)
  Rrbvec.fold_left
    (fun plan uuid -> discover_id (Journal_model.maximum_reference_depth - 1) plan (Graph.Uuid.to_string uuid))
    (plan state) ids
;;

let current state ~source_epoch block_id =
  match find block_id state.sources with
  | Some (epoch, _) -> Int64.compare source_epoch epoch >= 0
  | None -> true
;;

type settlement = Resolved of label option | Try_outline | Retryable

let settle state ~source_epoch { block_id; depth; _ } result =
  let restart = dirty state block_id in
  let state = clear_pending state block_id in
  let depth = match result with
    | Resolved _ -> find block_id state.depths |> Option.value ~default:depth
    | Try_outline | Retryable -> depth
  in
  if restart then issue (plan state) block_id depth
  else if not (current state ~source_epoch block_id) then plan state
  else (
    match result with
    | Resolved text ->
      observe_sources ~missing_is_final:true ~source_epoch (plan state) depth
        (Seq.return (block_id, text))
    | Try_outline ->
      (* The fallback remains part of the original snapshot observation. *)
      issue ~lookup:Outline_lookup ~source_epoch (plan state) block_id depth
    | Retryable ->
      update (plan (put_source state block_id source_epoch Source_retryable)) block_id None)
;;

let step state event =
  (match event with
   | Reset -> plan empty_state
   | Fragment { source_epoch; fragment } -> observe_fragment state ~source_epoch fragment
   | Creators { ids } -> observe_creators state ids
   | Refresh_creators { source_epoch; ids } ->
     let state =
       By_id.fold
         (fun id _ state -> mark_dirty (fence state ~source_epoch id) id)
         state.depths.entries state
     in
     observe_creators state ids
   | Fence { id; source_epoch } -> plan (fence state ~source_epoch id)
   | Changed { change; source_epoch } ->
     (match change with
      | Block_changed { id; journal_block_known = false } -> invalidate state ~source_epoch id
      | Page_changed { id; detail_page_owned = false } when tracks state id ->
        invalidate state ~source_epoch id
      | Block_changed { id; journal_block_known = true } -> plan (mark_dirty state id)
      | Page_changed { id; detail_page_owned = true } when tracks state id ->
        plan (mark_dirty state id)
      | Page_changed _ -> plan state)
   | Page_completed { source_epoch; read; result } ->
     (match result with
      | Page_missing -> settle state ~source_epoch read Try_outline
      | Page_title _ | Page_recycled ->
        (* Own reads intentionally bypass the shared observer's capacity gate. *)
        let state =
          if current state ~source_epoch read.block_id && not (dirty state read.block_id)
          then remember_page state read.block_id
          else state
        in
        let result = match result with Page_title text -> Resolved (Some text) | _ -> Retryable in
        settle state ~source_epoch read result)
   | Outline_completed { source_epoch; read; label } -> settle state ~source_epoch read (Resolved label)
   | Read_failed { source_epoch; read } -> settle state ~source_epoch read Retryable
   | Shared_read_failed { source_epoch; block_id } ->
     if tracks state block_id
     then observe_sources ~source_epoch (plan state) 0 (Seq.return (block_id, None))
     else plan state
   | Abandoned { source_epoch; read } ->
     let id = read.block_id in
     let state = clear_pending state id in
     plan (if current state ~source_epoch id then put_source state id source_epoch Source_retryable else state))
  |> finish
;;

let show_input_event = function
  | Fragment _ -> "fragment"
  | Creators _ -> "creators"
  | Refresh_creators _ -> "refresh creators"
  | Fence _ -> "fence"
  | Changed _ -> "changed"
  | Page_completed { result = Page_missing; _ } -> "page missing"
  | Page_completed { result = Page_recycled; _ } -> "page recycled"
  | Page_completed { result = Page_title _; _ } -> "page present"
  | Outline_completed { label = None; _ } -> "outline missing"
  | Outline_completed { label = Some _; _ } -> "outline present"
  | Read_failed _ -> "read failed"
  | Shared_read_failed _ -> "shared read failed"
  | Abandoned _ -> "abandoned"
  | Reset -> "reset"
;;

let show state =
  Printf.sprintf "reference plan (%d sources, %d pages, %d targets, %d pending)"
    state.sources.size state.pages.size state.depths.size (By_id.cardinal state.pending)
;;

module Test = struct
  type nonrec t = t
  type nonrec config = config
  type nonrec init_error = init_error
  type nonrec input_event = input_event
  type nonrec output_instruction = output_instruction
  type nonrec transition = transition = { next : t; effects : output_instruction list }

  let initial = initial
  let step = step
  let show = show
  let show_input_event = show_input_event

  let matches_pending state ~source_epoch read =
    match By_id.find_opt read.block_id state.pending with
    | None -> false
    | Some pending ->
      pending.read = read
      && Option.for_all (Int64.equal source_epoch) pending.explicit_epoch
  ;;

  let precond state = function
    | Page_completed { source_epoch; read; _ } ->
      read.lookup = Page_lookup && matches_pending state ~source_epoch read
    | Outline_completed { source_epoch; read; _ } ->
      read.lookup = Outline_lookup && matches_pending state ~source_epoch read
    | Read_failed { source_epoch; read } | Abandoned { source_epoch; read } ->
      matches_pending state ~source_epoch read
    | _ -> true
  ;;

  module Id_set = Set.Make (String)

  let ordered_instructions before after effects =
    let all_targets_registered tracked =
      after.depths.size = before.depths.size + Id_set.cardinal tracked
    in
    let rec check tracked requested = function
      | [] -> all_targets_registered tracked
      | Track_target id :: rest ->
        not (tracks before id || Id_set.mem id tracked)
        && tracks after id
        && check (Id_set.add id tracked) requested rest
      | Read { source_epoch; uuid; read } :: rest ->
        let id = read.block_id in
        Graph.Uuid.to_string uuid = id
        && (tracks before id || Id_set.mem id tracked)
        && not (Id_set.mem id requested)
        && (match By_id.find_opt id after.pending with
            | Some { read = pending_read; explicit_epoch; dirty = false } ->
              pending_read = read && explicit_epoch = source_epoch
            | _ -> false)
        && check tracked (Id_set.add id requested) rest
      | [ Publish updates ] ->
        all_targets_registered tracked
        && not (Rrbvec.is_empty updates)
        && Seq.for_all (fun (id, _) -> tracks after id) (Rrbvec.to_seq updates)
      | Publish _ :: _ -> false
    in
    check Id_set.empty Id_set.empty effects
  ;;

  let postcond before event { next; effects } =
    let source state id = find id state.sources in
    let newer_than epoch id =
      match source before id with Some (stored, _) -> stored > epoch | None -> false
    in
    let no_pending id = not (By_id.mem id next.pending) in
    let expect_source epoch id expected = source next id = Some (epoch, expected) in
    let only_read id lookup epoch =
      match effects with
      | [ Read { read; source_epoch; _ } ] ->
        read.block_id = id && read.lookup = lookup && source_epoch = epoch
      | _ -> false
    in
    let check_settlement epoch read check_current =
      let id = read.block_id in
      match By_id.find_opt id before.pending with
      | None -> false
      | Some { dirty = true; _ } ->
        only_read id Page_lookup None && source next id = source before id
      | Some _ when newer_than epoch id ->
        effects = [] && no_pending id && source next id = source before id
      | Some _ -> check_current id
    in
    let check_retryable epoch id =
      expect_source epoch id Source_retryable
      && no_pending id
      && match effects with
         | [ Publish updates ] -> Rrbvec.to_list updates = [ id, None ]
         | _ -> false
    in
    precond before event
    && (event = Reset || ordered_instructions before next effects)
    && match event with
       | Reset ->
         effects = [] && next.sources.size = 0 && next.pages.size = 0
         && next.depths.size = 0 && By_id.is_empty next.pending
       | Fence { id; source_epoch } ->
         effects = []
         && next.pending = before.pending
         && (if tracks before id || Option.is_some (source before id)
             then expect_source source_epoch id Source_retryable
             else source next id = None)
       | Page_completed { source_epoch; read; result = Page_missing } ->
         check_settlement source_epoch read (fun id ->
           only_read id Outline_lookup (Some source_epoch)
           && find id next.depths = find id before.depths
           && source next id = source before id)
       | Page_completed { source_epoch; read; result = Page_recycled }
       | Read_failed { source_epoch; read } ->
         check_settlement source_epoch read (check_retryable source_epoch)
       | Page_completed { source_epoch; read; result = Page_title text } ->
         check_settlement source_epoch read (fun id ->
           expect_source source_epoch id (Source_text text) && contains id next.pages && no_pending id)
       | Outline_completed { source_epoch; read; label } ->
         let expected = match label with Some label -> Source_text label | None -> Source_missing in
         check_settlement source_epoch read (fun id ->
           expect_source source_epoch id expected && no_pending id)
       | Abandoned { source_epoch; read } ->
         let id = read.block_id in
         effects = [] && no_pending id
         && (if newer_than source_epoch id then source next id = source before id
             else expect_source source_epoch id Source_retryable)
       | Shared_read_failed { source_epoch; block_id = id } ->
         if not (tracks before id) || newer_than source_epoch id
         then source next id = source before id && effects = []
         else expect_source source_epoch id Source_retryable && next.pending = before.pending
       | Creators _ | Refresh_creators _ ->
         List.for_all
           (function Read { read; _ } -> read.depth = Journal_model.maximum_reference_depth | _ -> true)
           effects
       | Fragment _ | Changed _ -> true
  ;;

  let sample_ids =
    List.init 6 (fun index ->
      Graph.Uuid.of_string (Printf.sprintf "37000000-0000-4000-8000-%012x" (index + 1))
      |> Result.get_ok)
  ;;

  let sample_label text = { text; references = [] }

  let arb_input_event state =
    let pending = By_id.bindings state.pending |> List.map snd in
    let choose_pending =
      if pending = [] then []
      else
        let completion =
          let open QCheck.Gen in
          let* { read; explicit_epoch; _ } = oneof_list pending in
          let* source_epoch =
            match explicit_epoch with Some epoch -> return epoch | None -> oneof_list [ 1L; 2L; 3L ]
          in
          let* linked = map Graph.Uuid.to_string (oneof_list sample_ids) in
          let label = { text = "[[" ^ linked ^ "]]"; references = [ linked ] } in
          let outcomes = match read.lookup with
            | Page_lookup ->
              List.map
                (fun result -> Page_completed { source_epoch; read; result })
                [ Page_missing; Page_title label; Page_recycled ]
            | Outline_lookup ->
              List.map
                (fun label -> Outline_completed { source_epoch; read; label })
                [ None; Some label ]
          in
          oneof_list (Read_failed { source_epoch; read } :: Abandoned { source_epoch; read } :: outcomes)
        in
        [ 6, completion ]
    in
    let open QCheck.Gen in
    let choose_observation =
      let* uuid = oneof_list sample_ids in
      let* source_epoch = oneof_list [ 1L; 2L; 3L ] in
      let id = Graph.Uuid.to_string uuid in
      let ids = Rrbvec.singleton uuid in
      let property_pages = Rrbvec.singleton (id, Some (Some (sample_label "Cached page"))) in
      let fragment = { observations = Rrbvec.empty; changes = Rrbvec.empty
                     ; property_references = Rrbvec.singleton [ id ]; property_pages = Rrbvec.empty }
      in
      oneof_list
        [ Creators { ids }
        ; Refresh_creators { source_epoch; ids }
        ; Fragment { source_epoch; fragment }
        ; Fragment { source_epoch; fragment = { fragment with property_pages } }
        ; Shared_read_failed { source_epoch; block_id = id }
        ]
    in
    let choose_change =
      match By_id.bindings state.depths.entries with
      | [] -> []
      | tracked ->
        let change =
          let* id, _ = oneof_list tracked in
          let* source_epoch = oneof_list [ 1L; 2L; 3L ] in
          let* owned = bool in
          oneof_list
            [ Fence { id; source_epoch }
            ; Changed { source_epoch; change = Block_changed { id; journal_block_known = owned } }
            ; Changed { source_epoch; change = Page_changed { id; detail_page_owned = owned } }
            ]
        in
        [ 3, change ]
    in
    QCheck.make ~print:show_input_event
      (oneof_weighted ([(1, return Reset); (5, choose_observation)] @ choose_pending @ choose_change))
  ;;
end
