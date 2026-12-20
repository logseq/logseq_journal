module Asset = Logseq_db_types.Asset_descriptor
module Graph = Logseq_db_types.Graph_types
module Transfer = Logseq_db_worker_lui.Logseq_db_worker_lui_service.Asset
module Worker = Journal_worker_coordination.Worker_api

type reason =
  | Recent
  | Favorites

type settings = int

let settings ~recent_days =
  if recent_days >= 0 && recent_days <= 3660
  then Ok recent_days
  else Error "Recent days must be between 0 and 3660"
;;

let default_settings = 7

let previous_day day =
  let candidate = day - 1 in
  if Journal_validation.is_journal_day candidate
  then candidate
  else (
    let year = day / 10000 in
    let month = day / 100 mod 100 in
    let year, month = if month = 1 then year - 1, 12 else year, month - 1 in
    let rec last n =
      let candidate = (year * 10000) + (month * 100) + n in
      if Journal_validation.is_journal_day candidate then candidate else last (n - 1)
    in
    last 31)
;;

let recent_interval days ~today =
  if days = 0 || not (Journal_validation.is_journal_day today)
  then None
  else (
    let rec subtract day remaining =
      if remaining = 0 || day <= 10101
      then day
      else subtract (previous_day day) (remaining - 1)
    in
    Some (subtract today (days - 1), today))
;;

type 'cursor query =
  | Recent_roots of
      { from_day : int
      ; through_day : int
      ; cursor : 'cursor option
      }
  | Favorite_roots of 'cursor option
  | Assets of
      { roots : Graph.Uuid.t list
      ; cursor : 'cursor option
      }

type 'cursor ticket =
  { id : int
  ; graph_generation : int
  ; revision : int
  ; reason : reason
  ; query : 'cursor query
  }

type 'cursor instruction =
  | Read of 'cursor ticket
  | Demand of
      { consumer : string
      ; priority : Worker.asset_priority
      ; assets : Asset.t list
      }
  | Release of string

type 'cursor event =
  | Refresh of
      { graph_generation : int
      ; today : int
      ; settings : settings
      }
  | Resync
  | Roots_changed of Graph.Uuid.t list
  | Index_changed of reason
  | Dependencies_unavailable
  | Roots_loaded of 'cursor ticket * Graph.Uuid.t list * 'cursor option
  | Assets_loaded of 'cursor ticket * Asset.t list * 'cursor option
  | Read_failed of 'cursor ticket
  | Retry_stale_assets of 'cursor ticket
  | Demand_accepted of string
  | Backpressure of string
  | Capacity_available
  | Availability of
      { consumer : string
      ; asset : Graph.Uuid.t
      ; availability : Transfer.availability
      }
  | Visible of
      { consumer : string
      ; assets : Asset.t list
      }
  | Hidden of string
  | Shutdown

type progress =
  | Inactive
  | Disabled
  | Enumerating
  | Paused
  | Complete
  | Failed

let page_size = 32

type 'cursor pending_demand =
  { consumer : string
  ; assets : Asset.t list
  ; continuation : 'cursor query option
  ; source : 'cursor ticket
  }

type 'cursor phase =
  | Reading of 'cursor ticket
  | Awaiting of 'cursor pending_demand
  | Pressured of 'cursor pending_demand
  | Finished
  | Broken

module Uuids = Set.Make (struct
    type t = Graph.Uuid.t

    let compare = Graph.Uuid.compare
  end)

module Batches = Map.Make (String)
module Names = Set.Make (String)

type batch =
  { roots : Graph.Uuid.t list
  ; consumers : Names.t
  }

type 'cursor mode =
  | Full
  | Index of Uuids.t
  | Partial of 'cursor query Rrbvec.t * int

(* Brent's checkpoint cycle detection keeps two opaque cursor values and two
   counters per stream. It detects arbitrary cycles without retaining every page
   or scanning a growing cursor history. Adjacent repetition fails immediately. *)
type 'cursor cursor_progress =
  { last : 'cursor option
  ; checkpoint : 'cursor option
  ; power : int
  ; distance : int
  }

let empty_cursor_progress = { last = None; checkpoint = None; power = 1; distance = 0 }

let advance_cursor progress next =
  match next with
  | None -> Some progress
  | Some _ when next = progress.last || next = progress.checkpoint -> None
  | Some _ ->
    let distance = progress.distance + 1 in
    if distance = progress.power
    then
      Some
        { last = next
        ; checkpoint = next
        ; distance = 0
        ; power = (if progress.power > max_int / 2 then max_int else progress.power * 2)
        }
    else Some { progress with last = next; distance }
;;

type 'cursor scan =
  { reason : reason
  ; enabled : bool
  ; dirty : bool
  ; root_query : 'cursor query
  ; root_next : 'cursor option
  ; root_progress : 'cursor cursor_progress
  ; asset_progress : 'cursor cursor_progress
  ; committed : Names.t
  ; staged : Names.t
  ; phase : 'cursor phase
  ; batches : batch Batches.t
  ; staged_batches : batch Batches.t
  ; replacing : Names.t
  ; mode : 'cursor mode
  ; changed_roots : Uuids.t
  ; index_dirty : bool
  ; known_roots : Uuids.t
  ; stale_assets_retried : bool
  }

type visible =
  { name : string
  ; consumer : string
  ; assets : Asset.t list
  ; pressured : bool
  }

module Consumers = Map.Make (String)

module Versions = Map.Make (struct
    type t = Graph.Uuid.t

    let compare = compare
  end)

type residency =
  { ready : bool
  ; failed : bool
  }

type 'cursor t =
  { configuration : (int * int * settings) option
  ; graph_generation : int option
  ; revision : int
  ; serial : int
  ; scans : 'cursor scan list
  ; visible : visible list
  ; residency : residency Versions.t Consumers.t
  ; ready_owners : int Versions.t
  }

let empty =
  { configuration = None
  ; graph_generation = None
  ; revision = 0
  ; serial = 0
  ; scans = []
  ; visible = []
  ; residency = Consumers.empty
  ; ready_owners = Versions.empty
  }
;;

let progress state reason =
  match List.find_opt (fun (scan : 'cursor scan) -> scan.reason = reason) state.scans with
  | None -> Inactive
  | Some scan when not scan.enabled -> Disabled
  | Some scan ->
    (match scan.phase with
     | Reading _ | Awaiting _ -> Enumerating
     | Pressured _ -> Paused
     | Finished -> Complete
     | Broken -> Failed)
;;

let managed assets =
  List.filter
    (fun (asset : Asset.t) ->
       match asset.source with
       | Managed _ -> true
       | External _ -> false)
    assets
;;

let demand (pending : 'cursor pending_demand) =
  Demand
    { consumer = pending.consumer
    ; priority = Worker.Background
    ; assets = pending.assets
    }
;;

let releases consumers =
  Names.fold (fun consumer instructions -> Release consumer :: instructions) consumers []
;;

let with_scan state scan =
  { state with
    scans =
      scan
      :: List.filter
           (fun (other : 'cursor scan) -> other.reason <> scan.reason)
           state.scans
  }
;;

let issue state scan query =
  let scan =
    match query with
    | Recent_roots { cursor = None; _ } | Favorite_roots None ->
      { scan with root_progress = empty_cursor_progress }
    | Assets { cursor = None; _ } -> { scan with asset_progress = empty_cursor_progress }
    | _ -> scan
  in
  let ticket =
    { id = state.serial
    ; graph_generation = Option.get state.graph_generation
    ; revision = state.revision
    ; reason = scan.reason
    ; query
    }
  in
  let state = { state with serial = state.serial + 1 } in
  with_scan state { scan with phase = Reading ticket }, [ Read ticket ]
;;

let batch_key roots = String.concat ":" (List.map Graph.Uuid.to_string roots)
let root_set roots = List.fold_left (fun set root -> Uuids.add root set) Uuids.empty roots

let batch_roots batches =
  Batches.fold
    (fun _ batch roots -> Uuids.union roots (root_set batch.roots))
    batches
    Uuids.empty
;;

let batch_consumers batches =
  Batches.fold (fun _ batch all -> Names.union batch.consumers all) batches Names.empty
;;

let finish state scan =
  let replaced, retained =
    Batches.partition (fun key _ -> Names.mem key scan.replacing) scan.batches
  in
  let batches =
    Batches.union (fun _ _ fresh -> Some fresh) retained scan.staged_batches
  in
  ( with_scan
      state
      { scan with
        committed = batch_consumers batches
      ; staged = Names.empty
      ; batches
      ; staged_batches = Batches.empty
      ; replacing = Names.empty
      ; phase = Finished
      ; stale_assets_retried = false
      ; known_roots =
          (match scan.mode with
           | Full -> batch_roots batches
           | Index _ | Partial _ -> scan.known_roots)
      }
  , releases (batch_consumers replaced) )
;;

let continue state scan = function
  | None -> finish state scan
  | Some query -> issue state scan query
;;

let root_continuation scan =
  match scan.mode with
  | Partial (queries, index) -> Rrbvec.nth_opt queries index
  | Full | Index _ ->
    Option.map
      (fun cursor ->
         match scan.root_query with
         | Recent_roots range -> Recent_roots { range with cursor = Some cursor }
         | Favorite_roots _ -> Favorite_roots (Some cursor)
         | Assets _ -> assert false)
      scan.root_next
;;

let continue_roots state scan =
  let query = root_continuation scan in
  let scan =
    match scan.mode with
    | Partial (queries, index) -> { scan with mode = Partial (queries, index + 1) }
    | _ -> scan
  in
  continue state scan query
;;

let current state ticket =
  List.find_opt
    (fun (scan : 'cursor scan) ->
       match scan.phase with
       | Reading expected -> expected = ticket
       | _ -> false)
    state.scans
;;

let fail state scan =
  with_scan state { scan with staged = Names.empty; phase = Broken }, releases scan.staged
;;

let can_retry_stale_assets state ticket =
  match current state ticket with
  | Some scan ->
    (match ticket.query with
     | Assets { cursor = Some _; _ } -> scan.dirty || not scan.stale_assets_retried
     | _ -> false)
  | None -> false
;;

let scope_releases state =
  let consumers =
    List.fold_left
      (fun consumers scan ->
         Names.union consumers (Names.union scan.committed scan.staged))
      Names.empty
      state.scans
  in
  releases
    (List.fold_left
       (fun consumers (visible : visible) -> Names.add visible.consumer consumers)
       consumers
       state.visible)
;;

let discard_staged scan =
  ( { scan with staged = Names.empty; staged_batches = Batches.empty }
  , releases scan.staged )
;;

let discard_staged_batch scan roots =
  let key = batch_key roots in
  match Batches.find_opt key scan.staged_batches with
  | None -> scan, []
  | Some batch ->
    ( { scan with
        staged = Names.diff scan.staged batch.consumers
      ; staged_batches = Batches.remove key scan.staged_batches
      }
    , releases batch.consumers )
;;

let restart state scan =
  let scan, cleanup = discard_staged scan in
  let scan =
    { scan with
      dirty = false
    ; root_next = None
    ; replacing =
        Batches.fold (fun key _ keys -> Names.add key keys) scan.batches Names.empty
    ; mode = Full
    ; changed_roots = Uuids.empty
    ; index_dirty = false
    ; stale_assets_retried = false
    }
  in
  let state, instructions =
    continue state scan (if scan.enabled then Some scan.root_query else None)
  in
  state, cleanup @ instructions
;;

let partial state scan roots =
  let selected =
    Batches.filter
      (fun _ batch -> not (Uuids.is_empty (Uuids.inter roots (root_set batch.roots))))
      scan.batches
  in
  if Batches.is_empty selected
  then with_scan state { scan with changed_roots = Uuids.empty }, []
  else (
    let replacing =
      Batches.fold (fun key _ keys -> Names.add key keys) selected Names.empty
    in
    let queries =
      Batches.fold
        (fun _ batch queries ->
           Rrbvec.append_list queries [ Assets { roots = batch.roots; cursor = None } ])
        selected
        Rrbvec.empty
    in
    let scan, cleanup = discard_staged scan in
    let scan =
      { scan with
        replacing
      ; mode = Partial (queries, 0)
      ; changed_roots = Uuids.empty
      ; root_next = None
      ; stale_assets_retried = false
      }
    in
    let state, instructions = continue_roots state scan in
    state, cleanup @ instructions)
;;

let index state scan =
  let scan, cleanup = discard_staged scan in
  let state, instructions =
    issue
      state
      { scan with
        mode = Index Uuids.empty
      ; root_next = None
      ; index_dirty = false
      ; replacing = Names.empty
      ; stale_assets_retried = false
      }
      scan.root_query
  in
  state, cleanup @ instructions
;;

let finish_or_changes state scan =
  let state, instructions = finish state scan in
  let scan = List.find (fun other -> other.reason = scan.reason) state.scans in
  let state, next =
    if scan.index_dirty then index state scan else partial state scan scan.changed_roots
  in
  state, instructions @ next
;;

let continue_scan state scan query =
  match query with
  | None -> finish_or_changes state scan
  | Some query -> issue state scan query
;;

let continue_scan_roots state scan =
  let query = root_continuation scan in
  let scan =
    match scan.mode with
    | Partial (queries, index) -> { scan with mode = Partial (queries, index + 1) }
    | _ -> scan
  in
  continue_scan state scan query
;;

let indexed state scan roots =
  let old_roots = batch_roots scan.batches in
  let removed = Uuids.diff old_roots roots in
  let added = Uuids.diff roots old_roots in
  let selected =
    Batches.filter
      (fun _ batch -> not (Uuids.is_empty (Uuids.inter removed (root_set batch.roots))))
      scan.batches
  in
  let replacing =
    Batches.fold (fun key _ keys -> Names.add key keys) selected Names.empty
  in
  let kept_queries =
    Batches.fold
      (fun _ batch queries ->
         let remaining = List.filter (fun root -> Uuids.mem root roots) batch.roots in
         if remaining = []
         then queries
         else Rrbvec.append_list queries [ Assets { roots = remaining; cursor = None } ])
      selected
      Rrbvec.empty
  in
  let rec chunks remaining queries =
    if Uuids.is_empty remaining
    then queries
    else (
      let batch, rest =
        Uuids.fold
          (fun root (batch, rest) ->
             if List.length batch < page_size
             then root :: batch, rest
             else batch, Uuids.add root rest)
          remaining
          ([], Uuids.empty)
      in
      chunks
        rest
        (Rrbvec.append_list queries [ Assets { roots = List.rev batch; cursor = None } ]))
  in
  let scan =
    { scan with
      replacing
    ; mode = Partial (Rrbvec.append kept_queries (chunks added Rrbvec.empty), 0)
    ; root_next = None
    ; known_roots = roots
    ; stale_assets_retried = false
    }
  in
  continue_scan_roots state scan
;;

let step_policy state = function
  | Shutdown ->
    ( { empty with serial = state.serial; revision = state.revision + 1 }
    , scope_releases state )
  | Refresh { graph_generation; today; settings }
    when state.configuration = Some (graph_generation, today, settings) -> state, []
  | Refresh { graph_generation; today; settings } ->
    let same_scope = state.graph_generation = Some graph_generation in
    let prior = if same_scope then state.scans else [] in
    let cleanup =
      if same_scope
      then
        releases
          (List.fold_left
             (fun consumers scan -> Names.union consumers scan.staged)
             Names.empty
             prior)
      else scope_releases state
    in
    let state =
      { state with
        configuration = Some (graph_generation, today, settings)
      ; graph_generation = Some graph_generation
      ; revision = state.revision + 1
      ; scans = []
      ; visible = (if same_scope then state.visible else [])
      }
    in
    List.fold_left
      (fun (state, instructions) reason ->
         let committed =
           match
             List.find_opt (fun (scan : 'cursor scan) -> scan.reason = reason) prior
           with
           | None -> Names.empty
           | Some scan -> scan.committed
         in
         let query =
           match reason with
           | Favorites -> Some (Favorite_roots None)
           | Recent ->
             Option.map
               (fun (from_day, through_day) ->
                  Recent_roots { from_day; through_day; cursor = None })
               (recent_interval settings ~today)
         in
         let scan =
           { reason
           ; enabled = Option.is_some query
           ; dirty = false
           ; root_query = Option.value query ~default:(Favorite_roots None)
           ; root_next = None
           ; root_progress = empty_cursor_progress
           ; asset_progress = empty_cursor_progress
           ; committed
           ; staged = Names.empty
           ; phase = Finished
           ; batches =
               (match List.find_opt (fun scan -> scan.reason = reason) prior with
                | None -> Batches.empty
                | Some scan -> scan.batches)
           ; staged_batches = Batches.empty
           ; replacing =
               (match List.find_opt (fun scan -> scan.reason = reason) prior with
                | None -> Names.empty
                | Some scan ->
                  Batches.fold
                    (fun key _ keys -> Names.add key keys)
                    scan.batches
                    Names.empty)
           ; mode = Full
           ; changed_roots = Uuids.empty
           ; index_dirty = false
           ; known_roots =
               (match List.find_opt (fun scan -> scan.reason = reason) prior with
                | None -> Uuids.empty
                | Some scan -> scan.known_roots)
           ; stale_assets_retried = false
           }
         in
         let state, next = continue state scan query in
         state, instructions @ next)
      (state, cleanup)
      [ Recent; Favorites ]
  | Resync ->
    let state = { state with revision = state.revision + 1 } in
    List.fold_left
      (fun (state, instructions) scan ->
         if not scan.enabled
         then state, instructions
         else (
           match scan.phase with
           | Reading _ | Awaiting _ ->
             let cleanup = releases scan.staged in
             let scan =
               { scan with dirty = true; root_next = None; staged = Names.empty }
             in
             with_scan state scan, instructions @ cleanup
           | Pressured _ | Finished | Broken ->
             let state, next = restart state scan in
             state, instructions @ next))
      (state, [])
      state.scans
  | Roots_changed roots ->
    let roots = root_set roots in
    List.fold_left
      (fun (state, instructions) scan ->
         let owned = scan.known_roots in
         let relevant = Uuids.inter roots owned in
         if Uuids.is_empty relevant
         then state, instructions
         else (
           let scan =
             { scan with changed_roots = Uuids.union scan.changed_roots relevant }
           in
           match scan.phase with
           | Finished | Broken ->
             let state, next = partial state scan scan.changed_roots in
             state, instructions @ next
           | Reading _ | Awaiting _ | Pressured _ -> with_scan state scan, instructions))
      (state, [])
      state.scans
  | Index_changed reason ->
    (match
       List.find_opt (fun scan -> scan.reason = reason && scan.enabled) state.scans
     with
     | None -> state, []
     | Some scan ->
       (match scan.phase with
        | Finished | Broken -> index state scan
        | Reading _ | Awaiting _ | Pressured _ ->
          with_scan state { scan with index_dirty = true }, []))
  | Dependencies_unavailable ->
    ( { state with
        scans =
          List.map
            (fun scan -> if scan.enabled then { scan with phase = Broken } else scan)
            state.scans
      }
    , [] )
  | Roots_loaded (ticket, roots, next_cursor) ->
    (match current state ticket with
     | None -> state, []
     | Some scan when scan.dirty -> restart state scan
     | Some scan ->
       let progress = advance_cursor scan.root_progress next_cursor in
       if List.length roots > page_size || Option.is_none progress
       then fail state scan
       else (
         let scan = { scan with root_progress = Option.get progress } in
         match ticket.query with
         | Assets _ -> state, []
         | Recent_roots _ | Favorite_roots _ ->
           let scan = { scan with root_next = next_cursor } in
           (match scan.mode with
            | Index collected ->
              let collected = Uuids.union collected (root_set roots) in
              let scan = { scan with mode = Index collected } in
              (match next_cursor with
               | None -> indexed state scan collected
               | Some _ -> continue_scan_roots state scan)
            | Full | Partial _ ->
              if roots = []
              then continue_scan_roots state scan
              else (
                let scan =
                  { scan with known_roots = Uuids.union scan.known_roots (root_set roots) }
                in
                issue state scan (Assets { roots; cursor = None })))))
  | Assets_loaded (ticket, assets, next_cursor) ->
    (match current state ticket with
     | None -> state, []
     | Some scan when scan.dirty -> restart state scan
     | Some scan ->
       let progress = advance_cursor scan.asset_progress next_cursor in
       if List.length assets > page_size || Option.is_none progress
       then fail state scan
       else (
         let scan = { scan with asset_progress = Option.get progress } in
         match ticket.query with
         | Recent_roots _ | Favorite_roots _ -> state, []
         | Assets { roots; _ } ->
           let continuation =
             match next_cursor with
             | Some cursor -> Some (Assets { roots; cursor = Some cursor })
             | None -> root_continuation scan
           in
           let assets = managed assets in
           let key = batch_key roots in
           let existing =
             Option.value
               (Batches.find_opt key scan.staged_batches)
               ~default:{ roots; consumers = Names.empty }
           in
           let scan =
             { scan with staged_batches = Batches.add key existing scan.staged_batches }
           in
           if assets = []
           then (
             match next_cursor with
             | Some _ -> continue_scan state scan continuation
             | None -> continue_scan_roots state scan)
           else (
             let consumer =
               Printf.sprintf
                 "asset-policy:%d:%d:%d"
                 ticket.graph_generation
                 ticket.revision
                 ticket.id
             in
             let pending = { consumer; assets; continuation; source = ticket } in
             ( with_scan
                 state
                 { scan with
                   staged = Names.add consumer scan.staged
                 ; phase = Awaiting pending
                 ; staged_batches =
                     Batches.add
                       key
                       { existing with consumers = Names.add consumer existing.consumers }
                       scan.staged_batches
                 }
             , [ demand pending ] ))))
  | Read_failed ticket ->
    (match current state ticket with
     | None -> state, []
     | Some scan -> if scan.dirty then restart state scan else fail state scan)
  | Retry_stale_assets ticket ->
    (match current state ticket with
     | None -> state, []
     | Some scan when scan.dirty -> restart state scan
     | Some scan ->
       (match ticket.query with
        | Assets { roots; cursor = Some _ } when not scan.stale_assets_retried ->
          let scan, cleanup = discard_staged_batch scan roots in
          let scan = { scan with stale_assets_retried = true } in
          let state, instructions = issue state scan (Assets { roots; cursor = None }) in
          state, cleanup @ instructions
        | _ -> fail state scan))
  | Demand_accepted consumer ->
    (match
       List.find_opt
         (fun scan ->
            match scan.phase with
            | Awaiting p | Pressured p -> p.consumer = consumer
            | _ -> false)
         state.scans
     with
     | None ->
       ( { state with
           visible =
             List.map
               (fun (v : visible) ->
                  if v.consumer = consumer then { v with pressured = false } else v)
               state.visible
         }
       , [] )
     | Some scan when scan.dirty -> restart state scan
     | Some scan ->
       (match scan.phase with
        | Awaiting p | Pressured p ->
          (match p.continuation with
           | Some (Assets { cursor = Some _; _ }) ->
             continue_scan state scan p.continuation
           | _ -> continue_scan_roots state scan)
        | _ -> assert false))
  | Backpressure consumer ->
    let state =
      { state with
        visible =
          List.map
            (fun (v : visible) ->
               if v.consumer = consumer then { v with pressured = true } else v)
            state.visible
      }
    in
    List.fold_left
      (fun (state, instructions) scan ->
         match scan.phase with
         | Awaiting p when p.consumer = consumer ->
           if scan.dirty
           then (
             let state, next = restart state scan in
             state, instructions @ next)
           else with_scan state { scan with phase = Pressured p }, instructions
         | _ -> state, instructions)
      (state, [])
      state.scans
  | Capacity_available ->
    let visible_instructions =
      List.filter_map
        (fun (v : visible) ->
           if v.pressured
           then
             Some
               (Demand { consumer = v.consumer; priority = Foreground; assets = v.assets })
           else None)
        state.visible
    in
    let state =
      { state with
        visible =
          List.map (fun (v : visible) -> { v with pressured = false }) state.visible
      }
    in
    List.fold_left
      (fun (state, instructions) scan ->
         match scan.phase with
         | Pressured pending ->
           ( with_scan state { scan with phase = Awaiting pending }
           , instructions @ [ demand pending ] )
         | _ -> state, instructions)
      (state, visible_instructions)
      state.scans
  | Availability _ -> state, []
  | Visible { consumer = name; assets } ->
    (match state.graph_generation with
     | None -> state, []
     | Some generation ->
       let consumer = Printf.sprintf "asset-visible:%d:%s" generation name in
       let assets = managed assets in
       let visible =
         { name; consumer; assets; pressured = false }
         :: List.filter (fun (v : visible) -> v.name <> name) state.visible
       in
       { state with visible }, [ Demand { consumer; priority = Foreground; assets } ])
  | Hidden name ->
    let selected, visible =
      List.partition (fun (v : visible) -> v.name = name) state.visible
    in
    ( { state with visible }
    , releases
        (List.fold_left
           (fun consumers (v : visible) -> Names.add v.consumer consumers)
           Names.empty
           selected) )
;;

let update_ready_owners ready_owners versions delta =
  Versions.fold
    (fun uuid resident counts ->
       if not resident.ready
       then counts
       else
         Versions.update
           uuid
           (fun current ->
              let count = Option.value current ~default:0 + delta in
              if count <= 0 then None else Some count)
           counts)
    versions
    ready_owners
;;

let replace_residency state consumer versions =
  let previous =
    Option.value (Consumers.find_opt consumer state.residency) ~default:Versions.empty
  in
  let ready_owners = update_ready_owners state.ready_owners previous (-1) in
  let ready_owners = update_ready_owners ready_owners versions 1 in
  { state with residency = Consumers.add consumer versions state.residency; ready_owners }
;;

let register state consumer assets =
  let previous =
    Option.value (Consumers.find_opt consumer state.residency) ~default:Versions.empty
  in
  let versions =
    Rrbvec.fold_left
      (fun versions (asset : Asset.t) ->
         match asset.source with
         | External _ -> versions
         | Managed _ ->
           let resident =
             match Versions.find_opt asset.uuid previous with
             | Some resident -> resident
             | None ->
               { ready = Versions.mem asset.uuid state.ready_owners; failed = false }
           in
           Versions.add asset.uuid resident versions)
      Versions.empty
      (Rrbvec.of_list assets)
  in
  replace_residency state consumer versions
;;

let observe_availability state consumer asset availability =
  match Consumers.find_opt consumer state.residency with
  | None -> state
  | Some versions ->
    let versions =
      Versions.update
        asset
        (Option.map (fun _ ->
           match availability with
           | Transfer.Ready _ -> { ready = true; failed = false }
           | Failed _ -> { ready = false; failed = true }
           | Queued | Downloading | Waiting_remote | Waiting_network | Waiting_unlock
             -> { ready = false; failed = false }))
        versions
    in
    replace_residency state consumer versions
;;

let reconcile_residency state = function
  | Demand { consumer; assets; _ } -> register state consumer assets
  | Release consumer ->
    let previous =
      Option.value (Consumers.find_opt consumer state.residency) ~default:Versions.empty
    in
    { state with
      residency = Consumers.remove consumer state.residency
    ; ready_owners = update_ready_owners state.ready_owners previous (-1)
    }
  | Read _ -> state
;;

type offline =
  { enumeration : progress
  ; total : int
  ; ready : int
  ; failed : int
  }

let offline state reason =
  let consumers =
    match
      List.find_opt (fun (scan : 'cursor scan) -> scan.reason = reason) state.scans
    with
    | None -> Names.empty
    | Some scan ->
      (match scan.phase with
       | Finished -> scan.committed
       | _ -> Names.union scan.committed scan.staged)
  in
  let versions =
    Names.fold
      (fun consumer versions ->
         match Consumers.find_opt consumer state.residency with
         | None -> versions
         | Some current ->
           Versions.union
             (fun _ (a : residency) (b : residency) ->
                Some { ready = a.ready && b.ready; failed = a.failed || b.failed })
             versions
             current)
      consumers
      Versions.empty
  in
  Versions.fold
    (fun _ (resident : residency) status ->
       { status with
         total = status.total + 1
       ; ready = (status.ready + if resident.ready then 1 else 0)
       ; failed = (status.failed + if resident.failed then 1 else 0)
       })
    versions
    { enumeration = progress state reason; total = 0; ready = 0; failed = 0 }
;;

let roots state reason =
  match List.find_opt (fun scan -> scan.reason = reason) state.scans with
  | None -> Seq.empty
  | Some scan -> Uuids.to_seq scan.known_roots
;;

type 'cursor read_dependency =
  { ticket : 'cursor ticket
  ; after_demand : string option
  }

let scan_dependencies (scan : 'cursor scan) =
  match scan.phase with
  | Reading ticket -> [ { ticket; after_demand = None } ]
  | Awaiting pending | Pressured pending
    when pending.continuation <> None || scan.dirty || scan.index_dirty
         || not (Uuids.is_empty scan.changed_roots) ->
    [ { ticket = pending.source; after_demand = Some pending.consumer } ]
  | Awaiting _ | Pressured _ | Finished | Broken -> []
;;

let read_dependencies state = List.concat_map scan_dependencies state.scans

let completed_deferred_reads state ~next =
  let pending=read_dependencies next in
  List.filter(fun dependency->dependency.after_demand<>None && not(List.mem dependency pending))
    (read_dependencies state)
;;

let affected_reasons state event =
  List.filter_map
    (fun (scan : 'cursor scan) ->
       let affected = match event with
         | Refresh {graph_generation;today;settings} ->
           state.configuration <> Some(graph_generation,today,settings)
         | Resync | Dependencies_unavailable | Shutdown -> scan.enabled
         | Roots_changed roots ->
           List.exists (fun root -> Uuids.mem root scan.known_roots) roots
         | Index_changed reason -> scan.enabled && scan.reason = reason
         | Roots_loaded(ticket,_,_) | Assets_loaded(ticket,_,_) | Read_failed ticket
         | Retry_stale_assets ticket ->
           (match scan.phase with Reading expected -> expected = ticket | _ -> false)
         | Demand_accepted consumer | Backpressure consumer ->
           (match scan.phase with Awaiting p | Pressured p -> p.consumer = consumer | _ -> false)
         | Capacity_available | Availability _ | Visible _ | Hidden _ -> false
       in
       if affected then Some scan.reason else None)
    state.scans
;;

let planned_reads state event ~next =
  let affected = affected_reasons state event in
  let previous = read_dependencies state in
  read_dependencies next
  |> List.filter (fun dependency ->
    List.mem dependency.ticket.reason affected || not (List.mem dependency previous))
;;

module Make (Cursor : sig type t end) = struct
  type nonrec t = Cursor.t t
  type input_event = Cursor.t event
  type output_instruction = Cursor.t instruction

  type transition =
    { next : t
    ; effects : output_instruction list
    }

  type config = unit
  type init_error = |

  let initial () = Ok empty

  let step state event =
    let state =
      match event with
      | Availability { consumer; asset; availability } ->
        observe_availability state consumer asset availability
      | _ -> state
    in
    let next, effects = step_policy state event in
    { next = List.fold_left reconcile_residency next effects; effects }
  ;;

  let show_input_event = function
    | Refresh _ -> "Refresh"
    | Resync -> "Resync"
    | Roots_changed _ -> "Roots_changed"
    | Index_changed _ -> "Index_changed"
    | Dependencies_unavailable -> "Dependencies_unavailable"
    | Roots_loaded _ -> "Roots_loaded"
    | Assets_loaded _ -> "Assets_loaded"
    | Read_failed _ -> "Read_failed"
    | Retry_stale_assets _ -> "Retry_stale_assets"
    | Demand_accepted _ -> "Demand_accepted"
    | Backpressure _ -> "Backpressure"
    | Capacity_available -> "Capacity_available"
    | Availability _ -> "Availability"
    | Visible _ -> "Visible"
    | Hidden _ -> "Hidden"
    | Shutdown -> "Shutdown"
  ;;

  let show state =
    Printf.sprintf
      "Asset policy (configured=%b, revision=%d, scans=%d, visible=%d)"
      (Option.is_some state.configuration)
      state.revision
      (List.length state.scans)
      (List.length state.visible)
  ;;

  let completed_deferred_reads state { next; _ } = completed_deferred_reads state ~next
  let planned_reads state event { next; _ } = planned_reads state event ~next

  module Test = struct
    type nonrec t = t
    type nonrec input_event = input_event
    type nonrec output_instruction = output_instruction
    type nonrec transition = transition =
      { next : t
      ; effects : output_instruction list
      }
    type nonrec config = config
    type nonrec init_error = init_error

    let initial = initial
    let step = step
    let show_input_event = show_input_event
    let show = show

    let scan_for_consumer state consumer =
      List.find_opt
        (fun scan ->
           match scan.phase with
           | Awaiting pending | Pressured pending -> pending.consumer = consumer
           | Reading _ | Finished | Broken -> false)
        state.scans
    ;;

    let visible_owner state consumer =
      List.find_opt (fun (visible : visible) -> visible.consumer = consumer) state.visible
    ;;

    let resident_asset state consumer asset =
      Option.bind (Consumers.find_opt consumer state.residency) (Versions.find_opt asset)
    ;;

    let precond state = function
      | Roots_loaded (ticket, roots, _) ->
        Option.is_some (current state ticket)
        && List.length roots <= page_size
        && (match ticket.query with Recent_roots _ | Favorite_roots _ -> true | Assets _ -> false)
      | Assets_loaded (ticket, assets, _) ->
        Option.is_some (current state ticket)
        && List.length assets <= page_size
        && (match ticket.query with Assets _ -> true | Recent_roots _ | Favorite_roots _ -> false)
      | Read_failed ticket | Retry_stale_assets ticket -> Option.is_some (current state ticket)
      | Demand_accepted consumer | Backpressure consumer ->
        Option.is_some (scan_for_consumer state consumer)
        || Option.is_some (visible_owner state consumer)
      | Availability { consumer; asset; _ } ->
        Option.is_some (resident_asset state consumer asset)
      | Roots_changed roots ->
        List.exists
          (fun scan -> List.exists (fun root -> Uuids.mem root scan.known_roots) roots)
          state.scans
      | Index_changed reason -> List.exists (fun scan -> scan.enabled && scan.reason = reason) state.scans
      | Visible _ -> Option.is_some state.graph_generation
      | Hidden name -> List.exists (fun (visible : visible) -> visible.name = name) state.visible
      | Refresh _ | Resync | Dependencies_unavailable | Capacity_available | Shutdown -> true
    ;;

    let reads_and_demands_match state { next; effects } =
      let reads = List.filter_map (function Read ticket -> Some ticket | _ -> None) effects in
      let live = read_dependencies next in
      next.serial = state.serial + List.length reads
      && List.for_all
           Fun.id
           (List.mapi
              (fun offset ticket ->
                 ticket.id = state.serial + offset
                 && Some ticket.graph_generation = next.graph_generation
                 && List.mem { ticket; after_demand = None } live)
              reads)
      && List.for_all
           (function
             | Read _ -> true
             | Release consumer -> not (Consumers.mem consumer next.residency)
             | Demand { consumer; priority; assets } ->
               List.for_all
                 (fun (asset : Asset.t) ->
                    (match asset.source with Managed _ -> true | External _ -> false)
                    && Option.is_some (resident_asset next consumer asset.uuid))
                 assets
               && (match priority with
                   | Background ->
                     (match scan_for_consumer next consumer with
                      | Some { phase = Awaiting pending; _ } -> pending.assets = assets
                      | _ -> false)
                   | Foreground ->
                     (match visible_owner next consumer with
                      | Some visible -> visible.assets = assets
                      | None -> false)))
           effects
    ;;

    let postcond state event ({ next; effects } as transition) =
      let unchanged () = effects = [] && next = state in
      let stale_read ticket = Option.is_none (current state ticket) in
      let only_release = List.for_all (function Release _ -> true | Read _ | Demand _ -> false) in
      let retired_owned_demands () =
        let released consumer = List.mem (Release consumer) effects in
        List.for_all
          (fun scan ->
             Names.for_all released scan.committed && Names.for_all released scan.staged)
          state.scans
        && List.for_all (fun (visible : visible) -> released visible.consumer) state.visible
      in
      let rec releases_before_reads = function
        | Release _ :: rest -> releases_before_reads rest
        | remaining -> List.for_all (function Read _ -> true | _ -> false) remaining
      in
      reads_and_demands_match state transition
      && List.for_all
           (fun reason ->
              let { total; ready; failed; _ } = offline next reason in
              ready >= 0 && failed >= 0 && ready + failed <= total)
           [ Recent; Favorites ]
      && (match event with
          | Refresh { graph_generation; today; settings } ->
            if state.configuration = Some (graph_generation, today, settings)
            then unchanged ()
            else
              next.graph_generation = Some graph_generation
              && next.configuration = Some (graph_generation, today, settings)
              && releases_before_reads effects
              && (state.graph_generation = Some graph_generation || retired_owned_demands ())
              && List.exists
                   (function
                     | Read { reason = Favorites; query = Favorite_roots None; _ } -> true
                     | _ -> false)
                   effects
          | Shutdown ->
            next.configuration = None
            && next.graph_generation = None
            && next.scans = []
            && next.visible = []
            && Consumers.is_empty next.residency
            && Versions.is_empty next.ready_owners
            && retired_owned_demands ()
            && only_release effects
          | Dependencies_unavailable ->
            effects = [] && read_dependencies next = []
            && Consumers.equal (Versions.equal ( = )) state.residency next.residency
          | Roots_loaded (ticket, _, _) | Assets_loaded (ticket, _, _) | Read_failed ticket
            when stale_read ticket -> unchanged ()
          | Roots_loaded (ticket, roots, None) when roots <> [] && precond state event ->
            (match current state ticket with
             | Some { dirty = false; mode = (Full | Partial _); _ } ->
               (match effects with
                | [ Read { reason; query = Assets page; _ } ] ->
                  reason = ticket.reason && page.roots = roots && page.cursor = None
                | _ -> false)
             | _ -> true)
          | Assets_loaded (ticket, assets, None) when precond state event ->
            (match current state ticket, managed assets with
             | Some { dirty = false; _ }, (_ :: _ as expected) ->
               (match effects with
                | [ Demand { priority = Background; assets; _ } ] -> assets = expected
                | _ -> false)
             | _ -> true)
          | Assets_loaded (ticket, _, Some _) ->
            List.for_all
              (function
                | Demand { consumer; _ } ->
                  List.mem { ticket; after_demand = Some consumer } (read_dependencies next)
                | Read _ | Release _ -> true)
              effects
          | Read_failed ticket ->
            (match current state ticket with
             | Some { dirty = false; _ } -> progress next ticket.reason = Failed && only_release effects
             | _ -> true)
          | Retry_stale_assets ticket ->
            (match current state ticket with
             | None -> unchanged ()
             | Some scan when scan.dirty -> true
             | Some scan when can_retry_stale_assets state ticket ->
               let roots =
                 match ticket.query with
                 | Assets { roots; cursor = Some _ } -> roots
                 | _ -> assert false
               in
               let _, cleanup = discard_staged_batch scan roots in
               (match List.rev effects with
                | Read next_ticket :: reversed_releases ->
                  List.rev reversed_releases = cleanup
                  && next_ticket.reason = ticket.reason
                  && next_ticket.graph_generation = ticket.graph_generation
                  && (match ticket.query, next_ticket.query with
                      | Assets { roots; _ }, Assets { roots = next_roots; cursor = None } ->
                        roots = next_roots
                      | _ -> false)
                | _ -> false)
               && (match
                     List.find_opt
                       (fun (other : Cursor.t scan) -> other.reason = ticket.reason)
                       next.scans
                   with
                   | Some next_scan -> next_scan.stale_assets_retried
                   | None -> false)
             | Some _ -> progress next ticket.reason = Failed && only_release effects)
          | Demand_accepted consumer ->
            not (List.exists (fun dependency -> dependency.after_demand = Some consumer) (read_dependencies next))
          | Backpressure consumer ->
            (match scan_for_consumer state consumer with
             | Some { phase = Awaiting _; dirty = false; reason; _ } ->
               effects = [] && progress next reason = Paused
             | _ -> true)
          | Availability { consumer; asset; availability } ->
            effects = []
            && (match resident_asset state consumer asset, resident_asset next consumer asset with
                | None, None -> true
                | Some _, Some { ready; failed } ->
                  (match availability with
                   | Transfer.Ready _ -> ready && not failed
                   | Failed _ -> failed && not ready
                   | Queued | Downloading | Waiting_remote | Waiting_network | Waiting_unlock ->
                     not (ready || failed))
                | _ -> false)
          | Roots_loaded _ | Assets_loaded _ | Resync | Roots_changed _ | Index_changed _
          | Capacity_available | Visible _ | Hidden _ -> true)
    ;;

    let arb_input_event state =
      let open QCheck.Gen in
      let sample_uuid =
        map
          (fun n ->
             Graph.Uuid.of_string (Printf.sprintf "00000000-0000-4000-8000-%012d" n)
             |> Result.get_ok)
          (int_range 1 4)
      in
      let sample_asset =
        map
          (fun uuid ->
             Asset.create ~uuid ~source:(Managed None) ~current_checksum:None
               ~size:None ~dimensions:None
             |> Result.get_ok)
          sample_uuid
      in
      let refresh graph_generation today settings = return (Refresh { graph_generation; today; settings }) in
      let new_graph = if state.graph_generation = Some 1 then 2 else 1 in
      let configure = refresh new_graph 20260301 default_settings in
      let control =
        [ configure; return Resync; return Shutdown; return Dependencies_unavailable
        ; return Capacity_available
        ]
      in
      let configured =
        match state.configuration with
        | None -> [ configure; configure ]
        | Some (graph_generation, today, settings) ->
          [ refresh graph_generation today settings
          ; refresh graph_generation today (if settings = 0 then default_settings else 0)
          ; map (fun assets -> Visible { consumer = "preview"; assets })
              (list_size (int_range 0 2) sample_asset)
          ]
      in
      let feedback consumer = [ return (Demand_accepted consumer); return (Backpressure consumer) ] in
      let scan_events scan =
        let index = if scan.enabled then [ return (Index_changed scan.reason) ] else [] in
        let changes =
          match Uuids.min_elt_opt scan.known_roots with
          | None -> []
          | Some root -> [ return (Roots_changed [ root ]) ]
        in
        let phase =
          match scan.phase with
          | Reading ticket ->
            let complete =
              match ticket.query with
              | Recent_roots _ | Favorite_roots _ ->
                map (fun roots -> Roots_loaded (ticket, roots, None))
                  (list_size (int_range 0 2) sample_uuid)
              | Assets _ ->
                map (fun assets -> Assets_loaded (ticket, assets, None))
                  (list_size (int_range 0 2) sample_asset)
            in
            [ complete; complete; return (Read_failed ticket) ]
            @ (match ticket.query with
               | Assets { cursor = Some _; _ } -> [ return (Retry_stale_assets ticket) ]
               | _ -> [])
          | Awaiting pending | Pressured pending -> feedback pending.consumer
          | Finished | Broken -> []
        in
        phase @ index @ changes
      in
      let visibility =
        List.concat_map
          (fun (visible : visible) -> return (Hidden visible.name) :: feedback visible.consumer)
          state.visible
      in
      let availability =
        Consumers.bindings state.residency
        |> List.filter_map (fun (consumer, versions) ->
          Option.map
            (fun (asset, _) ->
               map (fun availability -> Availability { consumer; asset; availability })
                 (oneof_list
                    [ Transfer.Queued
                    ; Ready "sample"
                    ; Failed { failure = Network; attempts = 1; retry_scheduled = true }
                    ]))
            (Versions.min_binding_opt versions))
      in
      let events =
        control @ configured @ List.concat_map scan_events state.scans @ visibility @ availability
      in
      QCheck.make ~print:show_input_event (oneof events)
    ;;
  end
end
