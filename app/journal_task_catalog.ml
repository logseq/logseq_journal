module Graph = Logseq_db_types.Graph_types
module Worker = Journal_worker_coordination.Worker_api
module Ids = Map.Make (String)
module Seen = Set.Make (String)

type page_read = { epoch : int64; index : int }
type definition_read = { epoch : int64; ids : Graph.Uuid.t list }
type read = Catalog_page of page_read | Definitions of definition_read

type page_result =
  { property_uuid : Graph.Uuid.t option
  ; default_status : Graph.Uuid.t option
  ; items : Graph.task_status_definition list
  ; next : Graph.task_status_definition Worker.continuation option
  }

type snapshot =
  { items : Graph.task_status_definition Rrbvec.t
  ; default_status : Graph.Uuid.t option
  ; complete : bool
  }

type failure =
  { read : read
  ; request_id : Graph.Uuid.t
  ; error : Logseq_db_worker.Error.t
  ; message : string
  }

type input_event =
  | Reset
  | Resync
  | Graph_ready of int64
  | Reload of int64
  | Changes of { first_epoch : int64; ids : Graph.Uuid.t list }
  | Page_received of page_read * page_result
  | Definitions_received of
      { epoch : int64
      ; slots : (Graph.Uuid.t * Graph.task_status_definition option) list
      ; next_epoch : int64
      }
  | Failed of failure
  | Abandoned of read

type output_instruction =
  | Read_page of page_read * Graph.task_status_definition Worker.continuation option
  | Read_definitions of definition_read list
  | Publish of snapshot
  | Publish_failure of snapshot * failure

type config = { page_size : int; max_deletions : int }
type init_error = Invalid_limits

type scan =
  { page : page_read
  ; seen : Seen.t
  ; deletions : int64 Ids.t
  ; deletion_count : int
  }

type phase = Awaiting_graph | Loading of scan | Incomplete | Complete

type t =
  { config : config
  ; phase : phase
  ; definitions : (int64 * Graph.task_status_definition) Ids.t
  ; lookup_epochs : int64 Ids.t
  ; property_uuid : Graph.Uuid.t option
  ; default : (int64 * Graph.Uuid.t) option
  }

type transition = { next : t; effects : output_instruction list }

let limits ~page_size ~max_deletions = { page_size; max_deletions }

let empty_catalog config =
  { config
  ; phase = Awaiting_graph
  ; definitions = Ids.empty
  ; lookup_epochs = Ids.empty
  ; property_uuid = None
  ; default = None
  }

let initial config =
  if config.page_size <= 0 || config.max_deletions <= 0 then Error Invalid_limits
  else Ok (empty_catalog config)

let id = Graph.Uuid.to_string
let status_available t uuid = t.phase <> Complete || Ids.mem uuid t.definitions
let default_status t = Option.map snd t.default

let compare_definitions (a : Graph.task_status_definition) (b : Graph.task_status_definition) =
  let by_order = String.compare a.order b.order in
  if by_order = 0 then Graph.Uuid.compare a.uuid b.uuid else by_order

let snapshot t =
  let items = Ids.to_seq t.definitions |> Seq.map (fun (_, (_, definition)) -> definition)
              |> Array.of_seq in
  Array.sort compare_definitions items;
  { items = Array.to_seq items |> Seq.fold_left Rrbvec.push_back Rrbvec.empty
  ; default_status = default_status t
  ; complete = t.phase = Complete
  }

let quiet next = { next; effects = [] }

let start t epoch =
  let page = { epoch; index = 0 } in
  { next =
      { t with
        phase = Loading { page; seen = Seen.empty; deletions = Ids.empty; deletion_count = 0 }
      }
  ; effects = [ Read_page (page, None) ]
  }

let plan_changes t ~first_epoch ids =
  match t.phase with
  | Awaiting_graph -> quiet t
  | Loading _ | Incomplete | Complete ->
    let ids = List.sort_uniq Graph.Uuid.compare ids in
    if Option.exists (fun property -> List.exists (Graph.Uuid.equal property) ids) t.property_uuid
    then start t first_epoch
    else (
      let rec reversed_batches batches = function
        | [] -> batches
        | remaining ->
          let ids, remaining = List.take t.config.page_size remaining, List.drop t.config.page_size remaining in
          reversed_batches (ids :: batches) remaining
      in
      let lookup_epochs, _, reads =
        List.fold_left
          (fun (lookup_epochs, epoch, reads) ids ->
             let lookup_epochs =
               List.fold_left (fun epochs uuid -> Ids.add (id uuid) epoch epochs) lookup_epochs ids
             in
             lookup_epochs, Int64.succ epoch, { epoch; ids } :: reads)
          (t.lookup_epochs, first_epoch, [])
          (reversed_batches [] ids)
      in
      match reads with
      | [] -> quiet t
      | _ -> { next = { t with lookup_epochs }; effects = [ Read_definitions reads ] })

let current_page t page =
  match t.phase with Loading scan when scan.page = page -> Some scan | _ -> None

let newer_than epoch = Option.exists (fun previous -> previous > epoch)

let receive_page t (page : page_read) (catalog : page_result) =
  match current_page t page with
  | None -> quiet t
  | Some scan ->
    let deleted_since_scan key = newer_than page.epoch (Ids.find_opt key scan.deletions) in
    let definitions, seen =
      List.fold_left
        (fun (definitions, seen) (definition : Graph.task_status_definition) ->
           let key = id definition.uuid in
           let definitions =
             if deleted_since_scan key
                || newer_than page.epoch (Option.map fst (Ids.find_opt key definitions))
             then definitions
             else Ids.add key (page.epoch, definition) definitions
           in
           definitions, Seen.add key seen)
        (t.definitions, scan.seen)
        catalog.items
    in
    let default =
      Option.bind catalog.default_status (fun uuid ->
        if deleted_since_scan (id uuid) then None else Some (page.epoch, uuid))
    in
    let t = { t with definitions; property_uuid = catalog.property_uuid; default } in
    match catalog.next with
    | Some cursor ->
      let page = { page with index = page.index + 1 } in
      { next = { t with phase = Loading { scan with page; seen } }
      ; effects = [ Read_page (page, Some cursor) ]
      }
    | None ->
      let definitions =
        Ids.filter (fun key (epoch, _) -> epoch > page.epoch || Seen.mem key seen) definitions
      in
      let next =
        { t with
          phase = Complete
        ; definitions
        ; lookup_epochs = Ids.filter (fun _ epoch -> epoch >= page.epoch) t.lookup_epochs
        ; default =
            Option.bind t.default (fun ((_, uuid) as default) ->
              if Ids.mem (id uuid) definitions then Some default else None)
        }
      in
      { next; effects = [ Publish (snapshot next) ] }

let remember_deletion config phase key epoch =
  match phase with
  | Loading scan ->
    let present = Ids.mem key scan.deletions in
    if present || scan.deletion_count < config.max_deletions
    then
      Loading
        { scan with
          deletions = Ids.add key epoch scan.deletions
        ; deletion_count = if present then scan.deletion_count else scan.deletion_count + 1
        }, false
    else phase, true
  | Awaiting_graph | Incomplete | Complete -> phase, false

let receive_definitions t ~epoch ~slots ~next_epoch =
  let next, changed, restart =
    List.fold_left
      (fun (next, changed, restart) (uuid, definition) ->
         let key = id uuid in
         if Ids.find_opt key next.lookup_epochs <> Some epoch then next, changed, restart
         else (
           let next = { next with lookup_epochs = Ids.remove key next.lookup_epochs } in
           let previous = Ids.find_opt key next.definitions in
           if newer_than epoch (Option.map fst previous) then next, changed, restart
           else (
             let changed = changed || Option.map snd previous <> definition in
             match definition with
             | Some value ->
               { next with definitions = Ids.add key (epoch, value) next.definitions }, changed, restart
             | None ->
               let phase, overflow = remember_deletion next.config next.phase key epoch in
               let default =
                 match next.default with
                 | Some (advertised, status) when advertised <= epoch && Graph.Uuid.equal uuid status -> None
                 | current -> current
               in
               { next with phase; definitions = Ids.remove key next.definitions; default }, changed, restart || overflow)))
      (t, false, false)
      slots
  in
  let transition = if restart then start next next_epoch else quiet next in
  if changed || default_status next <> default_status t then
    { transition with effects = transition.effects @ [ Publish (snapshot transition.next) ] }
  else transition

let retire t = function
  | Catalog_page page ->
    if Option.is_some (current_page t page) then Some { t with phase = Incomplete } else None
  | Definitions { epoch; ids } ->
    let lookup_epochs =
      List.fold_left
        (fun epochs uuid ->
           let key = id uuid in
           if Ids.find_opt key epochs = Some epoch then Ids.remove key epochs else epochs)
        t.lookup_epochs
        ids
    in
    if lookup_epochs == t.lookup_epochs then None else Some { t with lookup_epochs }

let step t = function
  | Reset -> quiet (empty_catalog t.config)
  | Resync -> quiet { t with phase = Awaiting_graph; lookup_epochs = Ids.empty }
  | Graph_ready epoch -> if t.phase = Awaiting_graph then start t epoch else quiet t
  | Reload epoch -> start t epoch
  | Changes { first_epoch; ids } -> plan_changes t ~first_epoch ids
  | Page_received (page, catalog) -> receive_page t page catalog
  | Definitions_received { epoch; slots; next_epoch } ->
    receive_definitions t ~epoch ~slots ~next_epoch
  | Abandoned read -> quiet (Option.value (retire t read) ~default:t)
  | Failed failure ->
    (match retire t failure.read with
     | None -> quiet t
     | Some next -> { next; effects = [ Publish_failure (snapshot next, failure) ] })

let show_input_event = function
  | Reset -> "Reset"
  | Resync -> "Resync"
  | Graph_ready epoch -> Printf.sprintf "Graph_ready %Ld" epoch
  | Reload epoch -> Printf.sprintf "Reload %Ld" epoch
  | Changes { first_epoch; ids } -> Printf.sprintf "Changes %Ld (%d IDs)" first_epoch (List.length ids)
  | Page_received (page, _) -> Printf.sprintf "Page_received %Ld/%d" page.epoch page.index
  | Definitions_received { epoch; slots; _ } ->
    Printf.sprintf "Definitions_received %Ld (%d slots)" epoch (List.length slots)
  | Failed _ -> "Failed"
  | Abandoned _ -> "Abandoned"

let show t =
  let phase =
    match t.phase with
    | Awaiting_graph -> "Awaiting_graph"
    | Loading { page; deletion_count; _ } ->
      Printf.sprintf "Loading %Ld/%d (%d deletions)" page.epoch page.index deletion_count
    | Incomplete -> "Incomplete"
    | Complete -> "Complete"
  in
  Printf.sprintf "%s (%d definitions, %d point reads)" phase
    (Ids.cardinal t.definitions) (Ids.cardinal t.lookup_epochs)

module TEST = struct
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

  let precond t =
    let valid_page (page : page_read) = page.epoch > 0L && page.index >= 0 in
    let valid_read = function
      | Catalog_page page -> valid_page page
      | Definitions { epoch; ids } ->
        epoch > 0L && ids <> [] && List.length ids <= t.config.page_size
    in
    function
    | Reset | Resync -> true
    | Graph_ready epoch | Reload epoch | Changes { first_epoch = epoch; _ } -> epoch > 0L
    | Page_received (page, result) -> valid_page page && List.length result.items <= t.config.page_size
    | Definitions_received { epoch; slots; next_epoch } ->
      valid_read (Definitions { epoch; ids = List.map fst slots })
      && next_epoch > epoch
      && List.for_all (fun (uuid, definition) ->
        Option.fold ~none:true ~some:(fun (d : Graph.task_status_definition) ->
          Graph.Uuid.equal uuid d.uuid) definition) slots
    | Failed { read; _ } | Abandoned read -> valid_read read

  let postcond t event { next; effects } =
    let quiet = effects = [] in
    let same = quiet && next = t in
    let is_scan epoch =
      match next.phase with
      | Loading { page = { epoch = actual; index = 0 }; seen; deletion_count = 0; _ } ->
        actual = epoch && Seen.is_empty seen
      | _ -> false
    in
    let started epoch = is_scan epoch && effects = [ Read_page ({ epoch; index = 0 }, None) ] in
    let current = function
      | Catalog_page page -> Option.is_some (current_page t page)
      | Definitions { epoch; ids } ->
        List.exists (fun uuid -> Ids.find_opt (id uuid) t.lookup_epochs = Some epoch) ids
    in
    let published value =
      let items = Rrbvec.to_list value.items in
      List.length items = Ids.cardinal next.definitions
      && items = List.sort_uniq compare_definitions items
      && List.for_all (fun (d : Graph.task_status_definition) ->
        Option.map snd (Ids.find_opt (id d.uuid) next.definitions) = Some d) items
      && value.default_status = default_status next
      && value.complete = (next.phase = Complete)
    in
    let valid_scan =
      match next.phase with
      | Loading scan ->
        scan.deletion_count = Ids.cardinal scan.deletions
        && scan.deletion_count <= next.config.max_deletions
      | _ -> true
    in
    let retired = function
      | Catalog_page _ -> next.phase = Incomplete
      | Definitions { epoch; ids } ->
        next.phase = t.phase
        && List.for_all (fun uuid -> Ids.find_opt (id uuid) next.lookup_epochs <> Some epoch) ids
    in
    valid_scan &&
    match event with
    | Reset ->
      quiet && next.phase = Awaiting_graph && Ids.is_empty next.definitions
      && Ids.is_empty next.lookup_epochs && next.default = None && next.property_uuid = None
    | Resync ->
      quiet && next.phase = Awaiting_graph && next.definitions = t.definitions
      && Ids.is_empty next.lookup_epochs && next.default = t.default
    | Graph_ready epoch -> if t.phase = Awaiting_graph then started epoch else same
    | Reload epoch -> started epoch
    | Changes { first_epoch; ids } ->
      if t.phase = Awaiting_graph then same
      else if Option.exists (fun p -> List.exists (Graph.Uuid.equal p) ids) t.property_uuid
      then started first_epoch
      else (
        match effects with
        | [] -> ids = [] && same
        | [ Read_definitions reads ] ->
          List.concat_map (fun read -> read.ids) reads = List.sort_uniq Graph.Uuid.compare ids
          && (List.rev reads
              |> List.mapi (fun index read ->
                 read.epoch = Int64.add first_epoch (Int64.of_int index)
                 && read.ids <> [] && List.length read.ids <= t.config.page_size
                 && List.for_all (fun uuid -> Ids.find_opt (id uuid) next.lookup_epochs = Some read.epoch)
                      read.ids)
              |> List.for_all Fun.id)
        | _ -> false)
    | Page_received (page, result) ->
      if not (current (Catalog_page page)) then same
      else (
        match result.next, effects with
        | Some cursor, [ Read_page (following, Some after) ] ->
          following.epoch = page.epoch && following.index = page.index + 1
          && cursor == after && Option.is_some (current_page next following)
        | None, [ Publish value ] ->
          value.complete && published value
          && Option.fold ~none:true ~some:(fun uuid -> Ids.mem (id uuid) next.definitions) value.default_status
          && Ids.for_all (fun _ epoch -> epoch >= page.epoch) next.lookup_epochs
        | _ -> false)
    | Definitions_received { epoch; slots; next_epoch } ->
      let touched = List.filter (fun (uuid, _) -> Ids.find_opt (id uuid) t.lookup_epochs = Some epoch) slots in
      if touched = [] then same
      else (
        let changed =
          default_status next <> default_status t
          || List.exists (fun (uuid, _) ->
            let definition state = Option.map snd (Ids.find_opt (id uuid) state.definitions) in
            definition t <> definition next) touched
        in
        List.for_all (fun (uuid, _) -> Ids.find_opt (id uuid) next.lookup_epochs <> Some epoch) touched
        && (match effects with
            | [] -> not changed
            | [ Publish value ] -> changed && published value
            | [ Read_page ({ epoch; index = 0 }, None) ] ->
              not changed && epoch = next_epoch && is_scan epoch
            | [ Read_page ({ epoch; index = 0 }, None); Publish value ] ->
              changed && epoch = next_epoch && is_scan epoch && published value
            | _ -> false))
    | Abandoned read -> if current read then quiet && retired read else same
    | Failed failure ->
      if current failure.read
      then (match effects with
        | [ Publish_failure (value, actual) ] ->
          actual = failure && retired failure.read && published value
        | _ -> false)
      else same

  let arb_input_event t =
    let latest = match t.phase with Loading scan -> scan.page.epoch | _ -> 0L in
    let latest = Ids.fold (fun _ epoch acc -> max acc epoch) t.lookup_epochs latest in
    let latest = Ids.fold (fun _ (epoch, _) acc -> max acc epoch) t.definitions latest in
    let latest = Option.fold ~none:latest ~some:(fun (epoch, _) -> max epoch latest) t.default in
    let epoch = Int64.succ latest in
    let uuid n =
      Printf.sprintf "a6200000-0000-4000-8000-%012d" n |> Graph.Uuid.of_string |> Result.get_ok
    in
    let a, b, property = uuid 1, uuid 2, uuid 3 in
    let definition uuid =
      Graph.{ uuid; title = Int64.to_string epoch; ident = None; order = "a"; checkbox_state = None }
    in
    let changes ids = Changes { first_epoch = epoch; ids } in
    let actions = [ Reset; Resync; Graph_ready epoch; Reload epoch; changes [b; a; b]; changes [property] ] in
    let pages =
      match t.phase with
      | Loading { page; _ } ->
        [ Abandoned (Catalog_page page)
        ; Page_received (page, { property_uuid = Some property; default_status = Some b
                               ; items = [definition b]; next = None })
        ]
      | _ -> []
    in
    let points =
      match Ids.choose_opt t.lookup_epochs with
      | None -> []
      | Some (key, lookup_epoch) ->
        let uuid = Graph.Uuid.of_string key |> Result.get_ok in
        let completion value =
          Definitions_received { epoch = lookup_epoch; slots = [uuid, value]; next_epoch = epoch }
        in
        [ completion None; completion (Some (definition uuid))
        ; Abandoned (Definitions { epoch = lookup_epoch; ids = [uuid] })
        ]
    in
    QCheck.oneof_list ~print:show_input_event (actions @ pages @ points)
end
