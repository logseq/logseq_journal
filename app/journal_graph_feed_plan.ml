module Graph = Logseq_db_types.Graph_types
module Projection = Journal_graph_projection
module Worker = Journal_worker_coordination.Worker_api
module Paging = Journal_timeline_cursor.Timeline_cursor

module Table (Key : Map.OrderedType) = struct
  module Map = Map.Make (Key)
  type 'a t = 'a Map.t ref
  let create () = ref Map.empty
  let copy table = ref !table
  let clear table = table := Map.empty
  let is_empty table = Map.is_empty !table
  let length table = Map.cardinal !table
  let find_opt table key = Map.find_opt key !table
  let mem table key = Map.mem key !table
  let replace table key value = table := Map.add key value !table
  let remove table key = table := Map.remove key !table
  let filter_map_inplace f table = table := Map.filter_map f !table
  let iter f table = Map.iter f !table
  let to_seq table = Map.to_seq !table
end

module Strings = Table (String)
module Ids = Map.Make (Int64)
module Times = Map.Make (Float)
module Block_titles = Map.Make (Graph.Uuid)

type scope = Coverage_scope | Dates_scope of Worker.journal_day * Worker.journal_day | Roots_scope of string | Preview_scope of string * string
module Scopes = Table (struct type t = scope let compare = compare end)
type proofs = Paging.packed_receipt Scopes.t

type day_feed =
  { page : Projection.page
  ; entries : Projection.timeline_entry Rrbvec.t
  ; has_more_entries : bool
  ; continuation : Projection.block_cursor option
  }

type feed_scan =
  { root_session : int64
  ; root_from_day : int
  ; root_through_day : int
  ; root_proofs : proofs
  ; mutable root_retries : int
  ; root_reuse : bool
  ; root_generation : int64
  ; root_continued : bool
  ; root_start_day : int option
  ; root_before_day : int option
  ; root_source_cursor : Projection.feed_cursor option
  ; root_after_page : string option
  ; root_requested_root_limit : int
  ; root_requested_day_limit : int
  ; root_skipped_day : int option
  ; mutable root_date_boundary : int option
  ; mutable root_boundary_page : string option
  ; mutable root_skipped_page : string option
  ; mutable root_priority_active : bool
  ; mutable root_today_started : bool
  ; mutable root_today_done : bool
  ; mutable root_today_cursor : Worker_pure_data.journal_item Paging.cursor option
  ; root_publish_partial : bool
  ; root_consumed_by_page : int Strings.t
  ; mutable root_remaining : int
  ; mutable root_page_size : int
  ; mutable root_list_size : int
  ; mutable root_days : day_feed Rrbvec.t
  ; mutable root_queued : Projection.page Rrbvec.t
  ; mutable root_journal_cursor : Worker_pure_data.journal_item Paging.cursor option
  ; mutable root_journal_through : int
  ; mutable root_journal_boundary : int option
  ; root_journal_boundary_pages : unit Strings.t
  ; mutable root_date_retries : int
  ; mutable root_journals_done : bool
  }

type root_refresh =
  { refresh_session : int64
  ; refresh_work : int64
  ; refresh_proofs : proofs
  ; mutable refresh_retries : int
  ; mutable refresh_prefix : day_feed option
  ; refresh_prefix_limit : int
  ; refresh_limit : int
  ; mutable refresh_remaining : int
  ; mutable refresh_consumed : int
  ; mutable refresh_entries : Projection.timeline_entry Rrbvec.t
  ; refresh_anchor : (string * string) option
  ; mutable refresh_anchor_reached : bool
  }

type root_owner =
  | Feed_roots of feed_scan
  | Changed_roots of root_refresh

type root_batch =
  { root_owner : root_owner
  ; root_page_uuid : Graph.Uuid.t
  ; root_page : Projection.page
  ; root_epoch : int64
  ; root_limit : int
  ; root_cursor : Projection.root_cursor option
  ; root_next : Projection.root_cursor option
  ; root_members : Projection.tree_member Rrbvec.t
  ; root_proofs : proofs
  ; mutable root_pending_previews : int
  ; mutable root_preview_results : Projection.tree_member Rrbvec.t Rrbvec.t
  ; mutable root_preview_queue : (int * Projection.tree_member) list
  ; mutable root_batch_aborted : bool
  }

type root_preview =
  { preview_batch : root_batch
  ; preview_index : int
  ; preview_root : Projection.tree_member
  ; preview_members : Projection.tree_member Rrbvec.t
  ; preview_cursor : Worker_pure_data.child_member Paging.cursor option
  ; preview_limit : int
  }

type journal_request =
  { from_day : Worker.journal_day
  ; through_day : Worker.journal_day
  ; limit : int
  ; after : Worker_pure_data.journal_item Paging.cursor option
  }

type validation_action = Assemble of root_batch | Publish_feed of feed_scan | Window of {request_generation:int64; refresh:bool; filtered:bool}
type validation = { action : validation_action; proofs : (scope * Paging.packed_receipt) Rrbvec.t
  ; session : int64; epoch : int64 }

type pending_read =
  | Check of validation
  | Root_dates of feed_scan * journal_request
  | Root_today of feed_scan * journal_request
  | Root_tree of root_batch
  | Root_preview of root_preview

type failure_scope = Feed of int64 | Day of { day : int; request_generation : int64 } | Reconciliation
type work = Feed_work of int64 | Page_work of int64 | Window_work of int64
module Work = Map.Make (struct type t = work let compare = compare end)

type operation = { id : int64; work : work; scope : failure_scope; name : string }
type publication =
  | Refresh_started of int64
  | Loaded of { request_generation : int64; feed : Projection.feed; complete : bool }
  | Reconciled of { page : Projection.page; value : Projection.timeline_entry_page }
  | Failed of { scope : failure_scope; stale_cursor : bool; message : string; cause : Worker.error option }
type packet = Dates of Worker_pure_data.journal_item Seq.t | Roots of Worker_pure_data.tree_member Seq.t
  | Preview of Worker_pure_data.child_member Seq.t
type fragment = { page : Projection.page; members : Projection.tree_member Rrbvec.t
  ; entries : Projection.timeline_entry Rrbvec.t }
type context = { today : int option; time_context : (Projection.time_context, string) result }
type host_facts =
  { validate_session : Worker.session -> (unit, Worker.error) result
  ; context : unit -> context
  ; tag_titles : Graph.Uuid.t -> string list
  ; retained_anchor : page_id:string -> (string * string) option
  }

type completion =
  | Query_result : Worker.session option * 'a Worker.query * 'a -> completion
  | Read_failed of Logseq_db_worker.Error.code

type command =
  | Load_feed of { cursor : Projection.feed_cursor option; root_limit : int; day_limit : int; request_generation : int64 }
  | Load_day of { page : Projection.page; after : Projection.block_cursor option; limit : int; request_generation : int64 }
  | Refresh_initial of int64
  | Reconcile_page of { page : Projection.page; limit : int }
  | Set_filter of { tags : Graph.Uuid.t list; statuses : Graph.Uuid.t list; days : (int * int) option }
  | Validate_retained of { request_generation : int64; refresh : bool }
  | Complete of operation * completion
  | Superseded of operation
  | Abandon of operation
  | Retire of { pages : string Rrbvec.t; entries : (Projection.timeline_entry * Projection.timeline_entry option) Rrbvec.t }
  | Reset

type output_instruction =
  | Read : { maximum_items : int; operation : operation; query : 'a Worker.query } -> output_instruction
  | Observe_packet of packet
  | Remember_fragment of fragment
  | Retain_root_interest of Projection.page * int
  | Report of operation option * string * (string * Yojson.Safe.t) list
  | Publish of publication
  | Unhandled

type facts =
  { session_check : (unit, Worker.error) result option
  ; today : int option
  ; local_times : (Unix.tm, exn) result Times.t
  ; time_error : string option
  ; titles : string list Block_titles.t
  ; anchors : (string * (string * string) option) list
  }
type input_event = { command : command; facts : facts }

type turn =
  { now : unit -> int64
  ; validate_session : Worker.session -> (unit, Worker.error) result
  ; plan_read : 'a. maximum_items:int -> pending_read -> 'a Worker.query -> operation
  ; context : unit -> context
  ; tag_titles : Graph.Uuid.t -> string list
  ; retain_root_interest : Projection.page -> minimum_limit:int -> unit
  ; retained_anchor : page_id:string -> (string * string) option
  ; observe_packet : packet -> unit
  ; remember_fragment : fragment -> unit
  ; report : ?request:operation -> string -> (string * Yojson.Safe.t) list -> unit
  }
type t =
  { mutable tags : Graph.Uuid.t list
  ; mutable statuses : Graph.Uuid.t list
  ; mutable days : (int * int) option
  ; mutable initial_feed_spec : (int * int) option
  ; mutable first_preview_batch : bool
  ; mutable feed_session : int64
  ; mutable session : Worker.session option
  ; mutable owner : int64
  ; mutable window_epoch : int64
  ; mutable next_id : int64
  ; mutable pending : pending_read Ids.t Work.t
  ; retained : proofs
  ; retained_prefixes : day_feed Strings.t
  ; root_page_limits : int Strings.t
  ; root_page_epochs : int64 Strings.t
  ; root_page_counts : int Strings.t
  ; root_page_following_days : Projection.feed_cursor option Strings.t
  }
type transition = { next : t; effects : output_instruction list }
type config = unit
type init_error = |
let empty = Rrbvec.empty
let responses = Rrbvec.of_list
let feed_failure request_generation message = responses [Failed { scope = Feed request_generation; stale_cursor = false; message; cause=None }]
let day_failure ~day request_generation message = responses [Failed { scope = Day {day;request_generation}; stale_cursor = false; message; cause=None }]
let reject message = responses [Failed { scope = Reconciliation; stale_cursor = false; message; cause=None }]
let create () =
  { tags = []; statuses = []; days = None; initial_feed_spec = None
  ; first_preview_batch = true
  ; feed_session = 0L
  ; session = None
  ; owner = 0L
  ; window_epoch = 0L
  ; next_id = 1L
  ; pending = Work.empty
  ; retained = Scopes.create ()
  ; retained_prefixes = Strings.create ()
  ; root_page_limits = Strings.create ()
  ; root_page_epochs = Strings.create ()
  ; root_page_counts = Strings.create ()
  ; root_page_following_days = Strings.create ()
  }

let initial () = Ok (create ())

let copy_state t =
  { t with
    retained = Scopes.copy t.retained
  ; retained_prefixes = Strings.copy t.retained_prefixes
  ; root_page_limits = Strings.copy t.root_page_limits
  ; root_page_epochs = Strings.copy t.root_page_epochs
  ; root_page_counts = Strings.copy t.root_page_counts
  ; root_page_following_days = Strings.copy t.root_page_following_days
  }

let next_id t =
  let id = t.next_id in
  t.next_id <- Int64.succ id;
  id

let find_pending t operation =
  Option.bind (Work.find_opt operation.work t.pending) (Ids.find_opt operation.id)

let put_group t work group =
  t.pending <-
    if Ids.is_empty group then Work.remove work t.pending
    else Work.add work group t.pending

let forget t operation =
  Option.iter (fun group -> put_group t operation.work (Ids.remove operation.id group))
    (Work.find_opt operation.work t.pending)

let copy_group group =
  let shared copy =
    let copies = ref [] in
    fun original ->
      match List.find_opt (fun (old, _) -> old == original) !copies with
      | Some (_, fresh) -> fresh
      | None ->
        let fresh = copy original in
        copies := (original, fresh) :: !copies;
        fresh
  in
  let scan = shared (fun (scan : feed_scan) ->
    { scan with
      root_proofs = Scopes.copy scan.root_proofs
    ; root_consumed_by_page = Strings.copy scan.root_consumed_by_page
    ; root_journal_boundary_pages = Strings.copy scan.root_journal_boundary_pages
    })
  in
  let refresh = shared (fun r -> { r with refresh_proofs = Scopes.copy r.refresh_proofs }) in
  let batch = shared (fun (b : root_batch) ->
    { b with
      root_owner = (match b.root_owner with
        | Feed_roots s -> Feed_roots (scan s)
        | Changed_roots r -> Changed_roots (refresh r))
    ; root_proofs = Scopes.copy b.root_proofs
    })
  in
  Ids.map (function
    | Root_dates (s, params) -> Root_dates (scan s, params)
    | Root_today (s, params) -> Root_today (scan s, params)
    | Root_tree b -> Root_tree (batch b)
    | Root_preview p -> Root_preview { p with preview_batch = batch p.preview_batch }
    | Check check ->
      let action = match check.action with
        | Assemble b -> Assemble (batch b)
        | Publish_feed s -> Publish_feed (scan s)
        | Window _ as action -> action in
      Check { check with action }) group

let take t operation =
  match find_pending t operation with
  | None -> None
  | Some _ ->
    let group = copy_group (Work.find operation.work t.pending) in
    put_group t operation.work (Ids.remove operation.id group);
    Ids.find_opt operation.id group

let reset t =
  t.session <- None;
  t.pending <- Work.empty;
  t.owner <- Int64.succ t.owner;
  t.window_epoch <- Int64.succ t.window_epoch;
  Scopes.clear t.retained;
  Strings.clear t.retained_prefixes;
  Strings.clear t.root_page_limits;
  Strings.clear t.root_page_epochs;
  Strings.clear t.root_page_counts;
  Strings.clear t.root_page_following_days;
  t.initial_feed_spec <- None;
  t.feed_session <- Int64.succ t.feed_session
;;
let set_filter t ~tags ~statuses ~days =
  let tags = List.sort_uniq Graph.Uuid.compare tags in
  let statuses = List.sort_uniq Graph.Uuid.compare statuses in
  if t.tags <> tags || t.statuses <> statuses || t.days <> days then (
    reset t;
    t.tags <- tags;
    t.statuses <- statuses;
    t.days <- days)
;;

let has_membership_filter t = t.tags <> [] || t.statuses <> []

let timeline_uuid value =
  match Graph.Uuid.of_string value with
  | Ok uuid -> `String (Graph.Uuid.to_string uuid)
  | Error _ -> `String "invalid"
;;

let previous_journal_day day =
  if day <= 10101
  then 0
  else if day mod 100 > 1
  then day - 1
  else (
    let year = day / 10000 in
    let month = day / 100 mod 100 in
    let year, month = if month = 1 then year - 1, 12 else year, month - 1 in
    let last_day =
      match month with
      | 2 -> if year mod 4 = 0 && (year mod 100 <> 0 || year mod 400 = 0) then 29 else 28
      | 4 | 6 | 9 | 11 -> 30
      | _ -> 31
    in
    (year * 10000) + (month * 100) + last_day)
;;

let root_owner_current t = function
  | Feed_roots scan -> scan.root_session = t.feed_session
  | Changed_roots refresh -> refresh.refresh_session = t.owner
;;

let root_batch_current t batch =
  (not batch.root_batch_aborted)
  && root_owner_current t batch.root_owner
  && Strings.find_opt t.root_page_epochs batch.root_page.Projection.id
     = Some batch.root_epoch
;;

let scan_failure scan message =
  match scan.root_start_day with
  | None -> feed_failure scan.root_generation message
  | Some day -> day_failure ~day scan.root_generation message
;;

let root_failure batch message =
  batch.root_batch_aborted <- true;
  match batch.root_owner with
  | Feed_roots scan -> scan_failure scan message
  | Changed_roots _ -> reject message
;;

let make_root_batch t ~ports owner ~page_uuid (page : Projection.page) cursor limit =
  let limit = min limit Worker_pure_data.maximum_page_size in
  let limit = match owner with
    | Changed_roots refresh when refresh.refresh_prefix = None ->
      min limit (max 1 (refresh.refresh_prefix_limit - Rrbvec.length refresh.refresh_entries))
    | _ -> limit in
  (match owner with
   | Feed_roots scan when has_membership_filter t && scan.root_start_day = None -> ()
   | _ ->
     Strings.replace t.root_page_limits page.id (max limit (Option.value ~default:1 (Strings.find_opt t.root_page_limits page.id)));
     ports.retain_root_interest page ~minimum_limit:limit);
  let epoch = match Strings.find_opt t.root_page_epochs page.id with
    | Some epoch -> epoch
    | None -> let epoch = ports.now () in
      Strings.replace t.root_page_epochs page.id epoch; epoch in
  { root_owner = owner
  ; root_page_uuid = page_uuid
  ; root_page = page
  ; root_epoch = epoch
  ; root_limit = limit
  ; root_cursor = cursor
  ; root_next = None
  ; root_members = Rrbvec.empty
  ; root_proofs = Scopes.create ()
  ; root_pending_previews = 0
  ; root_preview_results = Rrbvec.empty
  ; root_preview_queue = []
  ; root_batch_aborted = false
  }
;;

let plan_root_batch t ~ports batch =
  let limit = batch.root_limit in
  let request =
    ports.plan_read
      (Root_tree batch)
      ~maximum_items:limit
      (Worker.Timeline_read
         { query = (if t.tags = [] && t.statuses = [] then Paging.roots ~page:batch.root_page_uuid
                    else Paging.roots_through_grandchildren ~page:batch.root_page_uuid ~tags:t.tags ~statuses:t.statuses)
         ; after = batch.root_cursor })
  in
  match batch.root_owner with
   | Feed_roots scan ->
     ports.report ~request
       "runtime-feed-tree-request"
       [ "requestGeneration", `String (Int64.to_string scan.root_generation)
       ; "target", timeline_uuid batch.root_page.id
       ; "day", `Int batch.root_page.day
       ; "limit", `Int limit
       ; "maximumDepth", `Int 0
       ; "hasContinuation", `Bool (Option.is_some batch.root_cursor)
       ; "kind", `String "roots"
       ]
   | Changed_roots _ -> ()
;;

let read_root_batch t ~ports owner (page:Projection.page) cursor limit =
  match Graph.Uuid.of_string page.id with
  | Error message -> Error message
  | Ok page_uuid -> Ok (make_root_batch t ~ports owner ~page_uuid page cursor limit |> plan_root_batch t ~ports)
;;

let continue_root_batch t ~ports owner page cursor limit =
  match read_root_batch t ~ports owner page cursor limit with
  | Ok () -> empty
  | Error message -> (match owner with Feed_roots scan -> scan_failure scan message | Changed_roots _ -> reject message)
;;

let scope_page = function Roots_scope id | Preview_scope (id, _) -> Some id | Dates_scope _ | Coverage_scope -> None
let drop_page t id =
  Strings.remove t.retained_prefixes id;
  Scopes.filter_map_inplace (fun scope proof ->
    if scope_page scope = Some id then None else Some proof) t.retained
;;

let retire t ~ports ~pages ~entries =
  let removed_pages = Hashtbl.create ~random:false (Rrbvec.length pages) in
  let changed_entries = Hashtbl.create ~random:false (Rrbvec.length entries) in
  Rrbvec.iter (fun id -> Hashtbl.replace removed_pages id ()) pages;
  Rrbvec.iter (fun ((old:Projection.timeline_entry),replacement) ->
    let same_page = Option.exists (fun (fresh:Projection.timeline_entry) ->
      Journal_model.page_id old.block = Journal_model.page_id fresh.block) replacement in
    if not same_page || Option.exists (fun (fresh:Projection.timeline_entry) ->
      old.child_summaries <> fresh.child_summaries) replacement then
      Hashtbl.replace changed_entries
        (Journal_model.page_id old.block,Journal_model.id old.block)
        (if same_page then replacement else None)) entries;
  if Hashtbl.length removed_pages > 0 || Hashtbl.length changed_entries > 0 then (
    let filter_proofs proofs = Scopes.filter_map_inplace (fun scope proof ->
      let removed = match scope with
        | Dates_scope _ | Coverage_scope -> false
        | Roots_scope page -> Hashtbl.mem removed_pages page
        | Preview_scope (page,root) -> Hashtbl.mem removed_pages page
            || Hashtbl.find_opt changed_entries (page,root) = Some None in
      if removed then None else Some proof) proofs in
    let filter_days days = Rrbvec.filter_map (fun (day:day_feed) ->
      if Hashtbl.mem removed_pages day.page.id then None else
      Some {day with entries=Rrbvec.filter_map (fun (entry:Projection.timeline_entry) ->
        match Hashtbl.find_opt changed_entries (day.page.id,Journal_model.id entry.block) with
        | None -> Some entry | Some replacement -> replacement) day.entries}) days in
    t.window_epoch <- Int64.succ t.window_epoch;
    filter_proofs t.retained;
    Rrbvec.iter (fun id ->
      Strings.remove t.retained_prefixes id;
      Strings.remove t.root_page_limits id;
      Strings.remove t.root_page_epochs id;
      Strings.remove t.root_page_counts id;
      Strings.remove t.root_page_following_days id) pages;
    Hashtbl.iter (fun (page,_) replacement ->
      if not (Hashtbl.mem removed_pages page) then (
        Strings.replace t.root_page_epochs page (ports.now ());
        if replacement = None then
          Option.iter (fun count -> Strings.replace t.root_page_counts page (max 0 (count-1)))
            (Strings.find_opt t.root_page_counts page))) changed_entries;
    Strings.filter_map_inplace (fun _ day ->
      Rrbvec.nth_opt (filter_days (Rrbvec.singleton day)) 0) t.retained_prefixes;
    let clean_scan (scan:feed_scan) =
      filter_proofs scan.root_proofs;
      scan.root_days <- filter_days scan.root_days;
      scan.root_queued <- Rrbvec.filter (fun (page:Projection.page) ->
        not (Hashtbl.mem removed_pages page.id)) scan.root_queued;
      Rrbvec.iter (Strings.remove scan.root_consumed_by_page) pages in
    let clean_batch batch = match batch.root_owner with
      | Feed_roots scan -> clean_scan scan
      | Changed_roots _ -> () in
    let work = Feed_work t.feed_session in
    Option.iter (fun group ->
      let group = copy_group group in
      Ids.iter (fun _ -> function
        | Root_dates (scan,_) | Root_today (scan,_) -> clean_scan scan
        | Root_tree batch | Root_preview {preview_batch=batch;_}
        | Check {action=Assemble batch;_} -> clean_batch batch
        | Check {action=Publish_feed scan;_} -> clean_scan scan
        | Check {action=Window _;_} -> ()) group;
      put_group t work group) (Work.find_opt work t.pending))
;;

let read_changed_roots t ~ports page limit =
  Strings.replace t.root_page_epochs page.Projection.id (ports.now ());
  drop_page t page.id;
  let target =
    max
      1
      (Option.value
         (Strings.find_opt t.root_page_counts page.Projection.id)
         ~default:limit)
  in
  let anchor = ports.retained_anchor ~page_id:page.id in
  read_root_batch t ~ports
    (Changed_roots
       { refresh_session = t.owner
       ; refresh_work = next_id t
       ; refresh_proofs = Scopes.create ()
       ; refresh_retries = 0
       ; refresh_prefix = None
       ; refresh_prefix_limit = Option.fold ~none:limit ~some:fst t.initial_feed_spec
       ; refresh_limit = limit
       ; refresh_remaining = target
       ; refresh_consumed = 0
       ; refresh_entries = Rrbvec.empty
       ; refresh_anchor = anchor
       ; refresh_anchor_reached = anchor = None
       })
    page
    None
    (min limit target)
;;

let dates_coverage_scope t =
  if t.tags = [] && t.statuses = [] then Paging.Root_membership
  else Paging.Root_and_descendant_membership
;;

let read_root_dates t ~ports scan =
  match Worker.journal_day scan.root_from_day,
        Worker.journal_day (min 99991231 scan.root_journal_through) with
  | Error error, _ | _, Error error -> scan_failure scan (Paging.error_message (Paging.Read_failed error))
  | Ok from_day, Ok through_day ->
  let params = {from_day;through_day;limit=scan.root_list_size;after=scan.root_journal_cursor} in
  let request =
    ports.plan_read
      (Root_dates (scan, params))
      ~maximum_items:params.limit
      (Worker.Timeline_read
         { query = Paging.dates ~coverage_scope:(dates_coverage_scope t) ~from_day:params.from_day ~through_day:params.through_day
         ; after = params.after })
  in
  ports.report ~request
    "runtime-feed-request"
    [ "requestGeneration", `String (Int64.to_string scan.root_generation)
    ; "beforeDay", Option.fold ~none:`Null ~some:(fun d -> `Int d) scan.root_before_day
    ; "dayLimit", `Int scan.root_list_size
    ; "rootRemaining", `Int scan.root_remaining
    ; "hasContinuation", `Bool (Option.is_some scan.root_journal_cursor)
    ; "kind", `String "date-catalog"
    ];
  empty
;;

let priority_catalog_done scan =
  if scan.root_today_started
  then scan.root_today_done
  else
    scan.root_journals_done
    ||
    match scan.root_skipped_day, scan.root_journal_boundary with
    | Some today, Some day -> day < today
    | _ -> false
;;

let finish_priority_if_drained scan =
  if scan.root_priority_active then
    match Rrbvec.nth_opt scan.root_queued 0 with
    | Some (page : Projection.page) when Some page.day = scan.root_skipped_day -> ()
    | _ when priority_catalog_done scan -> scan.root_priority_active <- false
    | _ -> ()
;;

let root_date_continuation scan =
  if Rrbvec.is_empty scan.root_queued && scan.root_journals_done
     && not (scan.root_today_started && not scan.root_today_done)
  then None
  else if scan.root_priority_active then
    Some
      Projection.
        { before_day = None
        ; skipped_day = scan.root_skipped_day
        ; after_page = scan.root_skipped_page
        }
  else
    Some
      Projection.
        { before_day = scan.root_date_boundary
        ; skipped_day = scan.root_skipped_day
        ; after_page = scan.root_boundary_page
        }
;;

let consume_page_boundary t scan (page : Projection.page) =
  if Some page.day = scan.root_skipped_day then
    scan.root_skipped_page <- Some page.id
  else (
    scan.root_date_boundary <- Some page.day;
    scan.root_boundary_page <- Some page.id);
  Strings.replace t.root_page_following_days page.id (root_date_continuation scan)
;;

let read_priority_today t ~ports scan =
  match scan.root_skipped_day with
  | None -> scan_failure scan "The priority date is unavailable."
  | Some today -> match Worker.journal_day today with
  | Error error -> scan_failure scan (Paging.error_message (Paging.Read_failed error))
  | Ok day ->
  scan.root_today_started <- true;
  let limit = max 1 scan.root_list_size in
  let params = { from_day = day; through_day = day; limit; after = scan.root_today_cursor } in
  let request =
    ports.plan_read
      (Root_today (scan, params))
      ~maximum_items:params.limit
      (Worker.Timeline_read
         { query = Paging.dates ~coverage_scope:(dates_coverage_scope t) ~from_day:params.from_day ~through_day:params.through_day
         ; after = params.after })
  in
  ports.report ~request
    "runtime-feed-request"
    [ "requestGeneration", `String (Int64.to_string scan.root_generation)
    ; "day", `Int today
    ; "dayLimit", `Int limit
    ; "rootRemaining", `Int scan.root_remaining
    ; "hasContinuation", `Bool (Option.is_some params.after)
    ; "kind", `String "priority-today"
    ];
  empty
;;

let root_feed_response ~ports scan complete =
  let days = scan.root_days in
  let slot_count = Rrbvec.fold_left
    (fun n (d:day_feed)->n+1+Rrbvec.length d.entries) 0 days in
  let feed : Projection.feed =
    { days = Rrbvec.to_list (Rrbvec.map (fun (d:day_feed)->Projection.
        {page=d.page;entries=Rrbvec.to_list d.entries;has_more_entries=d.has_more_entries;continuation=d.continuation}) days)
    ; slot_count
    ; continuation = root_date_continuation scan
    ; prioritized_day = scan.root_skipped_day
    } in
  ports.report "runtime-feed-result"
    [ "requestGeneration", `String (Int64.to_string scan.root_generation)
    ; "complete", `Bool complete
    ; "dayCount", `Int (Rrbvec.length days)
    ; "slotCount", `Int feed.slot_count
    ; "rootCount", `Int (feed.slot_count - Rrbvec.length days)
    ; "truncated", `Bool (Rrbvec.length days > 16 || feed.slot_count - Rrbvec.length days > 16)
    ; "pages", `List (Rrbvec.to_seq days |> Seq.take 16 |> Seq.map (fun (d:day_feed)->
        `Assoc ["page",timeline_uuid d.page.id;"day",`Int d.page.day;
          "rootCount",`Int (Rrbvec.length d.entries);"hasContinuation",`Bool d.has_more_entries]) |> List.of_seq)
    ; "roots", `List (Rrbvec.to_seq days |> Seq.flat_map (fun (d:day_feed)->Rrbvec.to_seq d.entries)
        |> Seq.take 16 |> Seq.map (fun (e:Projection.timeline_entry)->timeline_uuid (Journal_model.id e.block)) |> List.of_seq)
    ];
  Loaded {request_generation=scan.root_generation;feed;complete}
;;
let owner_proofs = function Feed_roots scan -> scan.root_proofs | Changed_roots refresh -> refresh.refresh_proofs
let merge_proofs into source = Scopes.iter (Scopes.replace into) source
let retained_page t id = Scopes.mem t.retained (Roots_scope id)
let has_retained t = not (Scopes.is_empty t.retained)
let validation_failure action message = match action with
  | Assemble batch -> root_failure batch message
  | Publish_feed scan -> scan_failure scan message
  | Window {request_generation;refresh;filtered=true} ->
    responses ((if refresh then [] else [Refresh_started request_generation]) @
      [Failed {scope=Feed request_generation;stale_cursor=false;message;cause=None}])
  | Window _ -> reject message

let check t ~ports action =
  let proofs = Scopes.copy t.retained in
  (match action with
   | Assemble batch -> merge_proofs proofs (owner_proofs batch.root_owner); merge_proofs proofs batch.root_proofs
   | Publish_feed scan -> merge_proofs proofs scan.root_proofs
   | Window _ -> ());
  if Scopes.length proofs > Paging.maximum_receipts then
    validation_failure action "The retained Timeline window exceeds the receipt budget."
  else
    let proofs = Scopes.to_seq proofs |> Rrbvec.of_seq in
    let _ = ports.plan_read ~maximum_items:1
      (Check {action;proofs;session=t.owner;epoch=t.window_epoch})
      (Worker.Timeline_check (Rrbvec.map snd proofs)) in
    empty
;;

let validate_retained t ~ports ~request_generation ~refresh =
  if not (has_retained t) then empty else (
    t.window_epoch <- Int64.succ t.window_epoch;
    check t ~ports (Window {request_generation;refresh;filtered=has_membership_filter t}))
;;

let rec next_feed_batch ?(verified=false) t ~ports scan =
  if not (root_owner_current t (Feed_roots scan))
  then empty
  else (
    finish_priority_if_drained scan;
    if scan.root_remaining = 0
    then (if verified then responses [root_feed_response ~ports scan true] else check t ~ports (Publish_feed scan))
    else if scan.root_priority_active then
      (match Rrbvec.nth_opt scan.root_queued 0 with
       | Some (page : Projection.page) when Some page.day = scan.root_skipped_day ->
         next_feed_pop ~verified t ~ports scan
       | _ when scan.root_today_started && not scan.root_today_done ->
         read_priority_today t ~ports scan
       | _ when scan.root_journal_through < scan.root_from_day ->
         scan.root_journals_done <- true;
         scan.root_priority_active <- false;
         next_feed_batch ~verified t ~ports scan
       | _ -> read_root_dates t ~ports scan)
    else next_feed_pop ~verified t ~ports scan)
and next_feed_pop ?(verified=false) t ~ports scan =
  match Rrbvec.pop_front scan.root_queued with
  | Some (page, rest) ->
    scan.root_queued <- rest;
    (match if scan.root_reuse then Strings.find_opt t.retained_prefixes page.id else None with
     | Some day when day.page.day = page.day && Rrbvec.length day.entries <= scan.root_remaining ->
       scan.root_remaining <- scan.root_remaining - Rrbvec.length day.entries;
       if not (Rrbvec.is_empty day.entries) then
         scan.root_days <- Rrbvec.push_back scan.root_days {day with page};
       consume_page_boundary t scan page;
       next_feed_batch t ~ports scan
     | _ -> continue_root_batch t ~ports (Feed_roots scan) page None
         (min scan.root_page_size scan.root_remaining))
  | None when scan.root_journals_done -> if verified then responses [root_feed_response ~ports scan true] else check t ~ports (Publish_feed scan)
  | None when scan.root_journal_through < scan.root_from_day ->
    scan.root_journals_done <- true;
    if not (has_retained t) then responses [root_feed_response ~ports scan true] else check t ~ports (Publish_feed scan)
  | None -> read_root_dates t ~ports scan
;;

let complete_verified_batch t ~ports batch =
  if not (root_batch_current t batch)
  then empty
  else (
    match (ports.context ()).time_context with
    | Error message -> root_failure batch message
    | Ok time_context ->
      (match
         Projection.timeline_entry_page
           ?root_continuation:batch.root_next
           ~tag_titles:ports.tag_titles
           ~page:batch.root_page
           ~time_context
           Graph.{ items = Rrbvec.to_list batch.root_members; continuation = None }
       with
       | Error message -> root_failure batch message
       | Ok projected ->
         (match batch.root_owner with
          | Changed_roots _ -> ()
          | Feed_roots scan ->
            consume_page_boundary t scan batch.root_page);
         ports.remember_fragment { page = batch.root_page
           ; members = batch.root_members
           ; entries = Rrbvec.of_list projected.entries };
         let consumed =
           Rrbvec.fold_left
             (fun n (m : Projection.tree_member) -> if m.depth = 0 then n + 1 else n)
             0
             batch.root_members
         in
         (match batch.root_owner with
          | Feed_roots scan ->
            let previous =
              if batch.root_cursor = None
              then 0
              else
                Option.value
                  (Strings.find_opt scan.root_consumed_by_page batch.root_page.id)
                  ~default:0
            in
            let consumed = previous + consumed in
            Strings.replace scan.root_consumed_by_page batch.root_page.id consumed;
            let retained =
              Option.value
                (Strings.find_opt t.root_page_counts batch.root_page.id)
                ~default:0
            in
            Strings.replace
              t.root_page_counts
              batch.root_page.id
              (if batch.root_next = None then consumed else max retained consumed)
          | Changed_roots _ -> ());
         (match batch.root_owner with
          | Changed_roots refresh ->
            refresh.refresh_remaining <- refresh.refresh_remaining - consumed;
            refresh.refresh_consumed <- refresh.refresh_consumed + consumed;
            refresh.refresh_entries
            <- Rrbvec.append_list refresh.refresh_entries projected.entries;
            if refresh.refresh_prefix = None &&
               (Rrbvec.length refresh.refresh_entries >= refresh.refresh_prefix_limit || batch.root_next = None) then
              refresh.refresh_prefix <- Some {page=batch.root_page;entries=refresh.refresh_entries;
                has_more_entries=Option.is_some projected.continuation;continuation=projected.continuation};
            Rrbvec.iter
              (fun (m : Projection.tree_member) ->
                 if
                   m.depth = 0
                   && Option.fold
                        ~none:true
                        ~some:(fun key ->
                          compare (m.block.order, Graph.Uuid.to_string m.block.uuid) key
                          >= 0)
                        refresh.refresh_anchor
                 then refresh.refresh_anchor_reached <- true)
              batch.root_members;
            (match batch.root_next with
             | Some cursor
               when refresh.refresh_remaining > 0
                    || (not refresh.refresh_anchor_reached)
                    || Rrbvec.is_empty refresh.refresh_entries ->
               if Some cursor = batch.root_cursor
               then root_failure batch "The refresh cursor did not advance."
               else
                 continue_root_batch t ~ports batch.root_owner batch.root_page (Some cursor)
                   (if refresh.refresh_remaining>0 then min batch.root_limit refresh.refresh_remaining else 1)
             | None | Some _ ->
               Strings.replace
                 t.root_page_counts
                 batch.root_page.id
                 refresh.refresh_consumed;
               Option.iter (fun prefix -> Strings.replace t.retained_prefixes batch.root_page.id prefix)
                 refresh.refresh_prefix;
               responses
                 [ Reconciled
                        { page = batch.root_page
                        ; value =
                            { projected with
                              entries = Rrbvec.to_list refresh.refresh_entries
                            }
                        }
                 ])
          | Feed_roots scan ->
            let previous =
              Rrbvec.find_opt
                (fun (d : day_feed) -> d.page.id = batch.root_page.id)
                scan.root_days
            in
            let old =
              Option.fold
                ~none:Rrbvec.empty
                ~some:(fun (d : day_feed) -> d.entries)
                previous
            in
            let old_ids =
              Rrbvec.map
                (fun (e : Projection.timeline_entry) -> Journal_model.id e.block)
                old
            in
            let added =
              Rrbvec.filter
                (fun (e : Projection.timeline_entry) ->
                   not (Rrbvec.exists (String.equal (Journal_model.id e.block)) old_ids))
                (Rrbvec.of_list projected.entries)
            in
            scan.root_remaining <- scan.root_remaining - Rrbvec.length added;
            let day : day_feed =
              { page = batch.root_page
              ; entries = Rrbvec.append old added
              ; has_more_entries = Option.is_some projected.continuation
              ; continuation = projected.continuation
              }
            in
            if scan.root_start_day = None || not (Strings.mem t.retained_prefixes batch.root_page.id) then
              Strings.replace t.retained_prefixes batch.root_page.id day;
            scan.root_days
            <- (match previous with
                | None when Rrbvec.is_empty day.entries && scan.root_start_day = None -> scan.root_days
                | None -> Rrbvec.push_back scan.root_days day
                | Some _ ->
                  Rrbvec.map
                    (fun (d : day_feed) ->
                       if d.page.id = day.page.id then day else d)
                    scan.root_days);
            let next =
              match batch.root_next with
              | Some cursor when scan.root_remaining > 0 ->
                if Some cursor = batch.root_cursor
                then root_failure batch "The root cursor did not advance."
                else
                  continue_root_batch t ~ports batch.root_owner batch.root_page (Some cursor)
                    (min scan.root_page_size scan.root_remaining)
              | None | Some _ -> next_feed_batch ~verified:true t ~ports scan
            in
            if Rrbvec.is_empty next && scan.root_publish_partial && not (Rrbvec.is_empty scan.root_days)
            then Rrbvec.singleton (root_feed_response ~ports scan false)
            else next)))
;;

let read_root_preview t ~ports preview =
  let parent = preview.preview_root.block.uuid in
  let query = if t.tags = [] && t.statuses = [] then Paging.preview_children ~parent
    else Paging.filtered_preview_children ~parent in
  let request =
    ports.plan_read
      (Root_preview preview)
      ~maximum_items:preview.preview_limit
      (Worker.Timeline_read
         { query
         ; after = preview.preview_cursor })
  in
  match preview.preview_batch.root_owner with
   | Feed_roots scan ->
     ports.report ~request
       "runtime-feed-tree-request"
       [ "requestGeneration", `String (Int64.to_string scan.root_generation)
       ; "target", `String (Graph.Uuid.to_string preview.preview_root.block.uuid)
       ; "day", `Int preview.preview_batch.root_page.day
       ; "limit", `Int preview.preview_limit
       ; "hasContinuation", `Bool (Option.is_some preview.preview_cursor)
       ; "kind", `String "child-preview"
       ]
   | Changed_roots _ -> ()
;;

let start_root_previews t ~ports batch todo =
  if not (root_batch_current t batch)
  then empty
  else (
    let count = Rrbvec.length todo in
    if count = 0
    then check t ~ports (Assemble batch)
    else (
      batch.root_pending_previews <- count;
      batch.root_preview_results <- Rrbvec.init count (fun _ -> Rrbvec.empty);
      let indexed =
        Rrbvec.to_seq todo |> Seq.mapi (fun index root -> index, root) |> List.of_seq
      in
      let rec split n acc = function
        | rest when n <= 0 -> List.rev acc, rest
        | [] -> List.rev acc, []
        | head :: tail -> split (n - 1) (head :: acc) tail
      in
      let preview_window =
        match batch.root_owner with
        | Feed_roots { root_publish_partial = true; _ } when t.first_preview_batch -> 30
        | Feed_roots _ | Changed_roots _ -> 8
      in
      t.first_preview_batch <- false;
      let initial, queued = split preview_window [] indexed in
      batch.root_preview_queue <- queued;
      List.iter
        (fun (index, root) ->
          read_root_preview t ~ports
            { preview_batch = batch
            ; preview_index = index
            ; preview_root = root
            ; preview_members = Rrbvec.empty
            ; preview_cursor = None
            ; preview_limit = 3
            })
        initial;
      empty))
;;

let start_feed_scan t ~ports ~cursor ~root_limit ~day_limit ~request_generation ?(reuse=false) ?after () =
  let before_day = Option.bind cursor (fun c -> c.Projection.before_day) in
  let cursor_skipped_day = Option.bind cursor (fun c -> c.Projection.skipped_day) in
  let after_page =
    match Option.bind cursor (fun c -> c.Projection.after_page) with
    | None -> Ok None
    | Some value ->
      (match Graph.Uuid.of_string value with
       | Ok uuid -> Ok (Some (Graph.Uuid.to_string uuid))
       | Error message -> Error message)
  in
  let start_day = Option.map (fun ((page : Projection.page), _) -> page.day) after in
  let from_day, through_day = Option.value t.days ~default:(10101, 99991231) in
  if from_day > through_day || Result.is_error (Worker.journal_day from_day)
     || Result.is_error (Worker.journal_day through_day)
  then feed_failure request_generation "The Timeline date range is invalid."
  else if root_limit <= 0 || day_limit <= 0
  then (
    match start_day with
    | None ->
      feed_failure request_generation "The root and date packet limits must be positive."
    | Some day -> day_failure ~day request_generation "The root limit must be positive.")
  else if Option.exists (fun (_,cursor) -> Option.exists (fun cursor ->
      match cursor.Projection.protocol_cursor with
        | Some (Projection.Child_cursor _) -> true
        | Some (Projection.Root_tree_cursor _) | None -> false) cursor) after
  then (match start_day with
    | Some day -> day_failure ~day request_generation "A Detail child cursor cannot continue Timeline roots."
    | None -> feed_failure request_generation "A Detail child cursor cannot continue Timeline roots.")
  else if Option.exists (fun day -> Result.is_error (Worker.journal_day day)) before_day
  then (
    match start_day with
    | None -> feed_failure request_generation "The date continuation boundary is invalid."
    | Some day -> day_failure ~day request_generation "The date continuation boundary is invalid.")
  else if Option.exists (fun day -> Result.is_error (Worker.journal_day day)) cursor_skipped_day
  then (
    match start_day with
    | None -> feed_failure request_generation "The date continuation boundary is invalid."
    | Some day -> day_failure ~day request_generation "The date continuation boundary is invalid.")
  else if (match after_page with
      | Error _ -> true
      | Ok (Some _) when before_day = None && cursor_skipped_day = None -> true
      | Ok _ -> false)
  then (
    match start_day with
    | None -> feed_failure request_generation "The page continuation boundary is invalid."
    | Some day -> day_failure ~day request_generation "The page continuation boundary is invalid.")
  else (
    let after_page =
      match after_page with
      | Ok (Some value) -> Some value
      | Ok None -> None
      | Error _ -> assert false
    in
    t.feed_session <- Int64.succ t.feed_session;
    t.window_epoch <- Int64.succ t.window_epoch;
    let appended_coverage =
      if Option.is_some cursor || Option.exists (fun (_, cursor) -> Option.is_some cursor) after
      then Scopes.find_opt t.retained Coverage_scope else None in
    Scopes.filter_map_inplace (fun scope proof -> match scope with
      | Coverage_scope -> appended_coverage
      | Dates_scope _ -> None | _ -> Some proof) t.retained;
    if cursor = None && after = None
    then t.initial_feed_spec <- Some (root_limit, day_limit);
    let skipped_day =
      match cursor, after with
      | Some _, _ -> cursor_skipped_day
      | None, None ->
        Option.bind (ports.context ()).today (fun day ->
          if day >= from_day && day <= through_day then Some day else None)
      | None, Some _ -> None
    in
    let priority_active =
      let skipped_in_range =
        Option.exists (fun day -> day >= from_day && day <= through_day) skipped_day
      in
      match cursor, after with
      | None, None -> skipped_in_range
      | Some c, _ ->
        c.Projection.before_day = None
        && skipped_in_range
        && Option.is_some after_page
      | None, Some _ -> false
    in
    let scan =
      { root_session = t.feed_session
      ; root_from_day = from_day
      ; root_through_day = through_day
      ; root_proofs = Scopes.create ()
      ; root_retries = 0
      ; root_reuse = reuse && not (has_membership_filter t)
      ; root_generation = request_generation
      ; root_continued = Option.exists (fun (_, cursor) -> Option.is_some cursor) after
      ; root_start_day = start_day
      ; root_before_day = before_day
      ; root_source_cursor = cursor
      ; root_after_page = after_page
      ; root_requested_root_limit = root_limit
      ; root_requested_day_limit = day_limit
      ; root_skipped_day = skipped_day
      ; root_date_boundary = before_day
      ; root_boundary_page = (if Option.is_some before_day then after_page else None)
      ; root_skipped_page = (if before_day = None && Option.is_some skipped_day then after_page else None)
      ; root_priority_active = priority_active
      ; root_today_started = false
      ; root_today_done = false
      ; root_today_cursor = None
      ; root_publish_partial = cursor = None && after = None
      ; root_consumed_by_page = Strings.create ()
      ; root_remaining = root_limit
      ; root_page_size = min root_limit Worker_pure_data.maximum_page_size
      ; root_list_size = min day_limit Worker_pure_data.maximum_page_size
      ; root_days = Rrbvec.empty
      ; root_queued = Rrbvec.empty
      ; root_journal_cursor = None
      ; root_journal_through =
          min through_day
            (match before_day with
             | Some day when Option.is_some after_page -> day
             | Some day -> previous_journal_day day
             | None -> through_day)
      ; root_journal_boundary = None
      ; root_journal_boundary_pages = Strings.create ()
      ; root_date_retries = 0
      ; root_journals_done = after <> None && cursor = None
      }
    in
    match after with
    | None ->
      if scan.root_priority_active && scan.root_before_day = None && Option.is_some scan.root_after_page
      then read_priority_today t ~ports scan
      else next_feed_batch t ~ports scan
    | Some (page, cursor) ->
      if Option.is_some cursor
      then
        Strings.replace
          scan.root_consumed_by_page
          page.id
          (Option.value (Strings.find_opt t.root_page_counts page.id) ~default:0);
      continue_root_batch t ~ports (Feed_roots scan) page
        (Option.bind cursor (fun c -> match c.Projection.protocol_cursor with
          | Some (Projection.Root_tree_cursor cursor)->Some cursor
          | Some (Projection.Child_cursor _) | None->None))
        scan.root_page_size)
;;
let superseded_root_batch t ~ports batch =
  match batch.root_owner with
  | Feed_roots scan when (not batch.root_batch_aborted)
                         && root_owner_current t batch.root_owner
                         && Strings.mem t.root_page_limits batch.root_page.id ->
    batch.root_batch_aborted <- true;
    (match scan.root_start_day with
     | None ->
       start_feed_scan t ~ports ~cursor:scan.root_source_cursor
         ~root_limit:scan.root_requested_root_limit
         ~day_limit:scan.root_requested_day_limit
         ~request_generation:scan.root_generation ()
     | Some day ->
       responses
         [ Failed { scope = Day { day; request_generation = scan.root_generation };
                   stale_cursor = true; cause=None; message = "The root read was superseded by a refresh." }
         ])
  | Feed_roots _ | Changed_roots _ -> empty
;;

let receive_root_tree t ~ports batch (packet : Worker_pure_data.tree_member Paging.packet) =
  let items = packet.items in
  let next_cursor = match packet.next with Paging.End -> None | More cursor -> Some cursor in
  if not (root_batch_current t batch) then empty
  else if Rrbvec.exists (fun (m : Worker_pure_data.tree_member) ->
    m.depth <> 0 || Graph.Uuid.to_string m.value.block.page <> batch.root_page.id
    || Graph.Uuid.to_string m.value.block.parent <> batch.root_page.id) items
  then root_failure batch "The root query returned a foreign or nested block."
  else if Rrbvec.length items > batch.root_limit
  then root_failure batch "The root packet exceeded its requested item budget."
  else if next_cursor <> None && next_cursor = batch.root_cursor
  then root_failure batch "The root cursor did not advance."
  else (
    Scopes.replace batch.root_proofs (Roots_scope batch.root_page.id) (Paging.Receipt packet.receipt);
    let members = Rrbvec.map (fun (m : Worker_pure_data.tree_member) ->
      Projection.{block=m.value.block;revision=m.revision;depth=0}) items in
    match (ports.context ()).time_context with
    | Error message -> root_failure batch message
    | Ok time_context ->
      match Projection.timeline_entry_page ~tag_titles:ports.tag_titles ~page:batch.root_page
        ~time_context Graph.{items=Rrbvec.to_list members;continuation=None} with
      | Error message -> root_failure batch message
      | Ok projected ->
        let ids = List.map (fun (e : Projection.timeline_entry) -> Journal_model.id e.block) projected.entries in
        let todo = Rrbvec.filter (fun (m : Projection.tree_member) ->
          List.mem (Graph.Uuid.to_string m.block.uuid) ids) members in
        match batch.root_owner with
        | Feed_roots scan when has_membership_filter t && Rrbvec.is_empty todo
            && scan.root_start_day = None
            && not (Rrbvec.exists (fun (day : day_feed) -> day.page.id = batch.root_page.id) scan.root_days) ->
          (match next_cursor with
           | Some cursor -> continue_root_batch t ~ports batch.root_owner batch.root_page (Some cursor) batch.root_limit
           | None ->
             if not (retained_page t batch.root_page.id) then
               Strings.remove t.root_page_epochs batch.root_page.id;
             consume_page_boundary t scan batch.root_page;
             next_feed_batch t ~ports scan)
        | _ ->
          if has_membership_filter t && not (Rrbvec.is_empty todo) then (
            let id = batch.root_page.id in
            Strings.replace t.root_page_limits id (max batch.root_limit
              (Option.value ~default:1 (Strings.find_opt t.root_page_limits id)));
            ports.retain_root_interest batch.root_page ~minimum_limit:batch.root_limit);
          start_root_previews t ~ports
          {batch with root_members=members;root_next=next_cursor} todo)
;;

let receive_root_preview t ~ports preview (packet : Worker_pure_data.child_member Paging.packet) =
  let parent = preview.preview_root.block.uuid in
  let items = packet.items in
  let next_cursor = match packet.next with Paging.End -> None | More cursor -> Some cursor in
  let batch = preview.preview_batch in
  if not (root_batch_current t batch)
  then empty
  else if
    (not (Graph.Uuid.equal parent preview.preview_root.block.uuid))
    || Rrbvec.exists
         (fun (m : Worker_pure_data.child_member) ->
            (not (Graph.Uuid.equal m.value.block.parent parent))
            || Graph.Uuid.to_string m.value.block.page <> batch.root_page.id)
         items
  then root_failure batch "The preview query returned a foreign child."
  else if Rrbvec.length items > preview.preview_limit then
    root_failure batch "The preview packet exceeded its requested item budget."
  else (
    Scopes.replace batch.root_proofs
      (Preview_scope (batch.root_page.id, Graph.Uuid.to_string parent)) (Paging.Receipt packet.receipt);
    let members =
      Rrbvec.append preview.preview_members
        (Rrbvec.map
          (fun (m : Worker_pure_data.child_member) ->
             Projection.{ block = m.value.block; revision = m.revision; depth = 1 })
          items)
    in
    match (ports.context ()).time_context with
    | Error message -> root_failure batch message
    | Ok time_context ->
      (match
         Projection.timeline_entry_page
           ~page:batch.root_page
           ~time_context
           Graph.{ items = Rrbvec.to_list (Rrbvec.push_front members preview.preview_root); continuation = None }
       with
       | Error message -> root_failure batch message
       | Ok projected ->
         let summaries =
           match projected.entries with
           | [] -> []
           | e :: _ -> e.child_summaries
         in
         let count = List.length summaries in
         let selected =
           Rrbvec.filter
             (fun (m : Projection.tree_member) ->
                List.exists
                  (fun (c : Projection.child_summary) ->
                     c.block_id = Graph.Uuid.to_string m.block.uuid)
                  summaries)
             members
         in
         if count < 3 && Option.is_some next_cursor
         then
           if next_cursor = preview.preview_cursor
           then root_failure batch "The child cursor did not advance."
           else (
             read_root_preview t ~ports
               { preview with preview_members = selected; preview_cursor = next_cursor };
             empty)
         else (
           batch.root_preview_results <-
             Rrbvec.set batch.root_preview_results preview.preview_index selected;
           batch.root_pending_previews <- batch.root_pending_previews - 1;
           if batch.root_pending_previews = 0
           then (
             let all_members =
               Rrbvec.fold_left Rrbvec.append batch.root_members batch.root_preview_results
             in
             check t ~ports (Assemble { batch with root_members = all_members }))
           else (
             match batch.root_preview_queue with
             | [] -> empty
             | (next_index, next_root) :: rest ->
               batch.root_preview_queue <- rest;
               read_root_preview t ~ports
                 { preview_batch = batch
                 ; preview_index = next_index
                 ; preview_root = next_root
                 ; preview_members = Rrbvec.empty
                 ; preview_cursor = None
                 ; preview_limit = 3
                 };
               empty))))
;;

let stale_continuation scan =
  responses [Failed {scope=Day {day=Option.get scan.root_start_day;
    request_generation=scan.root_generation};stale_cursor=true;cause=None;
    message="The retained Timeline continuation changed. Reload the day."}]
;;

let restart_batch t ~ports batch =
  batch.root_batch_aborted <- true;
  let proofs = owner_proofs batch.root_owner in
  Scopes.filter_map_inplace (fun scope proof ->
    if scope_page scope = Some batch.root_page.id then None else Some proof) proofs;
  drop_page t batch.root_page.id;
  match batch.root_owner with
  | Feed_roots scan ->
    if scan.root_continued then stale_continuation scan
    else if scan.root_retries >= 2 then root_failure batch "Timeline roots changed repeatedly during assembly."
    else (
      scan.root_retries <- scan.root_retries + 1;
      let previous = Rrbvec.fold_left (fun n (day:day_feed) ->
        if day.page.id = batch.root_page.id then n + Rrbvec.length day.entries else n) 0 scan.root_days in
      scan.root_remaining <- scan.root_remaining + previous;
      scan.root_days <- Rrbvec.filter (fun (day:day_feed) -> day.page.id <> batch.root_page.id) scan.root_days;
      Strings.remove scan.root_consumed_by_page batch.root_page.id;
      continue_root_batch t ~ports batch.root_owner batch.root_page None
        (min scan.root_page_size scan.root_remaining))
  | Changed_roots refresh ->
    if refresh.refresh_retries >= 2 then root_failure batch "Timeline roots changed repeatedly during reconciliation."
    else (
      refresh.refresh_retries <- refresh.refresh_retries + 1;
      refresh.refresh_remaining <- refresh.refresh_remaining + refresh.refresh_consumed;
      refresh.refresh_consumed <- 0;
      refresh.refresh_entries <- Rrbvec.empty;
      refresh.refresh_prefix <- None;
      refresh.refresh_anchor_reached <- refresh.refresh_anchor = None;
      continue_root_batch t ~ports batch.root_owner batch.root_page None
        (min refresh.refresh_limit refresh.refresh_remaining))
;;

let restart_dates t ~ports scan =
  if scan.root_continued then stale_continuation scan
  else if scan.root_retries >= 2 then scan_failure scan "Timeline dates changed repeatedly during assembly."
  else (
    scan.root_retries <- scan.root_retries + 1;
    Scopes.clear scan.root_proofs;
    Strings.clear scan.root_consumed_by_page;
    Scopes.filter_map_inplace (fun scope proof -> match scope with Dates_scope _ | Coverage_scope -> None | _ -> Some proof) t.retained;
    scan.root_days <- Rrbvec.empty;
    scan.root_queued <- Rrbvec.empty;
    scan.root_remaining <- scan.root_requested_root_limit;
    scan.root_date_boundary <- scan.root_before_day;
    scan.root_boundary_page <- (if Option.is_some scan.root_before_day then scan.root_after_page else None);
    scan.root_skipped_page <-
      (if scan.root_before_day = None && Option.is_some scan.root_skipped_day
       then scan.root_after_page else None);
    let skipped_in_range =
      Option.exists
        (fun day -> day >= scan.root_from_day && day <= scan.root_through_day)
        scan.root_skipped_day
    in
    scan.root_priority_active <-
      (match scan.root_source_cursor with
       | None ->
         scan.root_start_day = None && skipped_in_range
       | Some c ->
         c.Projection.before_day = None
         && skipped_in_range
         && Option.is_some scan.root_after_page);
    scan.root_today_started <- false;
    scan.root_today_done <- false;
    scan.root_today_cursor <- None;
    scan.root_journal_cursor <- None;
    scan.root_journal_through <-
      min scan.root_through_day
        (match scan.root_before_day with
         | Some day when Option.is_some scan.root_after_page -> day
         | Some day -> previous_journal_day day
         | None -> scan.root_through_day);
    scan.root_journal_boundary <- None;
    Strings.clear scan.root_journal_boundary_pages;
    scan.root_journals_done <- false;
    if scan.root_priority_active && scan.root_before_day = None && Option.is_some scan.root_after_page
    then read_priority_today t ~ports scan
    else read_root_dates t ~ports scan)
;;

let with_coverage t ~ports scan receipt accept =
  if not (has_membership_filter t) then accept () else
  match Paging.coverage receipt with
  | None -> scan_failure scan "Filtered Timeline read returned no coverage witness."
  | Some proof ->
    let previous = match Scopes.find_opt scan.root_proofs Coverage_scope with
      | Some _ as previous -> previous
      | None -> Scopes.find_opt t.retained Coverage_scope in
    match previous with
    | Some old when not (Paging.equal_coverage proof old) ->
      if scan.root_continued then stale_continuation scan
      else if Option.is_some scan.root_source_cursor then
        let output = start_feed_scan t ~ports ~cursor:None
          ~root_limit:scan.root_requested_root_limit ~day_limit:scan.root_requested_day_limit
          ~request_generation:scan.root_generation () in
        Rrbvec.push_front output (Refresh_started scan.root_generation)
      else restart_dates t ~ports scan
    | _ -> Scopes.replace scan.root_proofs Coverage_scope proof; accept ()
;;

let operation_failure operation message = match operation with
  | Root_dates (scan, _) | Root_today (scan, _) -> scan_failure scan message
  | Root_tree batch | Root_preview {preview_batch=batch;_} -> root_failure batch message
  | Check validation -> validation_failure validation.action message
;;

let with_worker_cause error output =
  Rrbvec.map (function
    | Failed failure -> Failed {failure with cause=Some error}
    | publication -> publication) output
;;

let paging_failure failure error =
  let output = failure (Paging.error_message error) in
  match error with Paging.Read_failed cause -> with_worker_cause cause output | _ -> output
;;

let paging_error t ~ports operation error =
  match error with
  | Paging.Invalidated Scope_changed ->
    (match operation with
     | Root_dates (scan, _) | Root_today (scan, _) -> restart_dates t ~ports scan
     | Root_tree batch | Root_preview {preview_batch=batch;_} -> restart_batch t ~ports batch
     | Check _ -> operation_failure operation (Paging.error_message error))
  | Paging.Invalidated Owner_changed ->
    reset t;
    operation_failure operation (Paging.error_message error)
  | _ -> paging_failure (operation_failure operation) error
;;

let receive_check t ~ports validation (checked : Paging.check) =
  if Rrbvec.length checked.results <> Rrbvec.length validation.proofs then
    validation_failure validation.action "The Timeline check returned a different receipt count."
  else
    let invalid = Rrbvec.fold_left (fun (index, failures) result ->
      let scope, _ = Rrbvec.nth validation.proofs index in
      index+1, (match result with Ok () -> failures | Error error -> Rrbvec.push_back failures (scope,error)))
      (0,Rrbvec.empty) checked.results |> snd in
    if Rrbvec.is_empty invalid then (
      Rrbvec.iter (fun (scope,proof) -> Scopes.replace t.retained scope proof) validation.proofs;
      match validation.action with
      | Assemble batch ->
        merge_proofs (owner_proofs batch.root_owner) batch.root_proofs;
        complete_verified_batch t ~ports batch
      | Publish_feed scan -> responses [root_feed_response ~ports scan true]
      | Window {request_generation;refresh;_} ->
        if refresh then Option.fold ~none:empty ~some:(fun (root_limit,day_limit) ->
          start_feed_scan t ~ports ~cursor:None ~root_limit ~day_limit ~request_generation ~reuse:true ()) t.initial_feed_spec
        else empty)
    else if Rrbvec.exists (fun (_,error) -> error = Paging.Invalidated Paging.Owner_changed) invalid then (
      reset t;
      validation_failure validation.action (Paging.error_message (Paging.Invalidated Owner_changed)))
    else
      match Rrbvec.find_opt (fun (_,error) -> error <> Paging.Invalidated Paging.Scope_changed) invalid with
      | Some (_,error) ->
        paging_failure (validation_failure validation.action) error
      | None ->
        let dates_changed = Rrbvec.exists (fun (scope,_) -> match scope with Dates_scope _ | Coverage_scope -> true | _ -> false) invalid in
        let pages = Hashtbl.create ~random:false 8 in
        Rrbvec.iter (fun (scope,_) ->
          Scopes.remove t.retained scope;
          Option.iter (fun id -> Hashtbl.replace pages id ()) (scope_page scope)) invalid;
        let current_page = match validation.action with
          | Assemble batch -> Some batch.root_page.id | _ -> None in
        let scan_sibling_changed = match validation.action with
          | Assemble {root_owner=Feed_roots scan;_} ->
            Rrbvec.exists (fun (day:day_feed) -> Hashtbl.mem pages day.page.id) scan.root_days
          | _ -> false in
        let coverage_changed = Rrbvec.exists (fun (scope,_) -> scope = Coverage_scope) invalid in
        if not coverage_changed then Hashtbl.to_seq_keys pages |> Seq.iter (fun id ->
          if current_page <> Some id then (
            let day = Strings.find_opt t.retained_prefixes id in
            drop_page t id;
            let accumulated = match validation.action with
              | Assemble {root_owner=Feed_roots scan;_} ->
                Rrbvec.exists (fun (day:day_feed) -> day.page.id = id) scan.root_days
              | _ -> false in
            if not (scan_sibling_changed && accumulated) then
              Option.iter (fun (day:day_feed) -> ignore (read_changed_roots t ~ports day.page
                (Option.value ~default:1 (Strings.find_opt t.root_page_limits id)))) day));
        match validation.action with
         | Assemble batch ->
           if dates_changed || scan_sibling_changed then (match batch.root_owner with
             | Feed_roots scan -> restart_dates t ~ports scan
             | Changed_roots _ -> restart_batch t ~ports batch)
           else if Hashtbl.mem pages batch.root_page.id then restart_batch t ~ports batch
           else check t ~ports (Assemble batch)
         | Publish_feed scan -> restart_dates t ~ports scan
         | Window {request_generation;refresh;_} ->
           if coverage_changed then
             Option.fold ~none:empty ~some:(fun (root_limit,day_limit) ->
               let output = start_feed_scan t ~ports ~cursor:None ~root_limit ~day_limit ~request_generation () in
               if refresh then output else
                 Rrbvec.push_front output (Refresh_started request_generation)) t.initial_feed_spec
           else if dates_changed || refresh then
             Option.fold ~none:empty ~some:(fun (root_limit,day_limit) ->
               start_feed_scan t ~ports ~cursor:None ~root_limit ~day_limit ~request_generation ~reuse:true ()) t.initial_feed_spec
           else empty
;;

let pending_scope =
  let scope_of_scan scan = match scan.root_start_day with
    | None -> Feed scan.root_generation
    | Some day -> Day {day;request_generation=scan.root_generation} in
  function
  | Check {action=Window _;_} -> Reconciliation
  | Root_dates (scan, _) | Root_today (scan, _) | Check {action=Publish_feed scan;_} -> scope_of_scan scan
  | Root_tree batch | Root_preview {preview_batch=batch;_} | Check {action=Assemble batch;_} ->
    match batch.root_owner with
    | Changed_roots _ -> Reconciliation
    | Feed_roots scan -> scope_of_scan scan
let pending_name = function Check _ -> "checkTimelineWindow" | Root_dates _ | Root_today _ -> "listTimelineDates"
  | Root_tree _ -> "readTimelineRoots" | Root_preview _ -> "readTimelinePreview"
let failure_scope operation = operation.scope
let operation_name operation = operation.name

let pending_is_current t = function
  | Check validation -> validation.session = t.owner && validation.epoch = t.window_epoch && (match validation.action with
      | Assemble batch -> root_batch_current t batch
      | Publish_feed scan -> root_owner_current t (Feed_roots scan)
      | Window _ -> true)
  | Root_dates (scan, _) | Root_today (scan, _) -> root_owner_current t (Feed_roots scan)
  | Root_tree batch -> root_batch_current t batch
  | Root_preview preview -> root_batch_current t preview.preview_batch

let is_current t operation =
  Option.exists (pending_is_current t) (find_pending t operation)

let work_of_plan id =
  let scan s = Feed_work s.root_session in
  let batch b = match b.root_owner with
    | Feed_roots s -> scan s
    | Changed_roots r -> Page_work r.refresh_work in
  function
  | Root_dates (s, _) | Root_today (s, _) | Check {action=Publish_feed s;_} -> scan s
  | Root_tree b | Root_preview {preview_batch=b;_} | Check {action=Assemble b;_} -> batch b
  | Check {action=Window _;_} -> Window_work id

let superseded t ~ports = function
  | Check validation when validation.session <> t.owner -> empty
  | Check {action=Assemble batch;_} when root_batch_current t batch -> check t ~ports (Assemble batch)
  | Check {action=Assemble batch;_} -> superseded_root_batch t ~ports batch
  | Check {action=Publish_feed scan;_} when root_owner_current t (Feed_roots scan) ->
    check t ~ports (Publish_feed scan)
  | Check {action=(Window _ as action);_} when has_retained t ->
    check t ~ports action
  | Check _ | Root_dates _ | Root_today _ -> empty
  | Root_tree batch -> superseded_root_batch t ~ports batch
  | Root_preview preview -> superseded_root_batch t ~ports preview.preview_batch
let accepts_query : type a. pending_read -> a Worker.query -> bool =
  fun operation query -> match operation, query with
    | Check _, Worker.Timeline_check _ -> true
    | (Root_dates _ | Root_today _), Worker.Timeline_read {query=Paging.Dates _;_} -> true
    | Root_tree _, Worker.Timeline_read {query=(Paging.Roots _ | Paging.Roots_through_grandchildren _);_} -> true
    | Root_preview _, Worker.Timeline_read {query=Paging.Preview_children _;_} -> true
    | _ -> false

let receive : type a. ?session:Worker.session -> t -> ports:turn
  -> pending_read -> a Worker.query -> a -> publication Rrbvec.t option =
  fun ?session t ~ports operation query value ->
  if not (accepts_query operation query) then None
  else if not (pending_is_current t operation) then Some empty else
  let session = match session with Some _ -> session | None -> t.session in
  match Option.map ports.validate_session session with
  | Some (Error error) ->
    reset t;
    Some (operation_failure operation (Paging.error_message (Paging.Read_failed error)))
  | None | Some (Ok ()) -> (
  Option.iter (fun session -> t.session <- Some session) session;
  Some (match operation,query,value with
      | Check validation, Worker.Timeline_check _, checked -> receive_check t ~ports validation checked
      | Root_dates (scan, params), Worker.Timeline_read {query=Paging.Dates _;_}, Ok packet ->
        with_coverage t ~ports scan packet.receipt (fun () ->
        if not (has_membership_filter t) then Scopes.replace scan.root_proofs
          (Dates_scope (params.from_day, params.through_day))
          (Paging.Receipt packet.receipt);
        let items = packet.items in
        let next_cursor = match packet.next with Paging.End -> None | More cursor -> Some cursor in
        ports.observe_packet (Dates (Rrbvec.to_seq items));
        let boundary_page (i : Worker_pure_data.journal_item) =
          scan.root_journal_boundary = Some i.journal_day
          && Strings.mem scan.root_journal_boundary_pages (Graph.Uuid.to_string i.page.uuid)
        in
        let items = Rrbvec.filter (fun i -> not (boundary_page i)) items in
        if next_cursor <> None && next_cursor = scan.root_journal_cursor
        then scan_failure scan "The date cursor did not advance."
        else (
          let pages =
            Rrbvec.filter_map
              (fun (i : Worker_pure_data.journal_item) -> Projection.page_of_graph_page i.page)
              items
            |> Rrbvec.sort (fun (a : Projection.page) (b : Projection.page) ->
                 let by_day = Int.compare b.day a.day in
                 if by_day <> 0 then by_day else String.compare a.id b.id)
          in
          let pages =
            if scan.root_priority_active
            then
              Rrbvec.filter
                (fun (p : Projection.page) ->
                   match scan.root_skipped_day with
                   | Some day when p.day = day ->
                     Option.fold ~none:true
                       ~some:(fun after -> String.compare p.id after > 0)
                       scan.root_skipped_page
                   | _ -> true)
                pages
            else
              Rrbvec.filter
                (fun (p : Projection.page) ->
                   (match scan.root_skipped_day with
                    | Some day -> p.day <> day
                    | None -> true)
                   &&
                   match scan.root_date_boundary with
                   | None -> true
                   | Some day ->
                     if p.day < day then true
                     else if p.day > day then false
                     else
                       Option.fold ~none:false
                         ~some:(fun after -> String.compare p.id after > 0)
                         scan.root_boundary_page)
                pages
          in
          Rrbvec.iter
            (fun (i : Worker_pure_data.journal_item) ->
               if Option.fold ~none:true ~some:(fun day -> i.journal_day < day)
                    scan.root_journal_boundary
               then (
                 scan.root_journal_boundary <- Some i.journal_day;
                 Strings.clear scan.root_journal_boundary_pages);
               if scan.root_journal_boundary = Some i.journal_day
               then
                 Strings.replace
                   scan.root_journal_boundary_pages
                   (Graph.Uuid.to_string i.page.uuid)
                   ())
            items;
          scan.root_journal_cursor <- next_cursor;
          scan.root_journals_done <- next_cursor = None;
          if scan.root_priority_active then (
            let pages =
              Rrbvec.filter
                (fun (p : Projection.page) ->
                   not
                     (Rrbvec.exists
                        (fun (queued : Projection.page) -> queued.id = p.id)
                        scan.root_queued))
                pages
            in
            let priority_pages, other_pages =
              Rrbvec.fold_left
                (fun (priority, other) (p : Projection.page) ->
                   if Some p.day = scan.root_skipped_day
                   then Rrbvec.push_back priority p, other
                   else priority, Rrbvec.push_back other p)
                (Rrbvec.empty, Rrbvec.empty) pages
            in
            scan.root_queued
            <- Rrbvec.append priority_pages
                 (Rrbvec.append scan.root_queued other_pages);
            let saw_priority = not (Rrbvec.is_empty priority_pages) in
            let all_above =
              Rrbvec.for_all
                (fun (p : Projection.page) ->
                   Option.fold ~none:false
                     ~some:(fun day -> p.day > day)
                     scan.root_skipped_day)
                pages
            in
            if (not saw_priority) && next_cursor <> None && all_above
            then read_priority_today t ~ports scan
            else next_feed_batch t ~ports scan)
          else (
            scan.root_queued <- pages;
            next_feed_batch t ~ports scan)))
      | Root_today (scan, params), Worker.Timeline_read {query=Paging.Dates _;_}, Ok packet ->
        with_coverage t ~ports scan packet.receipt (fun () ->
        if not (has_membership_filter t) then Scopes.replace scan.root_proofs
          (Dates_scope (params.from_day, params.through_day))
          (Paging.Receipt packet.receipt);
        let items = packet.items in
        let next_cursor = match packet.next with Paging.End -> None | More cursor -> Some cursor in
        ports.observe_packet (Dates (Rrbvec.to_seq items));
        if next_cursor <> None && next_cursor = scan.root_today_cursor
        then scan_failure scan "The priority date cursor did not advance."
        else (
          let pages =
            Rrbvec.filter_map
              (fun (i : Worker_pure_data.journal_item) -> Projection.page_of_graph_page i.page)
              items
            |> Rrbvec.filter
                 (fun (p : Projection.page) ->
                    Some p.day = scan.root_skipped_day
                    && Option.fold ~none:true
                         ~some:(fun after -> String.compare p.id after > 0)
                         scan.root_skipped_page)
            |> Rrbvec.sort (fun (a : Projection.page) (b : Projection.page) ->
                 let by_day = Int.compare b.day a.day in
                 if by_day <> 0 then by_day else String.compare a.id b.id)
          in
          scan.root_queued <- Rrbvec.append pages scan.root_queued;
          scan.root_today_cursor <- next_cursor;
          scan.root_today_done <- next_cursor = None;
          next_feed_batch t ~ports scan))
     | Root_tree batch, Worker.Timeline_read {query=Paging.Roots _;_}, Ok packet ->
       let accept () =
         ports.observe_packet (Roots (Rrbvec.to_seq packet.items));
         receive_root_tree t ~ports batch packet in
       (match batch.root_owner with
        | Feed_roots scan -> with_coverage t ~ports scan packet.receipt accept
        | Changed_roots _ -> accept ())
     | Root_tree batch, Worker.Timeline_read {query=Paging.Roots_through_grandchildren _;_}, Ok packet ->
       let accept () =
         ports.observe_packet (Roots (Rrbvec.to_seq packet.items));
         receive_root_tree t ~ports batch packet in
       (match batch.root_owner with
        | Feed_roots scan -> with_coverage t ~ports scan packet.receipt accept
        | Changed_roots _ -> accept ())
     | Root_preview preview, Worker.Timeline_read {query=Paging.Preview_children _;_}, Ok packet ->
       ports.observe_packet (Preview (Rrbvec.to_seq packet.items));
       receive_root_preview t ~ports preview packet
     | _, Worker.Timeline_read _, Error error -> paging_error t ~ports operation error
     | _ -> empty))
;;

let failed t ~ports operation ~code =
  let handles = match operation,code with
    | Root_dates (scan,_),Logseq_db_worker.Error.Response_too_large -> scan.root_list_size>1
    | Root_dates (scan,_),Logseq_db_worker.Error.Stale_read_cursor ->
      Option.is_some scan.root_journal_cursor && scan.root_date_retries<2
    | Root_today (scan,_),Logseq_db_worker.Error.Response_too_large -> scan.root_list_size>1
    | Root_today (scan,_),Logseq_db_worker.Error.Stale_read_cursor ->
      Option.is_some scan.root_today_cursor && scan.root_date_retries<2
    | Root_tree batch,Logseq_db_worker.Error.Response_too_large -> batch.root_limit>1
    | Root_preview preview,Logseq_db_worker.Error.Response_too_large -> preview.preview_limit>1
    | _ -> false in
  if not handles then None else Some (match operation,code with
     | Root_dates (scan, _), Logseq_db_worker.Error.Stale_read_cursor ->
       if not (root_owner_current t (Feed_roots scan)) then empty else (
         scan.root_date_retries <- scan.root_date_retries + 1;
         Option.iter (fun day -> scan.root_journal_through <- day) scan.root_journal_boundary;
         scan.root_journal_cursor <- None;
         read_root_dates t ~ports scan)
     | Root_dates (scan, _), Logseq_db_worker.Error.Response_too_large when scan.root_list_size>1 ->
       scan.root_list_size <- max 1 (scan.root_list_size/2);
       Option.iter (fun day -> scan.root_journal_through <- day) scan.root_journal_boundary;
       scan.root_journal_cursor <- None;
       read_root_dates t ~ports scan
     | Root_today (scan, _), Logseq_db_worker.Error.Stale_read_cursor ->
       if not (root_owner_current t (Feed_roots scan)) then empty else (
         scan.root_date_retries <- scan.root_date_retries + 1;
         scan.root_today_cursor <- None;
         read_priority_today t ~ports scan)
     | Root_today (scan, _), Logseq_db_worker.Error.Response_too_large when scan.root_list_size>1 ->
       if not (root_owner_current t (Feed_roots scan)) then empty else (
         scan.root_list_size <- max 1 (scan.root_list_size/2);
         scan.root_today_cursor <- None;
         read_priority_today t ~ports scan)
     | Root_tree batch, Logseq_db_worker.Error.Response_too_large when batch.root_limit>1 ->
       let limit=max 1 (batch.root_limit/2) in
       (match batch.root_owner with
        | Feed_roots scan -> scan.root_page_size <- limit
        | _ -> ());
       continue_root_batch t ~ports batch.root_owner batch.root_page batch.root_cursor limit
     | Root_preview preview, Logseq_db_worker.Error.Response_too_large when preview.preview_limit>1 ->
       read_root_preview t ~ports {preview with preview_limit=max 1 (preview.preview_limit/2);
         preview_members=Rrbvec.empty;preview_cursor=None};
       empty
  | _ -> empty)
;;
let load_feed t ~ports ~cursor ~root_limit ~day_limit ~request_generation =
  start_feed_scan t ~ports ~cursor ~root_limit ~day_limit ~request_generation ()
let load_day t ~ports ~page ~after ~limit ~request_generation =
  let day_limit = Option.fold ~none:7 ~some:snd t.initial_feed_spec in
  let revoked = Option.exists (fun session -> Result.is_error (ports.validate_session session)) t.session in
  if Option.is_some after && (revoked || not (retained_page t page.Projection.id)) then
    responses [Failed {scope=Day {day=page.day;request_generation};stale_cursor=true;cause=None;
      message="The retained Timeline continuation was revoked."}]
  else (
  if after = None then drop_page t page.id;
  start_feed_scan t ~ports
    ~cursor:(Strings.find_opt t.root_page_following_days page.Projection.id |> Option.join)
    ~root_limit:limit ~day_limit ~request_generation ~after:(page,after) ())
let has_initial_feed t = Option.is_some t.initial_feed_spec
let refresh_initial t ~ports ~request_generation =
  Option.map (fun (root_limit,day_limit) -> start_feed_scan t ~ports ~cursor:None ~root_limit ~day_limit ~request_generation ~reuse:true ())
    t.initial_feed_spec
let can_reconcile_page t (page : Projection.page) ~limit =
  limit > 0
  && Option.fold ~none:true ~some:(fun (first, last) -> page.day >= first && page.day <= last) t.days
  && Result.is_ok (Graph.Uuid.of_string page.id)

let reconcile_page t ~ports ~page ~limit =
  if can_reconcile_page t page ~limit then
    read_changed_roots t ~ports page limit |> Result.to_option
  else None

let no_facts =
  { session_check = None; today = None; local_times = Times.empty
  ; time_error = Some "The host calendar is unavailable."
  ; titles = Block_titles.empty; anchors = [] }

let capture_times (context : context) facts blocks =
  match context.time_context with
  | Error _ -> facts
  | Ok time_context ->
    let capture_time times millis =
      let seconds = Journal_time.localtime_seconds millis in
      if Times.mem seconds times then times else
        let value = try Ok (time_context.localtime seconds) with exn -> Error exn in
        Times.add seconds value times
    in
    let capture_block times (block : Graph.block) =
      List.fold_left (fun times (property : Graph.property_summary) ->
        List.fold_left (fun times -> function
          | Graph.Datetime_value {unix_ms} -> capture_time times unix_ms
          | _ -> times) times property.values)
        (capture_time times block.created_at_ms) block.properties
    in
    { facts with local_times = Seq.fold_left capture_block facts.local_times blocks }

let sample_packet_roots context facts items =
  let items = Rrbvec.to_seq items in
  let titles = Seq.fold_left (fun titles (item : Worker_pure_data.tree_member) ->
    Block_titles.add item.value.block.uuid item.value.tag_titles titles)
    Block_titles.empty items in
  let blocks = Seq.map (fun (item : Worker_pure_data.tree_member) -> item.value.block) items in
  capture_times context {facts with titles} blocks

let sample_check t (host : host_facts) context facts validation (checked : Paging.check) =
  if Rrbvec.length checked.results <> Rrbvec.length validation.proofs then facts
  else if Rrbvec.for_all Result.is_ok checked.results then
    match validation.action with
    | Assemble batch ->
      let blocks = Rrbvec.to_seq batch.root_members |> Seq.filter_map
        (fun (member : Projection.tree_member) ->
          if member.depth = 0 then Some member.block else None) in
      let titles = Seq.fold_left (fun titles (block : Graph.block) ->
        let sampled = host.tag_titles block.uuid in
        Block_titles.update block.uuid (function None -> Some sampled | previous -> previous)
          titles) Block_titles.empty blocks in
      capture_times context {facts with titles} blocks
    | Publish_feed _ | Window _ -> facts
  else if Rrbvec.exists (function
      | Ok () | Error (Paging.Invalidated Scope_changed) -> false
      | Error _ -> true) checked.results then facts
  else
    let invalid = Rrbvec.to_seq checked.results
      |> Seq.zip (Rrbvec.to_seq validation.proofs)
      |> Seq.filter_map (function ((scope,_), Error _) -> Some scope | _ -> None)
      |> List.of_seq in
    if List.mem Coverage_scope invalid then facts else
      let pages = List.filter_map scope_page invalid |> List.sort_uniq String.compare in
      let anchors = List.filter_map (fun page_id ->
        if Strings.mem t.retained_prefixes page_id then
          Some (page_id, host.retained_anchor ~page_id)
        else None) pages in
      {facts with anchors}

let default_host =
  { validate_session = (fun _ -> Error Worker.Revoked_session)
  ; context = (fun () -> {today = None; time_context = Error "The host calendar is unavailable."})
  ; tag_titles = (fun _ -> [])
  ; retained_anchor = (fun ~page_id:_ -> None)
  }

let capture t ?(host = default_host) command =
  let with_context session_check =
    let context = host.context () in
    context, {no_facts with session_check; today = context.today
      ; time_error = (match context.time_context with Ok _ -> None | Error message -> Some message)}
  in
  let facts = match command with
    | Load_feed _ | Refresh_initial _ | Superseded _ -> snd (with_context None)
    | Load_day _ -> snd (with_context (Option.map host.validate_session t.session))
    | Reconcile_page {page;limit} ->
      if can_reconcile_page t page ~limit
      then {no_facts with anchors = [page.id, host.retained_anchor ~page_id:page.id]}
      else no_facts
    | Complete (operation, Query_result (session, query, value)) ->
      (match find_pending t operation with
       | Some pending when pending_is_current t pending && accepts_query pending query ->
         let session_check = Option.map host.validate_session
           (match session with Some _ -> session | None -> t.session) in
         let context, facts = with_context session_check in
         if Option.exists Result.is_error session_check then facts else
           (match pending, query, value with
            | Root_tree _, Worker.Timeline_read {query = Paging.Roots _;_}, Ok packet ->
              sample_packet_roots context facts packet.items
            | Root_tree _, Worker.Timeline_read {query = Paging.Roots_through_grandchildren _;_}, Ok packet ->
              sample_packet_roots context facts packet.items
            | Root_preview preview, Worker.Timeline_read {query = Paging.Preview_children _;_}, Ok _ ->
              capture_times context facts (Seq.return preview.preview_root.block)
            | Check validation, Worker.Timeline_check _, checked ->
              sample_check t host context facts validation checked
            | _ -> facts)
       | Some _ | None -> no_facts)
    | Complete (_, Read_failed _) | Set_filter _ | Validate_retained _ | Retire _ | Abandon _ | Reset ->
      no_facts in
  {command; facts}

let step state {command; facts} =
  let t = copy_state state in
  let effects = ref [] in
  let emit instruction = effects := instruction :: !effects in
  let plan_read ~maximum_items pending query =
    let id = next_id t in
    let work = work_of_plan id pending in
    let operation = {id; work; scope = pending_scope pending; name = pending_name pending} in
    let group = Option.value ~default:Ids.empty (Work.find_opt work t.pending) in
    put_group t work (Ids.add id pending group);
    emit (Read {maximum_items; operation; query});
    operation
  in
  let time_context = match facts.time_error with
    | Some message -> Error message
    | None -> Ok Projection.{localtime = (fun seconds -> match Times.find seconds facts.local_times with
        | Ok time -> time
        | Error exn -> raise exn)} in
  let ports =
    { now = (fun () -> next_id t)
    ; validate_session = (fun _ -> Option.value ~default:(Ok ()) facts.session_check)
    ; plan_read
    ; context = (fun () -> { today = facts.today; time_context })
    ; tag_titles = (fun uuid -> Option.value ~default:[] (Block_titles.find_opt uuid facts.titles))
    ; retain_root_interest = (fun page ~minimum_limit -> emit (Retain_root_interest (page, minimum_limit)))
    ; retained_anchor = (fun ~page_id -> Option.join (List.assoc_opt page_id facts.anchors))
    ; observe_packet = (fun packet -> emit (Observe_packet packet))
    ; remember_fragment = (fun fragment -> emit (Remember_fragment fragment))
    ; report = (fun ?request name fields -> emit (Report (request, name, fields)))
    } in
  let publish publications = Rrbvec.iter (fun publication -> emit (Publish publication)) publications in
  (match command with
   | Set_filter {tags;statuses;days} -> set_filter t ~tags ~statuses ~days
   | Reset -> reset t
   | Retire {pages;entries} -> retire t ~ports ~pages ~entries
   | Abandon operation -> forget t operation
   | Load_feed {cursor; root_limit; day_limit; request_generation} ->
     publish (load_feed t ~ports ~cursor ~root_limit ~day_limit ~request_generation)
   | Load_day {page; after; limit; request_generation} ->
     publish (load_day t ~ports ~page ~after ~limit ~request_generation)
   | Refresh_initial request_generation -> Option.iter publish (refresh_initial t ~ports ~request_generation)
   | Reconcile_page {page;limit} -> ignore (reconcile_page t ~ports ~page ~limit)
   | Validate_retained {request_generation;refresh} ->
     publish (validate_retained t ~ports ~request_generation ~refresh)
   | Superseded operation ->
     (match find_pending t operation with
      | Some plan when not (pending_is_current t plan) ->
        Option.iter (fun plan -> publish (superseded t ~ports plan)) (take t operation)
      | Some _ | None -> ())
   | Complete (operation, completion) ->
     (match take t operation with
      | None -> ()
      | Some plan when not (pending_is_current t plan) -> publish (superseded t ~ports plan)
      | Some plan ->
        let output = match completion with
          | Query_result (session, query, value) -> receive ?session t ~ports plan query value
          | Read_failed code -> failed t ~ports plan ~code in
        match output with
        | Some output -> publish output
        | None ->
          (match plan with
           | Root_preview {preview_batch;_} -> preview_batch.root_preview_queue <- []
           | _ -> ());
          emit Unhandled));
  { next = t; effects = List.rev !effects }

let show_input_event {command;_} = match command with
  | Load_feed _ -> "Load_feed"
  | Load_day _ -> "Load_day"
  | Refresh_initial _ -> "Refresh_initial"
  | Reconcile_page _ -> "Reconcile_page"
  | Set_filter _ -> "Set_filter"
  | Validate_retained _ -> "Validate_retained"
  | Complete (operation, _) -> "Complete(" ^ operation_name operation ^ ")"
  | Superseded operation -> "Superseded(" ^ operation_name operation ^ ")"
  | Abandon _ -> "Abandon"
  | Retire _ -> "Retire"
  | Reset -> "Reset"

let show t =
  let pending = Work.fold (fun _ group total -> total + Ids.cardinal group) t.pending 0 in
  Printf.sprintf "Feed_plan{initial=%b; retained=%d; pending=%d}"
    (has_initial_feed t) (Scopes.length t.retained) pending

module Test = struct
  type nonrec t = t
  type nonrec input_event = input_event
  type nonrec output_instruction = output_instruction
  type nonrec transition = transition = { next : t; effects : output_instruction list }
  type nonrec config = config
  type nonrec init_error = init_error

  let initial = initial
  let step = step
  let show_input_event = show_input_event
  let show = show

  let precond t {command;_} = match command with
    | Complete (operation, Query_result (_, query, _)) ->
      Option.exists (fun plan -> pending_is_current t plan && accepts_query plan query)
        (find_pending t operation)
    | Complete (operation, Read_failed _) | Abandon operation ->
      Option.is_some (find_pending t operation)
    | Superseded operation ->
      Option.exists (fun plan -> not (pending_is_current t plan)) (find_pending t operation)
    | _ -> true

  let each_pending t f =
    Work.for_all (fun work group -> Ids.for_all (fun id plan ->
      f {id;work;scope=pending_scope plan;name=pending_name plan} plan) group) t.pending

  let postcond t {command;_} {next;effects} =
    let reads = List.filter_map (function
      | Read {operation;maximum_items;_} -> Some (operation, maximum_items)
      | _ -> None) effects in
    let publications = List.filter_map (function Publish value -> Some value | _ -> None) effects in
    let reads_are_fresh =
      List.for_all (fun (operation, maximum_items) ->
        maximum_items > 0 && maximum_items <= Worker_pure_data.maximum_page_size
        && Option.is_none (find_pending t operation) && is_current next operation) reads
      && List.length reads = List.length (List.sort_uniq Int64.compare
           (List.map (fun (operation, _) -> operation.id) reads)) in
    let has_matching_failure scope =
      match publications with [Failed failure] -> failure.scope = scope | _ -> false in
    let terminal operation = Option.is_none (find_pending next operation) in
    reads_are_fresh &&
    match command with
    | Reset ->
      effects = [] && Work.is_empty next.pending
      && not (has_initial_feed next) && not (has_retained next)
    | Set_filter {tags;statuses;days} ->
      let ordered = List.sort_uniq Graph.Uuid.compare in
      let changed = ordered tags <> t.tags || ordered statuses <> t.statuses || days <> t.days in
      effects = [] &&
      (if changed then Work.is_empty next.pending && not (has_retained next)
                        && not (has_initial_feed next)
       else each_pending t (fun op _ -> is_current t op = is_current next op))
    | Abandon operation ->
      effects = [] && terminal operation
      && each_pending t (fun other _ ->
        other = operation || is_current t other = is_current next other)
    | Superseded operation -> terminal operation
    | Complete (operation, completion) ->
      terminal operation &&
      (match find_pending t operation, completion with
       | None, _ -> effects = []
       | Some (Root_dates _ as plan), _ when not (pending_is_current t plan) ->
         effects = []
       | Some (Root_dates (_, params)), Read_failed Response_too_large ->
         if params.limit > 1 then
           (match reads with
            | [fresh, limit] -> failure_scope fresh = failure_scope operation
              && limit = max 1 (params.limit / 2) && publications = []
            | _ -> false)
         else effects = [Unhandled]
       | Some (Root_dates (scan, _)),
         Query_result (_, Worker.Timeline_read {query = Paging.Dates _;_}, Error (Paging.Invalidated Scope_changed)) ->
         if scan.root_continued then
           reads = [] && (match publications with [Failed {stale_cursor=true;_}] -> true | _ -> false)
         else if scan.root_retries >= 2 then reads = [] && has_matching_failure (failure_scope operation)
         else
           (match reads with
            | [fresh, _] -> failure_scope fresh = failure_scope operation && publications = []
            | _ -> false)
       | _, _ -> true)
    | Load_feed {cursor=None;root_limit;day_limit;request_generation}
      when root_limit > 0 && day_limit > 0 && t.days = None ->
      has_initial_feed next && publications = []
      && (match reads with
          | [operation, limit] ->
            operation_name operation = "listTimelineDates"
            && failure_scope operation = Feed request_generation
            && limit = min day_limit Worker_pure_data.maximum_page_size
          | _ -> false)
      && each_pending t (fun operation plan -> match plan with
           | Root_dates _ | Root_today _ -> not (is_current next operation)
           | _ -> true)
    | Load_day _ | Load_feed _ | Refresh_initial _ | Reconcile_page _
    | Retire _ | Validate_retained _ -> true

  let arb_input_event t =
    let open QCheck.Gen in
    let load =
      let+ root_limit = int_range 1 32
      and+ day_limit = int_range 1 24
      and+ generation = int_range 1 1000 in
      Load_feed {cursor=None;root_limit;day_limit;request_generation=Int64.of_int generation}
    in
    let current = Work.fold (fun work group choices ->
      Ids.fold (fun id plan choices ->
        let operation = {id;work;scope=pending_scope plan;name=pending_name plan} in
        if not (pending_is_current t plan) then Superseded operation :: choices
        else
          let choices = Abandon operation :: choices in
          match plan with
          | Root_dates (_, params) ->
            let query = Worker.Timeline_read
              {query = Paging.dates ~coverage_scope:(dates_coverage_scope t)
                 ~from_day:params.from_day ~through_day:params.through_day;
               after = params.after} in
            Complete (operation, Query_result (None, query, Error (Paging.Invalidated Scope_changed))) ::
            Complete (operation, Read_failed Response_too_large) :: choices
          | _ -> choices) group choices) t.pending [] in
    let control =
      let* restricted = bool in
      let days = if restricted then Some (20260101, 20261231) else None in
      oneof_list [Reset; Set_filter {tags=[];statuses=[];days}; Refresh_initial 2L]
    in
    let inputs = match current with
      | [] -> oneof_weighted [5, load; 1, control]
      | _ -> oneof_weighted [2, load; 1, control; 7, oneof_list current] in
    QCheck.make ~print:show_input_event (map (capture t) inputs)
end
