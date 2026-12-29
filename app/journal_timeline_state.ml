type request =
  | Feed of { cursor : Journal_graph_projection.feed_cursor option }
  | Day of
      { day : int
      ; page_id : string
      ; after : Journal_graph_projection.block_cursor option
      }

type slot =
  | Day_heading of Journal_graph_projection.page
  | Top_level of Journal_graph_projection.timeline_entry
  | Day_continuation of
      { day : int
      ; page_id : string
      ; after : Journal_graph_projection.block_cursor option
      }
  | Feed_continuation of { cursor : Journal_graph_projection.feed_cursor }

type input_event =
  | Reset of { today : int }
  | Set_today of { today : int }
  | Begin_request of { generation : int64; request : request }
  | Apply_feed of { generation : int64; feed : Journal_graph_projection.feed }
  | Refresh_feed of
      { generation : int64; complete : bool; feed : Journal_graph_projection.feed }
  | Fail_feed_request of { generation : int64 }
  | Fail_day_request of
      { generation : int64; day : int; stale_cursor : bool; message : string }
  | Retry_day of { day : int }
  | Replace_block of Journal_model.t
  | Remove_block of { block_id : string }
  | Replace_timeline_entry of Journal_graph_projection.timeline_entry
  | Replace_timeline_entry_page of
      { page : Journal_graph_projection.page; value : Journal_graph_projection.timeline_entry_page }
  | Prepend_timeline_entry of Journal_graph_projection.timeline_entry
  | Observe_visible_range of { first_index : int; last_exclusive : int }
  | Request_jump_down
  | Request_top
  | Cancel_scroll
  | Complete_scroll of { token : int64; outcome : Journal_view.View.Native_list.outcome }

type config = { today : int }
type init_error = |
type output_instruction = |

module Days = Map.Make (Int)
module Entries = Map.Make (String)

type recovery =
  { day : int
  ; page_id : string
  ; target_count : int
  ; anchor_ids : string Rrbvec.t
  ; entries : Journal_graph_projection.timeline_entry Rrbvec.t
  ; entry_ids : unit Entries.t
  ; next_cursor : Journal_graph_projection.block_cursor option
  }

type day_knowledge =
  { page : Journal_graph_projection.page
  ; pages : Journal_graph_projection.page list
  ; block_count : int
  ; complete : bool
  ; hidden : bool
  ; hidden_entry : Journal_graph_projection.timeline_entry option
  }

type t =
  { today : int
  ; slots : slot Rrbvec.t
  ; days : day_knowledge Days.t
  ; visible_first : int
  ; visible_last_exclusive : int
  ; scroll_generation : int64
  ; scroll_target : (int64 * string * string * Journal_view.View.Native_list.anchor * bool) option
  ; jump_day : int option
  ; jump_key : string option
  ; scroll_outcome : Journal_view.View.Native_list.outcome option
  ; visible_demand : request list option
  ; pending : (int64 * request) option
  ; recovery : recovery option
  ; day_failures : (int * string * string) list
  }

type transition =
  { next : t
  ; effects : output_instruction list
  }

let maximum_hidden_days = 512
let maximum_recovery_packet = 512
let initial_visible_count = 40
let prefetch_margin = 4

let empty ~today =
  { today
  ; slots = Rrbvec.empty
  ; days = Days.empty
  ; visible_first = 0
  ; visible_last_exclusive = 0
  ; scroll_generation = 0L
  ; scroll_target = None
  ; jump_day = None
  ; jump_key = None
  ; scroll_outcome = None
  ; visible_demand = None
  ; pending = None
  ; recovery = None
  ; day_failures = []
  }
;;

let initial ({ today } : config) = Ok (empty ~today)

let reset (state : t) ~today =
  { (empty ~today) with
    scroll_generation = state.scroll_generation
  ; scroll_target = state.scroll_target
  ; jump_day = None
  ; jump_key = None
  ; scroll_outcome = state.scroll_outcome
  }
;;

let compare_blocks left right =
  match
    String.compare (Journal_model.sibling_order left) (Journal_model.sibling_order right)
  with
  | 0 -> String.compare (Journal_model.id left) (Journal_model.id right)
  | comparison -> comparison
;;

let slot_key = function
  | Day_heading page -> "day:" ^ string_of_int page.Journal_graph_projection.day
  | Top_level entry -> "block:" ^ Journal_model.id entry.block
  | Day_continuation { day; page_id; _ } ->
    "day-continuation:" ^ string_of_int day ^ ":" ^ page_id
  | Feed_continuation { cursor } ->
    "feed-continuation:"
    ^ Option.fold ~none:"latest" ~some:string_of_int cursor.before_day
    ^ Option.fold
        ~none:""
        ~some:(fun day -> ":skip:" ^ string_of_int day)
        cursor.skipped_day
    ^ Option.fold
        ~none:""
        ~some:(fun page -> ":after:" ^ page)
        cursor.after_page
;;
let slice slots start stop = Rrbvec.subvec slots start stop |> Option.get

let splice slots start stop replacement =
  Rrbvec.append
    (Rrbvec.append (slice slots 0 start) replacement)
    (slice slots stop (Rrbvec.length slots))
;;

let find_slot_index predicate slots =
  let index = ref (-1) in
  Rrbvec.find_map
    (fun slot ->
       incr index;
       if predicate slot then Some !index else None)
    slots
;;

let slot_block = function
  | Top_level entry -> Some entry.Journal_graph_projection.block
  | Day_heading _ | Day_continuation _ | Feed_continuation _ -> None
;;

let filter_map_slots f slots =
  Rrbvec.fold_right
    (fun slot rest ->
       match f slot with
       | None -> rest
       | Some value -> value :: rest)
    slots
    []
;;

let update_slots replacement slots =
  let updated = ref slots in
  Rrbvec.iteri
    (fun index slot ->
       match replacement slot with
       | None -> ()
       | Some replacement -> updated := Rrbvec.set !updated index replacement)
    slots;
  !updated
;;

let filter_slots keep slots =
  let result = ref Rrbvec.empty in
  let start = ref 0 in
  Rrbvec.iteri
    (fun index slot ->
       if not (keep slot)
       then (
         result := Rrbvec.append !result (slice slots !start index);
         start := index + 1))
    slots;
  if !start = 0
  then slots
  else Rrbvec.append !result (slice slots !start (Rrbvec.length slots))
;;

let slot_day = function
  | Day_heading page -> Some page.Journal_graph_projection.day
  | Top_level entry -> Some (Journal_model.journal_day entry.block)
  | Day_continuation { day; _ } -> Some day
  | Feed_continuation _ -> None
;;

let empty_parent (entry : Journal_graph_projection.timeline_entry) =
  String.equal (String.trim (Journal_model.source entry.block)) ""
  && not (Journal_model.has_tags entry.block)
  && not (Journal_model.has_attachments entry.block)
;;

let insert_day_slots slots day replacement =
  let index =
    find_slot_index
      (fun slot ->
         match slot_day slot with
         | Some candidate -> candidate <= day
         | None ->
           (match slot with
            | Feed_continuation _ -> true
            | _ -> false))
      slots
    |> Option.value ~default:(Rrbvec.length slots)
  in
  splice slots index index (Rrbvec.of_list replacement)
;;

let insert_entry slots (entry : Journal_graph_projection.timeline_entry) =
  let block = entry.block in
  let day = Journal_model.journal_day block in
  let page_id = Journal_model.page_id block in
  let index =
    find_slot_index
      (function
        | Top_level candidate ->
          let candidate_day = Journal_model.journal_day candidate.block in
          let block_owner = Journal_model.page_id candidate.block in
          day > candidate_day
          || (day = candidate_day
              && (String.compare page_id block_owner < 0
                  || (String.equal page_id block_owner
                      && compare_blocks block candidate.block <= 0)))
        | Day_heading page -> day > page.day
        | Day_continuation candidate ->
          day > candidate.day
          || (day = candidate.day
              && String.compare page_id candidate.page_id <= 0)
        | Feed_continuation _ -> true)
      slots
    |> Option.value ~default:(Rrbvec.length slots)
  in
  splice slots index index (Rrbvec.singleton (Top_level entry))
;;

let insert_page_region slots day page_id replacement =
  let index =
    find_slot_index
      (function
        | Top_level candidate ->
          let candidate_day = Journal_model.journal_day candidate.block in
          let block_owner = Journal_model.page_id candidate.block in
          candidate_day < day
          || (candidate_day = day
              && String.compare block_owner page_id > 0)
        | Day_continuation candidate ->
          candidate.day < day
          || (candidate.day = day
              && String.compare candidate.page_id page_id > 0)
        | Day_heading header -> header.day < day
        | Feed_continuation _ -> true)
      slots
    |> Option.value ~default:(Rrbvec.length slots)
  in
  splice slots index index replacement
;;

let insert_day_continuation slots ~day ~page_id ~after =
  match after with
  | None -> slots
  | Some after ->
    let replacement =
      Rrbvec.singleton (Day_continuation { day; page_id; after = Some after })
    in
    insert_page_region slots day page_id replacement
;;

let add_page (pages : Journal_graph_projection.page list) (page : Journal_graph_projection.page) =
  let rec add = function
    | [] -> [ page ]
    | (candidate : Journal_graph_projection.page) :: rest ->
      let order = String.compare page.id candidate.id in
      if order < 0 then page :: candidate :: rest
      else if order = 0 then page :: rest
      else candidate :: add rest
  in
  add pages
;;

let merge_pages left right =
  List.fold_left add_page left right
;;

let preserve_anchor (before : t) (state : t) =
  let anchor = Rrbvec.nth_opt before.slots before.visible_first |> Option.map slot_key in
  let visible_first =
    Option.bind anchor (fun key ->
      find_slot_index (fun slot -> String.equal (slot_key slot) key) state.slots)
    |> Option.fold
         ~none:(min before.visible_first (Rrbvec.length state.slots))
         ~some:(fun index -> index)
  in
  { state with
    visible_first
  ; visible_last_exclusive =
      min
        (Rrbvec.length state.slots)
        (visible_first + max 0 (before.visible_last_exclusive - before.visible_first))
  }
;;

let normalize_days (state : t) =
  let removed = Hashtbl.create 8 in
  let candidates = Hashtbl.create 8 in
  let slots =
    ref
      (filter_slots
         (function
           | Top_level entry when empty_parent entry ->
             let day = Journal_model.journal_day entry.block in
             Hashtbl.replace
               removed
               day
               (1 + Option.value (Hashtbl.find_opt removed day) ~default:0);
             if not (Hashtbl.mem candidates day) then Hashtbl.add candidates day entry;
             false
           | _ -> true)
         state.slots)
  in
  let days =
    Days.mapi
      (fun day knowledge ->
         let block_count =
           max
             0
             (knowledge.block_count
              - Option.value (Hashtbl.find_opt removed day) ~default:0)
         in
         let hidden_entry =
           if block_count = 0
           then (
             match Hashtbl.find_opt candidates day with
             | Some entry -> Some entry
             | None -> knowledge.hidden_entry)
           else (
             match knowledge.hidden_entry with
             | Some entry when empty_parent entry -> None
             | entry -> entry)
         in
         let knowledge = { knowledge with block_count; hidden_entry } in
         if
           (not knowledge.hidden)
           && ((not knowledge.complete) || knowledge.block_count > 1)
         then knowledge
         else (
           let entry =
             match knowledge.hidden_entry with
             | Some _ as entry -> entry
             | None ->
               Rrbvec.find_map
                 (function
                   | Top_level entry when Journal_model.journal_day entry.block = day ->
                     Some entry
                   | _ -> None)
                 !slots
           in
           let hidden =
             knowledge.complete
             && (knowledge.block_count = 0
                 || (knowledge.block_count = 1
                     && Option.fold ~none:false ~some:empty_parent entry))
           in
           if hidden
           then (
             slots := filter_slots (fun slot -> slot_day slot <> Some day) !slots;
             { knowledge with hidden = true; hidden_entry = entry })
           else if knowledge.hidden
           then (
             Option.iter
               (fun entry -> slots := insert_entry !slots entry)
               knowledge.hidden_entry;
             if day <> state.today
             then slots := insert_day_slots !slots day [ Day_heading knowledge.page ];
             { knowledge with hidden = false; hidden_entry = None })
           else knowledge))
      state.days
  in
  { state with slots = !slots; days }
;;

let prune_days (state : t) =
  let retained_days =
    Rrbvec.fold_left
      (fun days slot ->
         match slot_day slot with
         | None -> days
         | Some day -> Days.add day () days)
      Days.empty
      state.slots
  in
  let hidden_budget = ref (max 0 (maximum_hidden_days - Days.cardinal retained_days)) in
  let days =
    Days.filter
      (fun day knowledge ->
         if Days.mem day retained_days
         then true
         else if knowledge.hidden && !hidden_budget > 0
         then (
           decr hidden_budget;
           true)
         else false)
      state.days
  in
  { state with days }
;;

let update_day state day f =
  { state with days = Days.update day (Option.map f) state.days }
;;

let knowledge_of_feed (day : Journal_graph_projection.day_feed) =
  { page = day.page
  ; pages = [ day.page ]
  ; block_count = List.length day.entries
  ; complete = not day.has_more_entries
  ; hidden = false
  ; hidden_entry = None
  }
;;

let sync_slot_days (state : t) =
  let counts = Hashtbl.create 16 in
  let continuations = Hashtbl.create 16 in
  let present = Hashtbl.create 16 in
  Rrbvec.iter
    (function
      | Top_level entry ->
        let day = Journal_model.journal_day entry.block in
        Hashtbl.replace present day ();
        Hashtbl.replace
          counts
          day
          (1 + Option.value (Hashtbl.find_opt counts day) ~default:0)
      | Day_continuation candidate ->
        Hashtbl.replace present candidate.day ();
        Hashtbl.replace continuations candidate.day ()
      | Day_heading header ->
        Hashtbl.replace present header.day ()
      | Feed_continuation _ -> ())
    state.slots;
  let days =
    Days.mapi
      (fun day knowledge ->
         if Hashtbl.mem present day
         then
           { knowledge with
             block_count = Option.value (Hashtbl.find_opt counts day) ~default:0
           ; complete = not (Hashtbl.mem continuations day)
           }
         else knowledge)
      state.days
  in
  { state with days }
;;

let finish_change before state =
  state |> sync_slot_days |> normalize_days |> preserve_anchor before |> prune_days
;;

let begin_request (state : t) ~generation request =
  match state.pending, request with
  | Some (pending_generation, _), Feed { cursor = None }
    when Int64.compare generation pending_generation > 0 ->
    { state with
      pending = Some (generation, request)
    ; recovery = None
    ; day_failures = []
    }
  | Some _, _ -> state
  | None, Feed { cursor = None } ->
    { state with
      pending = Some (generation, request)
    ; recovery = None
    ; day_failures = []
    }
  | None, _ -> { state with pending = Some (generation, request) }
;;

let fail_feed_request state ~generation =
  match state.pending with
  | Some (expected, Feed _) when generation = expected ->
    {state with pending=None;visible_demand=Some []}
  | _ -> state
;;

let day_error (state : t) ~day =
  List.find_map
    (fun (candidate, _, message) ->
       if candidate = day then Some message else None)
    state.day_failures
;;

let page_error (state : t) ~day ~page_id =
  List.find_map
    (fun (candidate, block_owner, message) ->
       if candidate = day && String.equal block_owner page_id
       then Some message
       else None)
    state.day_failures
;;

let remove_day_failure (state : t) ~day ~page_id =
  List.filter
    (fun (candidate, block_owner, _) ->
       not (candidate = day && String.equal block_owner page_id))
    state.day_failures
;;

let terminal_day_failure (state : t) ~day ~page_id message =
  { state with
    pending = None
  ; recovery = None
  ; day_failures =
      (day, page_id, message) :: remove_day_failure state ~day ~page_id
  }
;;

let start_recovery (state : t) ~day ~page_id =
  let day_count = Rrbvec.fold_left (fun count -> function
    | Top_level entry
      when Journal_model.journal_day entry.block = day
           && String.equal (Journal_model.page_id entry.block) page_id ->
      count + 1
    | _ -> count) 0 state.slots in
  let anchor_ids = ref Rrbvec.empty in
  let length = Rrbvec.length state.slots in
  let anchor_index = min (max 0 (length - 1)) (max 0 state.visible_first) in
  let add_anchor index = match Rrbvec.nth_opt state.slots index with
    | Some (Top_level entry) ->
      anchor_ids := Rrbvec.push_back !anchor_ids (Journal_model.id entry.block)
    | _ -> () in
  add_anchor anchor_index;
  for distance = 1 to max anchor_index (length - 1 - anchor_index) do
    add_anchor (anchor_index + distance);
    add_anchor (anchor_index - distance)
  done;
  { state with
    pending = None
  ; day_failures = remove_day_failure state ~day ~page_id
  ; recovery =
      Some
        { day
        ; page_id
        ; target_count = day_count + 30
        ; anchor_ids = !anchor_ids
        ; entries = Rrbvec.empty
        ; entry_ids = Entries.empty
        ; next_cursor = None
        }
  }
;;

let fail_day_request (state : t) ~generation ~day ~stale_cursor ~message =
  match state.pending with
  | Some (expected, Day request)
    when Int64.equal expected generation && request.day = day ->
    let next =
      if stale_cursor && Option.is_none state.recovery && Option.is_some request.after
      then start_recovery state ~day ~page_id:request.page_id
      else terminal_day_failure state ~day ~page_id:request.page_id message
    in
    if next.jump_day = Some day then { next with jump_day = None } else next
  | _ -> state
;;

let retry_day (state : t) ~day =
  if Option.is_some state.pending
  then state
  else
    match
      List.find_opt
        (fun (candidate, _, _) -> candidate = day)
        state.day_failures
    with
    | None -> state
    | Some (_, page_id, _) -> start_recovery state ~day ~page_id
;;

let invalidate_recovery_for_day (state : t) day =
  match state.recovery with
  | Some recovery when recovery.day = day ->
    start_recovery state ~day ~page_id:recovery.page_id
  | _ -> state
;;

let entries_slots (day : Journal_graph_projection.day_feed) =
  let entries =
    List.sort
      (fun (left : Journal_graph_projection.timeline_entry)
        (right : Journal_graph_projection.timeline_entry) ->
         compare_blocks left.block right.block)
      day.entries
  in
  let rows = List.map (fun entry -> Top_level entry) entries in
  let continuation =
    if day.has_more_entries
    then
      [ Day_continuation
          { day = day.page.day
          ; page_id = day.page.id
          ; after = day.continuation
          }
      ]
    else []
  in
  rows @ continuation
;;

let feed_slots ~today (feed : Journal_graph_projection.feed) =
  let ordered =
    List.sort
      (fun (left : Journal_graph_projection.day_feed)
        (right : Journal_graph_projection.day_feed) ->
         let by_day = Int.compare right.page.day left.page.day in
         if by_day <> 0 then by_day else String.compare left.page.id right.page.id)
      feed.days
  in
  let rec group current_day current feeds acc =
    match feeds with
    | [] ->
      let acc =
        match current with
        | [] -> acc
        | _ -> (current_day, List.rev current) :: acc
      in
      List.rev acc
    | (day : Journal_graph_projection.day_feed) :: rest ->
      if Some day.page.day = current_day
      then group current_day (day :: current) rest acc
      else
        let acc =
          match current with
          | [] -> acc
          | _ -> (current_day, List.rev current) :: acc
        in
        group (Some day.page.day) [ day ] rest acc
  in
  let groups = group None [] ordered [] in
  let rows =
    List.concat_map
      (fun (day, days) ->
         let heading =
           match day, days with
           | Some day, (first : Journal_graph_projection.day_feed) :: _ when day <> today ->
             [ Day_heading first.page ]
           | _ -> []
         in
         heading @ List.concat_map entries_slots days)
      groups
  in
  let continuation =
    Option.fold
      ~none:[]
      ~some:(fun cursor -> [ Feed_continuation { cursor } ])
      feed.continuation
  in
  rows @ continuation
;;

let request_of_slot = function
  | Day_continuation { day; page_id; after } ->
    Some (Day { day; page_id; after })
  | Feed_continuation { cursor } -> Some (Feed { cursor = Some cursor })
  | Day_heading _ | Top_level _ -> None
;;

let request_is_retained (state : t) request =
  Rrbvec.exists
    (fun slot ->
       match request_of_slot slot with
       | Some candidate -> candidate = request
       | None -> false)
    state.slots
;;

let visible_requests (state : t) ~first_index ~last_exclusive =
  let lower = max 0 (first_index - prefetch_margin) in
  let upper = min (Rrbvec.length state.slots) (last_exclusive + prefetch_margin) in
  let length = Rrbvec.length state.slots in
  let start = min length (max 0 lower) in
  let stop = min length (max start upper) in
  slice state.slots start stop
  |> filter_map_slots (fun slot ->
    match request_of_slot slot with
    | Some ((Day _ | Feed _) as request) -> Some request
    | None -> None)
;;

let next_visible_request (state : t) requests =
  List.find_opt
    (fun request ->
       request_is_retained state request
       &&
       match request with
       | Day { day; page_id; _ } -> Option.is_none (page_error state ~day ~page_id)
       | _ -> true)
    requests
;;

let complete_visible_request ?successor state request =
  if Option.is_some state.pending
  then state
  else (
    let successor =
      match successor with
      | Some candidate
        when List.mem
               candidate
               (visible_requests
                  state
                  ~first_index:state.visible_first
                  ~last_exclusive:state.visible_last_exclusive) -> Some candidate
      | None | Some _ -> None
    in
    { state with
      visible_demand =
        Option.map
          (List.concat_map (fun candidate ->
             if candidate = request then Option.to_list successor else [ candidate ]))
          state.visible_demand
    })
;;

let stop_visible_drain state =
  if Option.is_some state.pending
  then state
  else { state with visible_demand = Option.map (fun _ -> []) state.visible_demand }
;;

let merge_feed_days (state : t) incoming =
  List.fold_left
    (fun state (d : Journal_graph_projection.day_feed) ->
       let page_id = d.page.id in
       let old_last =
         Rrbvec.fold_left
           (fun last -> function
              | Top_level e
                when Journal_model.journal_day e.block = d.page.day
                     && String.equal (Journal_model.page_id e.block) page_id ->
                Some e.block
              | _ -> last)
           None
           state.slots
       in
       let old_cursor =
         Rrbvec.find_map
           (function
             | Day_continuation c
               when c.day = d.page.day && String.equal c.page_id page_id ->
               Some c.after
             | _ -> None)
           state.slots
         |> Option.join
       in
       let fresh_last =
         List.find_opt (fun _ -> true) (List.rev d.entries)
         |> Option.map (fun (e : Journal_graph_projection.timeline_entry) -> e.block)
       in
       let continuation =
         match old_last, fresh_last with
         | Some old, Some fresh when compare_blocks old fresh > 0 -> old_cursor
         | _ -> d.continuation
       in
       let fresh_ids =
         List.fold_left
           (fun ids (e : Journal_graph_projection.timeline_entry) ->
              Entries.add (Journal_model.id e.block) () ids)
           Entries.empty
           d.entries
       in
       let removed = ref Days.empty in
       let slots =
         filter_slots
           (function
             | Top_level e when Entries.mem (Journal_model.id e.block) fresh_ids ->
               let day = Journal_model.journal_day e.block in
               removed
               := Days.update day (fun n -> Some (1 + Option.value n ~default:0)) !removed;
               false
             | Day_continuation c
               when c.day = d.page.day && String.equal c.page_id page_id ->
               false
             | _ -> true)
           state.slots
       in
       let slots = List.fold_left insert_entry slots d.entries in
       let slots =
         if
           d.page.day <> state.today
           && not
                (Rrbvec.exists
                   (function
                     | Day_heading p -> p.day = d.page.day
                     | _ -> false)
                   slots)
         then insert_day_slots slots d.page.day [ Day_heading d.page ]
         else slots
       in
       let slots =
         insert_day_continuation slots ~day:d.page.day ~page_id ~after:continuation
       in
       let days =
         Days.fold
           (fun day n ->
              Days.update
                day
                (Option.map (fun k -> { k with block_count = max 0 (k.block_count - n) })))
           !removed
           state.days
       in
       let existing = Days.find_opt d.page.day days in
       let retained =
         Option.fold ~none:0 ~some:(fun k -> k.block_count) existing
       in
       let pages =
         Option.fold ~none:[ d.page ] ~some:(fun k -> merge_pages k.pages [ d.page ]) existing
       in
       let knowledge =
         { page = Option.fold ~none:d.page ~some:(fun k -> k.page) existing
         ; pages
         ; block_count = retained + List.length d.entries
         ; complete = Option.is_none continuation
         ; hidden = false
         ; hidden_entry = None
         }
       in
       { state with slots; days = Days.add d.page.day knowledge days })
    state
    incoming
;;
let apply_feed_dates (state : t) ~generation feed =
  match state.pending with
  | Some (expected_generation, Feed { cursor })
    when Int64.equal expected_generation generation ->
    let before = state in
    let add_knowledge days (day : Journal_graph_projection.day_feed) =
      Days.update
        day.page.day
        (function
          | None -> Some (knowledge_of_feed day)
          | Some knowledge ->
            Some
              { knowledge with
                pages = merge_pages knowledge.pages [ day.page ]
              ; block_count = knowledge.block_count + List.length day.entries
              ; complete = knowledge.complete && not day.has_more_entries
              ; hidden = false
              })
        days
    in
    let days =
      List.fold_left
        add_knowledge
        (match cursor with
         | None -> Days.empty
         | Some _ -> state.days)
        feed.Journal_graph_projection.days
    in
    let state = { state with days } in
    let projected = feed_slots ~today:state.today feed in
    (match cursor with
     | None when Rrbvec.is_empty state.slots ->
       { state with
         slots = Rrbvec.of_list projected
       ; visible_first = 0
       ; visible_last_exclusive = min initial_visible_count (List.length projected)
       ; pending = None
       }
       |> sync_slot_days
       |> normalize_days
       |> prune_days
     | None ->
       let slots = Rrbvec.of_list projected in
       { state with slots; pending = None } |> finish_change before
     | Some expected_cursor ->
       let request = Feed { cursor = Some expected_cursor } in
       let state =
         if not (request_is_retained before request)
         then before
         else (
           let state = merge_feed_days before feed.days in
           let slots =
             filter_slots
               (function
                 | Feed_continuation _ -> false
                 | _ -> true)
               state.slots
           in
           let slots =
             match feed.continuation with
             | None -> slots
             | Some cursor -> Rrbvec.push_back slots (Feed_continuation { cursor })
           in
           { state with slots; pending = None } |> finish_change before)
       in
       let successor =
         List.find_map
           (function
             | Feed_continuation { cursor } -> Some (Feed { cursor = Some cursor })
             | _ -> None)
           projected
       in
       if successor = Some request
       then stop_visible_drain state
       else complete_visible_request ?successor state request)
  | Some _ | None -> state
;;
let refresh_chronological_feed (state : t) ~generation ~complete (feed : Journal_graph_projection.feed) =
  match state.pending with
  | Some (expected, Feed { cursor = None }) when expected = generation ->
    let exhausted =
      complete
      && (Option.is_none feed.continuation)
      && List.for_all
           (fun (d : Journal_graph_projection.day_feed) -> not d.has_more_entries)
           feed.days
    in
    let cutoff, cutoff_feed =
      List.fold_left
        (fun (last, last_feed) (d : Journal_graph_projection.day_feed) ->
           List.fold_left
             (fun (_, _) (e : Journal_graph_projection.timeline_entry) ->
                Some e.block, Some d)
             (last, last_feed)
             d.entries)
        (None, None)
        feed.days
    in
    (match cutoff with
     | None ->
       if exhausted
       then apply_feed_dates state ~generation feed
       else { state with pending = None }
     | Some _ when exhausted -> apply_feed_dates state ~generation feed
     | Some cutoff ->
       let day = Journal_model.journal_day cutoff in
       let cutoff_page = Journal_model.page_id cutoff in
       let cutoff_complete =
         Option.fold ~none:false
           ~some:(fun (d : Journal_graph_projection.day_feed) ->
             not d.has_more_entries)
           cutoff_feed
       in
       let start =
         find_slot_index
           (function
             | Top_level e ->
               let candidate_day = Journal_model.journal_day e.block in
               let block_owner = Journal_model.page_id e.block in
               candidate_day < day
               || (candidate_day = day
                   && (String.compare block_owner cutoff_page > 0
                       || ((not cutoff_complete)
                           && String.equal block_owner cutoff_page
                           && compare_blocks e.block cutoff > 0)))
             | Day_heading p -> p.day < day
             | Day_continuation d ->
               d.day < day
               || (d.day = day && String.compare d.page_id cutoff_page > 0)
             | Feed_continuation _ -> false)
           state.slots
       in
       (match start with
        | None -> apply_feed_dates state ~generation feed
        | Some start ->
          let same_day_tail_page =
            match Rrbvec.nth state.slots start with
            | Top_level e when Journal_model.journal_day e.block = day ->
              Some (Journal_model.page_id e.block)
            | _ -> None
          in
          let prefix =
            feed_slots ~today:state.today feed
            |> List.filter (function
              | Feed_continuation _ -> false
              | Day_continuation d
                when d.day = day
                     && Option.exists
                          (fun page_id -> String.equal d.page_id page_id)
                          same_day_tail_page ->
                false
              | _ -> true)
            |> Rrbvec.of_list
          in
          let prefix_ids =
            Rrbvec.fold_left
              (fun ids -> function
                 | Top_level e -> Entries.add (Journal_model.id e.block) () ids
                 | _ -> ids)
              Entries.empty
              prefix
          in
          let suffix =
            slice state.slots start (Rrbvec.length state.slots)
            |> filter_slots (function
              | Top_level e when Entries.mem (Journal_model.id e.block) prefix_ids ->
                false
              | _ -> true)
          in
          let suffix_page_ids day =
            Rrbvec.fold_left
              (fun ids -> function
                 | Top_level e when Journal_model.journal_day e.block = day ->
                   Journal_model.page_id e.block :: ids
                 | Day_continuation c when c.day = day -> c.page_id :: ids
                 | _ -> ids)
              []
              suffix
          in
          let feed_pages = Hashtbl.create 8 in
          List.iter
            (fun (d : Journal_graph_projection.day_feed) ->
               let existing =
                 Option.value
                   ~default:[]
                   (Hashtbl.find_opt feed_pages d.page.day)
               in
               Hashtbl.replace feed_pages d.page.day (d.page :: existing))
            feed.days;
          let days =
            Hashtbl.fold
              (fun day fresh_reversed days ->
                 let fresh_pages = merge_pages [] (List.rev fresh_reversed) in
                 match Days.find_opt day state.days with
                 | None ->
                   let page = List.hd fresh_pages in
                   Days.add
                     day
                     { page
                     ; pages = fresh_pages
                     ; block_count = 0
                     ; complete = true
                     ; hidden = false
                     ; hidden_entry = None
                     }
                     days
                 | Some knowledge ->
                   let retained_ids = suffix_page_ids day in
                   let old_retained =
                     List.filter
                       (fun (page : Journal_graph_projection.page) ->
                          List.mem page.id retained_ids)
                       knowledge.pages
                   in
                   let pages = merge_pages fresh_pages old_retained in
                   let page =
                     if List.exists
                          (fun (page : Journal_graph_projection.page) ->
                             String.equal page.id knowledge.page.id)
                          pages
                     then knowledge.page
                     else List.hd pages
                   in
                   Days.add
                     day
                     { knowledge with
                       page
                     ; pages
                     ; hidden = false
                     ; hidden_entry = None
                     }
                     days)
              feed_pages
              state.days
          in
          let slots = Rrbvec.append prefix suffix in
          { state with
            slots = slots
          ; days
          ; pending = None
          }
          |> finish_change state))
  | _ -> state
;;

let refresh_feed (state : t) ~generation ~complete (feed : Journal_graph_projection.feed) =
  match state.pending, feed.prioritized_day with
  | Some (expected, Feed { cursor = None }), Some today when expected = generation ->
    let fresh_ids =
      List.fold_left
        (fun ids (d : Journal_graph_projection.day_feed) ->
           List.fold_left
             (fun ids (e : Journal_graph_projection.timeline_entry) ->
                Entries.add
                  (Journal_model.id e.block)
                  (Journal_model.journal_day e.block)
                  ids)
             ids
             d.entries)
        Entries.empty
        feed.days
    in
    let removed = ref Days.empty in
    let slots =
      filter_slots
        (function
          | Top_level e ->
            let day = Journal_model.journal_day e.block in
            (match Entries.find_opt (Journal_model.id e.block) fresh_ids with
             | Some target when target <> day ->
               removed
               := Days.update day (fun n -> Some (1 + Option.value n ~default:0)) !removed;
               false
             | _ -> true)
          | _ -> true)
        state.slots
    in
    let days =
      Days.fold
        (fun day n ->
           Days.update
             day
             (Option.map (fun k -> { k with block_count = max 0 (k.block_count - n) })))
        !removed
        state.days
    in
    let cleaned = { state with slots; days } in
    let today_slots =
      filter_slots (fun slot -> slot_day slot = Some today) cleaned.slots
    in
    let today_state =
      { cleaned with
        slots = today_slots
      ; days = Days.filter (fun day _ -> day = today) days
      }
    in
    let today_feeds =
      List.filter
        (fun (d : Journal_graph_projection.day_feed) -> d.page.day = today)
        feed.days
    in
    let today_continuation =
      match feed.continuation with
      | Some cursor
        when Option.is_some cursor.after_page
             && (match cursor.before_day, cursor.skipped_day with
                 | None, Some skipped -> skipped = today
                 | Some day, _ -> day = today
                 | None, None -> false) ->
        feed.continuation
      | _ -> None
    in
    let today_value =
      { feed with
        days = today_feeds
      ; continuation = today_continuation
      ; prioritized_day = None
      }
    in
    let today_state =
      refresh_chronological_feed today_state ~generation ~complete today_value
      |> fun state ->
      { state with
        slots =
          filter_slots
            (function
              | Feed_continuation _ -> false
              | _ -> true)
            state.slots
      }
    in
    let chronological =
      { cleaned with
        slots = filter_slots (fun slot -> slot_day slot <> Some today) cleaned.slots
      ; days = Days.remove today days
      }
    in
    let chronological_days =
      List.filter
        (fun (d : Journal_graph_projection.day_feed) -> d.page.day <> today)
        feed.days
    in
    let chronological_value =
      { feed with days = chronological_days; prioritized_day = None }
    in
    let chronological =
      if chronological_days = []
      then { chronological with pending = None }
      else
        refresh_chronological_feed chronological ~generation ~complete chronological_value
    in
    let chronological =
      if chronological_days <> []
      then chronological
      else (
        let slots =
          filter_slots
            (function
              | Feed_continuation _ -> false
              | _ -> true)
            chronological.slots
        in
        let slots =
          match feed.continuation with
          | None -> slots
          | Some cursor -> Rrbvec.push_back slots (Feed_continuation { cursor })
        in
        { chronological with slots })
    in
    let index =
      find_slot_index
        (fun slot ->
           Option.fold ~none:true ~some:(fun day -> day < today) (slot_day slot))
        chronological.slots
      |> Option.value ~default:(Rrbvec.length chronological.slots)
    in
    let slots = splice chronological.slots index index today_state.slots in
    let days =
      Days.union (fun _ _ today -> Some today) chronological.days today_state.days
    in
    { chronological with slots; days } |> finish_change state
  | _ -> refresh_chronological_feed state ~generation ~complete feed
;;
let append_timeline_entry_page
      (state : t)
      ~generation
      (page : Journal_graph_projection.timeline_entry_page)
  =
  match state.pending with
  | Some (expected_generation, Day { day; page_id; after })
    when Int64.equal expected_generation generation ->
    (match
       find_slot_index
         (function
           | Day_continuation candidate ->
             candidate.day = day
             && String.equal candidate.page_id page_id
             && candidate.after = after
           | _ -> false)
         state.slots
     with
     | None -> state
     | Some continuation_index ->
       let before = state in
       let start =
         find_slot_index
           (function
             | Top_level entry
               when Journal_model.journal_day entry.block = day
                    && String.equal (Journal_model.page_id entry.block) page_id ->
               (match after with
                | None -> true
                | Some cursor ->
                  let order =
                    String.compare
                      (Journal_model.sibling_order entry.block)
                      cursor.Journal_graph_projection.after_sibling_order
                  in
                  order > 0
                  || (order = 0
                      && String.compare
                           (Journal_model.id entry.block)
                           cursor.after_block_id
                         > 0))
             | _ -> false)
           (slice state.slots 0 continuation_index)
         |> Option.value ~default:continuation_index
       in
       let retained = slice state.slots start continuation_index in
       let add_entry entries (entry : Journal_graph_projection.timeline_entry) =
         Entries.add (Journal_model.id entry.block) entry entries
       in
       let entries =
         Rrbvec.fold_left
           (fun entries -> function
              | Top_level entry -> add_entry entries entry
              | _ -> entries)
           Entries.empty
           retained
       in
       let entries =
         List.fold_left add_entry entries page.entries
         |> Entries.bindings
         |> List.map snd
         |> List.sort
              (fun
                  (left : Journal_graph_projection.timeline_entry)
                   (right : Journal_graph_projection.timeline_entry)
                 -> compare_blocks left.block right.block)
       in
       let state =
         update_day state day (fun knowledge ->
           { knowledge with
             block_count =
               knowledge.block_count + List.length entries - Rrbvec.length retained
           ; complete = Option.is_none page.continuation
           })
       in
       let replacement =
         List.map (fun entry -> Top_level entry) entries
         @
         match page.continuation with
         | None -> []
         | Some continuation ->
           [ Day_continuation { day; page_id; after = Some continuation } ]
       in
       let slots =
         splice state.slots start (continuation_index + 1) (Rrbvec.of_list replacement)
       in
       let state = { state with slots; pending = None } |> finish_change before in
       let request = Day { day; page_id; after } in
       let successor =
         Option.map
           (fun after -> Day { day; page_id; after = Some after })
           page.continuation
       in
       if successor = Some request
       then stop_visible_drain state
       else complete_visible_request ?successor state request)
  | Some _ | None -> state
;;

let point_entry (state : t) block_id =
  match
    Rrbvec.find_map
      (function
        | Top_level e when Journal_model.id e.block = block_id -> Some e
        | _ -> None)
      state.slots
  with
  | Some _ as entry -> entry
  | None ->
    Days.fold
      (fun _ k found ->
         match found, k.hidden_entry with
         | None, Some e when Journal_model.id e.block = block_id -> Some e
         | _ -> found)
      state.days
      None
;;

let point_in_loaded_range (state : t) block =
  match Journal_model.journal_day_opt block with
  | None -> false
  | Some day ->
    let page_id = Journal_model.page_id block in
    (match Days.find_opt day state.days with
     | Some k
       when List.exists
              (fun (page : Journal_graph_projection.page) ->
                 String.equal page.id page_id)
              k.pages
            && Journal_model.parent_id block = None ->
       let incomplete =
         Rrbvec.exists
           (function
             | Day_continuation candidate ->
               candidate.day = day && String.equal candidate.page_id page_id
             | _ -> false)
           state.slots
       in
       (not incomplete)
       ||
       let key = Journal_model.sibling_order block, Journal_model.id block in
       Rrbvec.exists
         (function
           | Top_level e
             when Journal_model.journal_day e.block = day
                  && String.equal (Journal_model.page_id e.block) page_id ->
             compare key (Journal_model.sibling_order e.block, Journal_model.id e.block)
             <= 0
           | Day_continuation
               { day = candidate; page_id = continuation_page; after = Some cursor }
             when candidate = day && String.equal continuation_page page_id ->
             compare key (cursor.after_sibling_order, cursor.after_block_id) <= 0
           | _ -> false)
         state.slots
     | _ -> false)
;;

let location_changed old fresh =
  Journal_model.page_id old <> Journal_model.page_id fresh
  || Journal_model.journal_day_opt old <> Journal_model.journal_day_opt fresh
  || Journal_model.parent_id old <> Journal_model.parent_id fresh
  || Journal_model.sibling_order old <> Journal_model.sibling_order fresh
;;

let relocate_point (before : t) (entry : Journal_graph_projection.timeline_entry) =
  let id = Journal_model.id entry.block in
  let fits = point_in_loaded_range before entry.block && not (empty_parent entry) in
  let removed = ref Days.empty in
  let slots =
    filter_slots
      (function
        | Top_level e when Journal_model.id e.block = id ->
          let day = Journal_model.journal_day e.block in
          removed
          := Days.update day (fun n -> Some (1 + Option.value n ~default:0)) !removed;
          false
        | _ -> true)
      before.slots
  in
  let days =
    Days.mapi
      (fun day k ->
         let hidden =
           Option.fold
             ~none:false
             ~some:(fun (e : Journal_graph_projection.timeline_entry) ->
               Journal_model.id e.block = id)
             k.hidden_entry
         in
         { k with
           block_count =
             max
               0
               (k.block_count
                - Option.value (Days.find_opt day !removed) ~default:0
                - if hidden && k.hidden then 1 else 0)
         ; hidden_entry = (if hidden then None else k.hidden_entry)
         ; hidden = k.hidden && not hidden
         })
      before.days
  in
  let state = { before with slots; days } in
  let state =
    Days.fold (fun day _ state -> invalidate_recovery_for_day state day) !removed state
    |> fun state ->
    invalidate_recovery_for_day state (Journal_model.journal_day entry.block)
  in
  let state =
    if not fits
    then state
    else (
      let day = Journal_model.journal_day entry.block in
      let slots = insert_entry state.slots entry in
      let slots =
        if
          day <> state.today
          && not
               (Rrbvec.exists
                  (function
                    | Day_heading p -> p.day = day
                    | _ -> false)
                  slots)
        then insert_day_slots slots day [ Day_heading (Days.find day state.days).page ]
        else slots
      in
      { state with
        slots
      ; days =
          Days.update
            day
            (Option.map (fun k ->
               { k with
                 block_count = k.block_count + 1
               ; hidden = false
               ; hidden_entry = None
               }))
            state.days
      })
  in
  finish_change before state
;;

let refresh_child_preview replacement (entry : Journal_graph_projection.timeline_entry) =
  if
    Journal_model.parent_id replacement = Some (Journal_model.id entry.block)
    && Journal_model.page_id replacement = Journal_model.page_id entry.block
  then (
    let summary =
      Journal_graph_projection.
        { block_id = Journal_model.id replacement
        ; source = Journal_model.source replacement
        ; asset_file_type = Journal_model.asset_file_type replacement
        }
    in
    if
      List.exists
        (fun (child : Journal_graph_projection.child_summary) ->
           child.block_id = summary.block_id && child <> summary)
        entry.child_summaries
    then
      Some
        { entry with
          child_summaries =
            List.map
              (fun (child : Journal_graph_projection.child_summary) ->
                 if child.block_id = summary.block_id then summary else child)
              entry.child_summaries
        }
    else None)
  else None
;;

let replace_block (state : t) replacement =
  match point_entry state (Journal_model.id replacement) with
  | Some old when location_changed old.block replacement ->
    relocate_point state { old with block = replacement }
  | _ ->
    let state =
      invalidate_recovery_for_day state (Journal_model.journal_day replacement)
    in
    let replacement_id = Journal_model.id replacement in
    let before = state in
    let retained = ref false in
    let hidden_match = ref false in
    let restore_in_place = ref false in
    let state =
      update_day state (Journal_model.journal_day replacement) (fun knowledge ->
        match knowledge.hidden_entry with
        | Some entry when String.equal (Journal_model.id entry.block) replacement_id ->
          hidden_match := true;
          restore_in_place := not knowledge.hidden;
          let entry = { entry with block = replacement } in
          { knowledge with
            hidden_entry = Some entry
          ; block_count =
              (if empty_parent entry
               then knowledge.block_count
               else max 1 knowledge.block_count)
          }
        | Some entry ->
          (match refresh_child_preview replacement entry with
           | Some entry -> { knowledge with hidden_entry = Some entry }
           | None -> knowledge)
        | None -> knowledge)
    in
    let slots =
      update_slots
        (function
          | Top_level entry
            when String.equal (Journal_model.id entry.block) replacement_id ->
            retained := true;
            Some (Top_level { entry with block = replacement })
          | Top_level entry ->
            Option.map
              (fun entry -> Top_level entry)
              (refresh_child_preview replacement entry)
          | _ -> None)
        state.slots
    in
    let state = { state with slots } in
    let entry =
      match
        Option.bind
          (Days.find_opt (Journal_model.journal_day replacement) state.days)
          (fun knowledge -> knowledge.hidden_entry)
      with
      | Some entry when Journal_model.id entry.block = replacement_id -> entry
      | _ -> { Journal_graph_projection.block = replacement; child_summaries = [] }
    in
    let state =
      if
        (not !retained)
        && ((not !hidden_match) || !restore_in_place)
        && Journal_model.parent_id replacement = None
        && (not (empty_parent entry))
        && point_in_loaded_range state replacement
      then
        { state with slots = insert_entry state.slots entry }
        |> fun state ->
        update_day state (Journal_model.journal_day replacement) (fun k ->
          { k with
            block_count = (k.block_count + if !hidden_match then 0 else 1)
          ; hidden_entry = (if !hidden_match then None else k.hidden_entry)
          })
      else state
    in
    finish_change before state
;;

let replace_timeline_entry
      (state : t)
      (replacement : Journal_graph_projection.timeline_entry)
  =
  match point_entry state (Journal_model.id replacement.block) with
  | Some old when location_changed old.block replacement.block ->
    relocate_point state replacement
  | _ ->
    let state =
      invalidate_recovery_for_day
        state
        (Journal_model.journal_day replacement.Journal_graph_projection.block)
    in
    let replacement_id = Journal_model.id replacement.Journal_graph_projection.block in
    let before = state in
    let retained = ref false in
    let hidden_match = ref false in
    let restore_in_place = ref false in
    let state =
      update_day state (Journal_model.journal_day replacement.block) (fun knowledge ->
        match knowledge.hidden_entry with
        | Some entry when String.equal (Journal_model.id entry.block) replacement_id ->
          hidden_match := true;
          restore_in_place := not knowledge.hidden;
          { knowledge with
            hidden_entry = Some replacement
          ; block_count =
              (if empty_parent replacement
               then knowledge.block_count
               else max 1 knowledge.block_count)
          }
        | _ -> knowledge)
    in
    let slots =
      update_slots
        (function
          | Top_level entry
            when String.equal (Journal_model.id entry.block) replacement_id ->
            retained := true;
            Some (Top_level replacement)
          | _ -> None)
        state.slots
    in
    let state = { state with slots } in
    let day = Journal_model.journal_day replacement.block in
    let state =
      if
        (not !retained)
        && ((not !hidden_match) || !restore_in_place)
        && (not (empty_parent replacement))
        && Journal_model.parent_id replacement.block = None
        && point_in_loaded_range state replacement.block
      then
        { state with slots = insert_entry state.slots replacement }
        |> fun state ->
        update_day state day (fun k ->
          { k with
            block_count = (k.block_count + if !hidden_match then 0 else 1)
          ; hidden_entry = (if !hidden_match then None else k.hidden_entry)
          })
      else state
    in
    finish_change before state
;;

let replace_timeline_entries
      (state : t)
      ~(page : Journal_graph_projection.page)
      ~entries
      ~continuation
  =
  let before = state in
  let ids =
    Rrbvec.fold_left
      (fun ids (entry : Journal_graph_projection.timeline_entry) ->
         Entries.add (Journal_model.id entry.block) () ids)
      Entries.empty
      entries
  in
  let slots =
    filter_slots
      (function
        | Top_level e ->
          not
            (Journal_model.page_id e.block = page.id
             || Entries.mem (Journal_model.id e.block) ids)
        | Day_heading p -> p.day <> page.day
        | Day_continuation c ->
          not (c.day = page.day && String.equal c.page_id page.id)
        | Feed_continuation _ -> true)
      state.slots
  in
  let days =
    Days.mapi
      (fun _ knowledge ->
         let hidden =
           Option.fold
             ~none:false
             ~some:(fun (e : Journal_graph_projection.timeline_entry) ->
               Entries.mem (Journal_model.id e.block) ids)
             knowledge.hidden_entry
         in
         { knowledge with
           hidden_entry = (if hidden then None else knowledge.hidden_entry)
         ; hidden = knowledge.hidden && not hidden
         })
      state.days
  in
  let days =
    match Days.find_opt page.day days with
    | None ->
      Days.add
        page.day
        { page
        ; pages = [ page ]
        ; block_count = 0
        ; complete = true
        ; hidden = false
        ; hidden_entry = None
        }
        days
    | Some knowledge ->
      let pages = add_page knowledge.pages page in
      Days.add
        page.day
        { knowledge with
          page =
            (if String.equal knowledge.page.id page.id || knowledge.hidden
             then page
             else knowledge.page)
        ; pages
        ; hidden = false
        ; hidden_entry = None
        }
        days
  in
  let sorted_entries =
    Rrbvec.to_list entries
    |> List.sort
         (fun (left : Journal_graph_projection.timeline_entry)
           (right : Journal_graph_projection.timeline_entry) ->
            compare_blocks left.block right.block)
  in
  let body =
    List.map (fun entry -> Top_level entry) sorted_entries
    @
    match continuation with
    | None -> []
    | Some after ->
      [ Day_continuation { day = page.day; page_id = page.id; after = Some after } ]
  in
  let slots =
    if page.day <> state.today
       && not
            (Rrbvec.exists
               (function
                 | Day_heading header -> header.day = page.day
                 | _ -> false)
               slots)
    then insert_day_slots slots page.day [ Day_heading page ]
    else slots
  in
  let slots =
    if body = []
    then slots
    else insert_page_region slots page.day page.id (Rrbvec.of_list body)
  in
  let pending =
    match state.pending with
    | Some (_, Day request)
      when request.day = page.day && String.equal request.page_id page.id ->
      None
    | value -> value
  in
  let recovery =
    match state.recovery with
    | Some r when r.day = page.day && String.equal r.page_id page.id -> None
    | value -> value
  in
  { state with
    slots
  ; days
  ; pending
  ; recovery
  ; day_failures = remove_day_failure state ~day:page.day ~page_id:page.id
  }
  |> finish_change before
;;

let replace_timeline_entry_page state ~page (replacement : Journal_graph_projection.timeline_entry_page) =
  replace_timeline_entries state ~page ~entries:(Rrbvec.of_list replacement.entries)
    ~continuation:replacement.continuation
;;

let apply_timeline_entry_page
      (state : t)
      ~generation
      (page : Journal_graph_projection.timeline_entry_page)
  =
  match state.pending, state.recovery with
  | Some (expected, Day request), Some recovery
    when Int64.equal generation expected
         && request.day = recovery.day
         && String.equal request.page_id recovery.page_id ->
    let packet_count = List.length page.entries in
    let entry_ids, duplicate = List.fold_left
      (fun (ids, duplicate) (entry : Journal_graph_projection.timeline_entry) ->
        let id = Journal_model.id entry.block in
        Entries.add id () ids, duplicate || Entries.mem id ids)
      (recovery.entry_ids, false) page.entries in
    let invalid = duplicate
      || packet_count > maximum_recovery_packet
      || (Option.is_some page.continuation
          && (page.entries = [] || page.continuation = request.after)) in
    if invalid then
      terminal_day_failure state ~day:recovery.day ~page_id:recovery.page_id
        "The journal recovery returned a duplicate, oversized or nonadvancing page."
    else
    let entries = Rrbvec.append recovery.entries (Rrbvec.of_list page.entries) in
    let complete = Option.is_none page.continuation
      || Rrbvec.length entries >= recovery.target_count in
    if not complete
    then
      { state with
        pending = None
      ; recovery = Some { recovery with entries; entry_ids; next_cursor = page.continuation }
      }
    else (
      let owner_page =
        Option.bind (Days.find_opt recovery.day state.days) (fun knowledge ->
          List.find_opt
            (fun (page : Journal_graph_projection.page) ->
               String.equal page.id recovery.page_id)
            knowledge.pages)
      in
      match owner_page with
      | None ->
        terminal_day_failure
          state
          ~day:recovery.day
          ~page_id:recovery.page_id
          "This journal is no longer available."
      | Some owner_page ->
        let updated =
          replace_timeline_entries state ~page:owner_page ~entries
            ~continuation:page.continuation
        in
        let positions = ref Entries.empty in
        Rrbvec.iteri (fun index -> function
          | Top_level entry -> positions := Entries.add (Journal_model.id entry.block) index !positions
          | _ -> ()) updated.slots;
        let visible_first =
          Rrbvec.find_map (fun id -> Entries.find_opt id !positions) recovery.anchor_ids
          |> Option.value ~default:(
            find_slot_index (fun slot -> slot_key slot = "day:" ^ string_of_int recovery.day) updated.slots
            |> Option.value ~default:state.visible_first)
        in
        { updated with
          visible_first
        ; visible_last_exclusive =
            min
              (Rrbvec.length updated.slots)
              (visible_first + max 1 (state.visible_last_exclusive - state.visible_first))
        ; visible_demand = Option.map (fun _ -> []) state.visible_demand
        })
  | _, Some _ -> state
  | _, None -> append_timeline_entry_page state ~generation page
;;

let apply_feed (state : t) ~generation (feed : Journal_graph_projection.feed) =
  match state.pending with
  | Some (expected, Day { day; page_id; after }) when generation = expected ->
    let rec split older = function
      | [] -> None, List.rev older
      | (candidate : Journal_graph_projection.day_feed) :: rest
        when candidate.page.day = day
             && String.equal candidate.page.id page_id ->
        Some candidate, List.rev_append older rest
      | candidate :: rest -> split (candidate :: older) rest
    in
    let first, older = split [] feed.days in
    let page : Journal_graph_projection.timeline_entry_page =
      match first with
      | None -> { entries = []; continuation = None }
      | Some first -> { entries = first.entries; continuation = first.continuation }
    in
    let updated = apply_timeline_entry_page state ~generation page in
    if updated == state || updated.recovery <> None
    then updated
    else (
      let merged = merge_feed_days updated older in
      let slots =
        filter_slots
          (function
            | Feed_continuation _ -> false
            | _ -> true)
          merged.slots
      in
      let slots =
        match feed.continuation with
        | Some cursor -> Rrbvec.push_back slots (Feed_continuation { cursor })
        | None -> slots
      in
      let merged = { merged with slots } |> finish_change state in
      let request = Day { day; page_id; after } in
      let successor =
        Rrbvec.fold_left
          (fun next slot ->
             match request_of_slot slot with
             | Some r -> Some r
             | None -> next)
          None
          slots
      in
      complete_visible_request ?successor merged request)
  | _ -> apply_feed_dates state ~generation feed
;;
let next_request (state : t) =
  if Option.is_some state.pending
  then None
  else (
    match state.recovery with
    | Some recovery ->
      Some
        (Day
           { day = recovery.day
           ; page_id = recovery.page_id
           ; after = recovery.next_cursor
           })
    | None -> Option.bind state.visible_demand (next_visible_request state))
;;

let pending_request (state : t) = state.pending

type jump_decision =
  | Jump_scroll of string * string * Journal_view.View.Native_list.anchor
  | Jump_load of int * string * Journal_graph_projection.block_cursor option
  | Jump_none

let scan_day (state : t) day =
  let last_block = ref None in
  let continuation = ref None in
  Rrbvec.iteri
    (fun index slot ->
       match slot with
       | Top_level entry when Journal_model.journal_day entry.block = day ->
         last_block := Some (index, slot_key slot)
       | Day_continuation candidate
         when candidate.day = day && Option.is_none !continuation ->
         continuation :=
           Some (index, slot_key slot, candidate.page_id, candidate.after)
       | Day_heading _ | Top_level _ | Day_continuation _ | Feed_continuation _ -> ())
    state.slots;
  !last_block, !continuation
;;

let visible_primary_day (state : t) =
  let last = min (Rrbvec.length state.slots) state.visible_last_exclusive in
  let rec scan index =
    if index >= last
    then None
    else (
      match Rrbvec.nth_opt state.slots index with
      | Some slot ->
        (match slot_day slot with
         | Some day -> Some day
         | None -> scan (index + 1))
      | None -> scan (index + 1))
  in
  match scan (max 0 state.visible_first) with
  | Some day -> day
  | None ->
    Option.fold
      ~none:state.today
      ~some:(fun slot -> Option.value (slot_day slot) ~default:state.today)
      (Rrbvec.nth_opt state.slots (min state.visible_first (max 0 (Rrbvec.length state.slots - 1))))
;;

let jump_key_day (state : t) key =
  Rrbvec.find_map
    (fun slot -> if String.equal (slot_key slot) key then slot_day slot else None)
    state.slots
;;

let key_visible_in_range (state : t) key ~first_index ~last_exclusive =
  match find_slot_index (fun slot -> String.equal (slot_key slot) key) state.slots with
  | Some index -> index >= first_index && index < last_exclusive
  | None -> false
;;

let key_visible (state : t) key =
  key_visible_in_range
    state
    key
    ~first_index:state.visible_first
    ~last_exclusive:state.visible_last_exclusive
;;

let jump_primary_day (state : t) =
  match Option.bind state.jump_key (jump_key_day state) with
  | Some day -> day
  | None -> visible_primary_day state
;;

let older_jump_target (state : t) day =
  let found = ref None in
  Rrbvec.iter
    (fun slot ->
       if Option.is_none !found
       then (
         match slot with
         | Top_level entry when Journal_model.journal_day entry.block < day ->
           found :=
             Some
               (Jump_scroll
                  ( string_of_int (Journal_model.journal_day entry.block)
                  , slot_key slot
                  , Journal_view.View.Native_list.Top ))
         | Feed_continuation _ ->
           found := Some (Jump_scroll ("older-days", slot_key slot, Journal_view.View.Native_list.Top))
         | Day_heading _ | Top_level _ | Day_continuation _ -> ()))
    state.slots;
  Option.value !found ~default:Jump_none
;;

let jump_decision (state : t) day =
  let last_block, continuation = scan_day state day in
  match continuation with
  | Some (_, _, page_id, after) -> Jump_load (day, page_id, after)
  | None ->
    let complete =
      Option.fold ~none:true ~some:(fun knowledge -> knowledge.complete) (Days.find_opt day state.days)
    in
    if not complete
    then Jump_none
    else (
      match last_block with
      | Some (_, key) when not (key_visible state key) ->
        Jump_scroll (string_of_int day, key, Journal_view.View.Native_list.Center)
      | Some _ | None -> older_jump_target state day)
;;

let jump_request (state : t) =
  Option.bind state.jump_day (fun day ->
    let _, continuation = scan_day state day in
    Option.map
      (fun (_, _, page_id, after) -> Day { day; page_id; after })
      continuation)
;;

let enqueue_jump_load (state : t) day page_id after =
  let request = Day { day; page_id; after } in
  if not (request_is_retained state request)
  then { state with jump_day = None }
  else (
    let visible_demand =
      match state.visible_demand with
      | None -> Some [ request ]
      | Some requests when List.mem request requests -> state.visible_demand
      | Some requests -> Some (request :: requests)
    in
    { state with jump_day = Some day; visible_demand })
;;

let scroll_jump (state : t) section key anchor =
  match state.scroll_target with
  | Some _ -> state
  | None ->
    let token = Int64.succ state.scroll_generation in
    { state with
      scroll_generation = token
    ; scroll_target = Some (token, section, key, anchor, true)
    ; scroll_outcome = None
    ; jump_day = None
    ; jump_key = None
    }
;;

let request_jump_down (state : t) =
  if Option.is_some state.scroll_target || Option.is_some state.jump_day
  then state
  else (
    let day = jump_primary_day state in
    match jump_decision state day with
    | Jump_scroll (section, key, anchor) -> scroll_jump state section key anchor
    | Jump_load (day, page_id, after) -> enqueue_jump_load state day page_id after
    | Jump_none -> state)
;;

let jump_down_available (state : t) =
  if Option.is_some state.scroll_target || Option.is_some state.jump_day
  then false
  else jump_decision state (jump_primary_day state) <> Jump_none
;;

let continue_jump (state : t) =
  match state.jump_day with
  | None -> state
  | Some day when Option.is_some (day_error state ~day) -> { state with jump_day = None }
  | Some day ->
    (match jump_decision state day with
     | Jump_scroll (section, key, anchor) ->
       let next = scroll_jump state section key anchor in
       if next == state then { state with jump_day = None } else next
     | Jump_load (day, page_id, after) -> enqueue_jump_load state day page_id after
     | Jump_none -> { state with jump_day = None })
;;

let request_top (state : t) =
  match state.scroll_target with
  | Some _ -> state
  | None ->
    let token = Int64.succ state.scroll_generation in
    { state with
      scroll_generation = token
    ; scroll_target = Some (token, string_of_int state.today, "day:" ^ string_of_int state.today, Journal_view.View.Native_list.Top, false)
    ; scroll_outcome = None
    }
;;

let cancel_scroll (state : t) =
  match state.scroll_target with
  | None -> state
  | Some _ ->
    { state with scroll_target = None; scroll_outcome = Some Cancelled; jump_day = None; jump_key = None }
;;

let prepend_timeline_entry (state : t) (entry : Journal_graph_projection.timeline_entry) =
  let before = state in
  let block = entry.Journal_graph_projection.block in
  let token = Int64.succ state.scroll_generation in
  let state =
    { state with scroll_generation = token; scroll_target = None; scroll_outcome = None }
  in
  let state = invalidate_recovery_for_day state (Journal_model.journal_day block) in
  let next =
    if
      Option.fold
        ~none:false
        ~some:(fun knowledge ->
          Option.fold
            ~none:false
            ~some:(fun (entry : Journal_graph_projection.timeline_entry) ->
              String.equal
                (Journal_model.id entry.Journal_graph_projection.block)
                (Journal_model.id block))
            knowledge.hidden_entry)
        (Days.find_opt (Journal_model.journal_day block) state.days)
      || Rrbvec.exists
           (function
             | Top_level candidate ->
               String.equal (Journal_model.id candidate.block) (Journal_model.id block)
             | _ -> false)
           state.slots
    then replace_timeline_entry state entry
    else (
      let day = Journal_model.journal_day block in
      let day_known = Days.mem day state.days in
      let state =
        { state with
          days =
            Days.update
              day
              (function
                | Some knowledge ->
                  let page : Journal_graph_projection.page =
                    { id = Journal_model.page_id block
                    ; day
                    ; title = string_of_int day
                    }
                  in
                  Some
                    { knowledge with
                      block_count = knowledge.block_count + 1
                    ; pages = add_page knowledge.pages page
                    }
                | None ->
                  let page : Journal_graph_projection.page =
                    { id = Journal_model.page_id block
                    ; day
                    ; title = string_of_int day
                    }
                  in
                  Some
                    { page
                    ; pages = [ page ]
                    ; block_count = 1
                    ; complete = false
                    ; hidden = true
                    ; hidden_entry = None
                    })
              state.days
        }
      in
      let slots = insert_entry state.slots entry in
      let slots =
        if day_known
        then slots
        else (
          let index =
            find_slot_index
              (fun slot ->
                 match slot_day slot with
                 | Some candidate -> candidate < day
                 | None -> true)
              slots
            |> Option.value ~default:(Rrbvec.length slots)
          in
          splice
            slots
            index
            index
            (Rrbvec.singleton
               (Day_continuation
                  { day
                  ; page_id = Journal_model.page_id block
                  ; after = None
                  })))
      in
      { state with slots } |> finish_change before)
  in
  { next with
    visible_first = 0
  ; visible_last_exclusive =
      min
        (Rrbvec.length next.slots)
        (max 0 (before.visible_last_exclusive - before.visible_first))
  ; scroll_target =
      Rrbvec.find_map
        (function
          | Top_level entry as slot ->
            Some
              ( token
              , string_of_int (Journal_model.journal_day entry.block)
              , slot_key slot
              , Journal_view.View.Native_list.Top
              , false )
          | Day_continuation { day; _ } as slot ->
            Some (token, string_of_int day, slot_key slot, Journal_view.View.Native_list.Top, false)
          | Day_heading _ | Feed_continuation _ -> None)
        next.slots
  }
;;

let remove_block (state : t) ~block_id =
  let state =
    { state with
      days =
        Days.map
          (fun knowledge ->
             match knowledge.hidden_entry with
             | Some entry when String.equal (Journal_model.id entry.block) block_id ->
               { knowledge with
                 hidden_entry = None
               ; block_count = max 0 (knowledge.block_count - 1)
               }
             | _ -> knowledge)
          state.days
    }
  in
  let position =
    find_slot_index
      (fun slot ->
         match slot_block slot with
         | Some block -> String.equal (Journal_model.id block) block_id
         | None -> false)
      state.slots
  in
  match Option.map (fun index -> index, Rrbvec.nth state.slots index) position with
  | Some (index, Top_level entry) ->
    let block = entry.block in
    let state = invalidate_recovery_for_day state (Journal_model.journal_day block) in
    let stop = index + 1 in
    let slots = splice state.slots index stop Rrbvec.empty in
    let total_count = Rrbvec.length slots in
    let deleted =
      { state with
        days =
          Days.update
            (Journal_model.journal_day block)
            (Option.map (fun knowledge ->
               { knowledge with block_count = max 0 (knowledge.block_count - 1) }))
            state.days
      ; slots
      ; visible_first = min state.visible_first total_count
      ; visible_last_exclusive = min state.visible_last_exclusive total_count
      ; pending = None
      }
      |> sync_slot_days
      |> normalize_days
      |> preserve_anchor state
    in
    prune_days deleted
  | None | Some (_, (Day_heading _ | Day_continuation _ | Feed_continuation _)) -> state
;;

let observe_visible_range (state : t) ~first_index ~last_exclusive =
  let first_index = max 0 (min (Rrbvec.length state.slots) first_index) in
  let last_exclusive = max first_index (min (Rrbvec.length state.slots) last_exclusive) in
  let requests = visible_requests state ~first_index ~last_exclusive in
  let requests =
    match jump_request state with
    | Some request when not (List.mem request requests) -> request :: requests
    | Some _ | None -> requests
  in
  let jump_key =
    match state.jump_key with
    | Some key when key_visible_in_range state key ~first_index ~last_exclusive -> Some key
    | Some _ | None -> None
  in
  { state with
    visible_first = first_index
  ; visible_last_exclusive = last_exclusive
  ; visible_demand = Some requests
  ; jump_key
  }
;;

let equal_presentation (left : t) (right : t) =
  left == right
  || (left.slots == right.slots
      && left.today = right.today
      && left.day_failures == right.day_failures
      && (left.day_failures = []
          || Option.is_some left.pending = Option.is_some right.pending))
;;

let retained_slot (state : t) index = Rrbvec.nth_opt state.slots index
let fold_slots f initial (state : t) = Rrbvec.fold_left f initial state.slots

let has_retained (state:t) = not (Days.is_empty state.days)

let retired ~before ~after =
  if before.slots == after.slots && before.days == after.days then
    Rrbvec.empty, Rrbvec.empty
  else (
    let old_entries = Hashtbl.create 8 and new_entries = Hashtbl.create 8 in
    let add entries (entry:Journal_graph_projection.timeline_entry) =
      Hashtbl.replace entries (Journal_model.id entry.block) entry in
    let add_slot entries = function Top_level entry -> add entries entry | _ -> () in
    if before.slots != after.slots then (
      if Rrbvec.length before.slots = Rrbvec.length after.slots then
        Rrbvec.iter2 (fun old fresh -> if old != fresh then (
          add_slot old_entries old; add_slot new_entries fresh)) before.slots after.slots
      else (
        Rrbvec.iter (add_slot old_entries) before.slots;
        Rrbvec.iter (add_slot new_entries) after.slots));
    let pages = ref Rrbvec.empty in
    if before.days != after.days then (
      Days.iter (fun day knowledge ->
        let fresh = Days.find_opt day after.days in
        let fresh_ids =
          match fresh with
          | None -> []
          | Some fresh ->
            List.map
              (fun (page : Journal_graph_projection.page) -> page.id)
              fresh.pages
        in
        List.iter
          (fun (page : Journal_graph_projection.page) ->
             if not (List.mem page.id fresh_ids) then
               pages := Rrbvec.push_back !pages page)
          knowledge.pages;
        let fresh_hidden = Option.bind fresh (fun knowledge -> knowledge.hidden_entry) in
        if not (Option.equal ( == ) knowledge.hidden_entry fresh_hidden) then (
          Option.iter (add old_entries) knowledge.hidden_entry;
          Option.iter (add new_entries) fresh_hidden)) before.days;
      Days.iter (fun day knowledge ->
        if not (Days.mem day before.days) then
          Option.iter (add new_entries) knowledge.hidden_entry) after.days);
    let pages = if Rrbvec.is_empty !pages then !pages else (
      let retained_pages = Hashtbl.create (Days.cardinal after.days) in
      Days.iter (fun _ knowledge ->
        List.iter
          (fun (page : Journal_graph_projection.page) ->
             Hashtbl.replace retained_pages page.id ())
          knowledge.pages) after.days;
      let seen = Hashtbl.create (Rrbvec.length !pages) in
      Rrbvec.filter (fun (page:Journal_graph_projection.page) ->
        not (Hashtbl.mem retained_pages page.id)
        && not (Hashtbl.mem seen page.id)
        && (Hashtbl.replace seen page.id (); true)) !pages) in
    let entries = Hashtbl.to_seq old_entries |> Seq.filter_map (fun (id,entry) ->
      let replacement = Hashtbl.find_opt new_entries id in
      if Option.exists (( == ) entry) replacement then None else Some (entry,replacement))
      |> Rrbvec.of_seq in
    pages, entries)
;;

let find_block (state : t) ~block_id =
  let visible =
    Rrbvec.find_map
      (fun slot ->
         match slot_block slot with
         | Some block when String.equal (Journal_model.id block) block_id -> Some block
         | _ -> None)
      state.slots
  in
  match visible with
  | Some _ -> visible
  | None ->
    Days.fold
      (fun _ knowledge found ->
         match found, knowledge.hidden_entry with
         | None, Some entry when String.equal (Journal_model.id entry.block) block_id ->
           Some entry.block
         | _ -> found)
      state.days
      None
;;

let retained_slot_count (state : t) = Rrbvec.length state.slots
let today (state : t) = state.today
let set_today (state : t) ~today = { state with today }
let first_visible_index (state : t) = state.visible_first
let scroll_generation (state : t) = state.scroll_generation
let scroll_target (state : t) = state.scroll_target
let scroll_outcome (state : t) = state.scroll_outcome

let complete_scroll state ~token ~outcome =
  match state.scroll_target with
  | Some (current, _, key, _, animated) when current = token ->
    let jump_key =
      match outcome, animated with
      | Journal_view.Event.Payload.Succeeded, true -> Some key
      | _ -> None
    in
    { state with scroll_target = None; scroll_outcome = Some outcome; jump_key }
  | None | Some _ -> state
;;

let step state event =
  let refresh_visible_demand updated =
    match state.pending, updated.pending, state.visible_demand with
    | Some (_, Feed { cursor = None }), None, Some _ ->
      observe_visible_range
        updated
        ~first_index:updated.visible_first
        ~last_exclusive:updated.visible_last_exclusive
    | _ -> updated
  in
  let resume_after_completion updated =
    match state.pending, updated.pending with
    | Some _, None -> continue_jump updated
    | _ -> updated
  in
  let next =
    match event with
    | Reset { today } -> reset state ~today
    | Set_today { today } -> set_today state ~today
    | Begin_request { generation; request } -> begin_request state ~generation request
    | Apply_feed { generation; feed } ->
      apply_feed state ~generation feed |> refresh_visible_demand |> resume_after_completion
    | Refresh_feed { generation; complete; feed } ->
      refresh_feed state ~generation ~complete feed |> refresh_visible_demand
    | Fail_feed_request { generation } -> fail_feed_request state ~generation
    | Fail_day_request { generation; day; stale_cursor; message } ->
      fail_day_request state ~generation ~day ~stale_cursor ~message
    | Retry_day { day } -> retry_day state ~day
    | Replace_block block -> replace_block state block
    | Remove_block { block_id } -> remove_block state ~block_id
    | Replace_timeline_entry entry -> replace_timeline_entry state entry
    | Replace_timeline_entry_page { page; value } ->
      resume_after_completion (replace_timeline_entry_page state ~page value)
    | Prepend_timeline_entry entry -> prepend_timeline_entry state entry
    | Observe_visible_range { first_index; last_exclusive } ->
      observe_visible_range state ~first_index ~last_exclusive
    | Request_jump_down -> request_jump_down state
    | Request_top -> request_top state
    | Cancel_scroll -> cancel_scroll state
    | Complete_scroll { token; outcome } -> complete_scroll state ~token ~outcome
  in
  { next; effects = [] }
;;

let show_input_event = function
  | Reset _ -> "Reset"
  | Set_today _ -> "Set_today"
  | Begin_request { generation; request } ->
    let kind = match request with
      | Feed { cursor = None } -> "initial feed"
      | Feed { cursor = Some _ } -> "older feed"
      | Day _ -> "day"
    in
    Printf.sprintf "Begin_request(%Ld, %s)" generation kind
  | Apply_feed { generation; _ } -> Printf.sprintf "Apply_feed(%Ld)" generation
  | Refresh_feed { generation; complete; _ } ->
    Printf.sprintf "Refresh_feed(%Ld, complete=%b)" generation complete
  | Fail_feed_request { generation } -> Printf.sprintf "Fail_feed_request(%Ld)" generation
  | Fail_day_request { generation; stale_cursor; _ } ->
    Printf.sprintf "Fail_day_request(%Ld, stale_cursor=%b)" generation stale_cursor
  | Retry_day _ -> "Retry_day"
  | Replace_block _ -> "Replace_block"
  | Remove_block _ -> "Remove_block"
  | Replace_timeline_entry _ -> "Replace_timeline_entry"
  | Replace_timeline_entry_page _ -> "Replace_timeline_entry_page"
  | Prepend_timeline_entry _ -> "Prepend_timeline_entry"
  | Observe_visible_range { first_index; last_exclusive } ->
    Printf.sprintf "Observe_visible_range(%d, %d)" first_index last_exclusive
  | Request_jump_down -> "Request_jump_down"
  | Request_top -> "Request_top"
  | Cancel_scroll -> "Cancel_scroll"
  | Complete_scroll { token; _ } -> Printf.sprintf "Complete_scroll(%Ld)" token
;;

let show state =
  Printf.sprintf
    "Timeline(slots=%d, visible=[%d,%d), pending=%b, recovery=%b, failed_days=%d, scroll=%Ld, target=%b)"
    (retained_slot_count state)
    state.visible_first
    state.visible_last_exclusive
    (Option.is_some state.pending)
    (Option.is_some state.recovery)
    (List.length state.day_failures)
    state.scroll_generation
    (Option.is_some state.scroll_target)
;;

module Test = struct
  type nonrec t = t
  type nonrec config = config
  type nonrec init_error = init_error
  type nonrec input_event = input_event
  type nonrec output_instruction = output_instruction
  type nonrec transition = transition =
    { next : t
    ; effects : output_instruction list
    }

  let initial = initial
  let step = step
  let show = show
  let show_input_event = show_input_event

  let precond state = function
    | Begin_request { generation; request = Feed { cursor = None } } ->
      (match pending_request state with
       | None -> true
       | Some (active, _) -> Int64.compare generation active > 0)
    | Begin_request { request; _ } -> next_request state = Some request
    | Retry_day { day } -> pending_request state = None && day_error state ~day <> None
    | _ -> true
  ;;

  let same_scroll before after =
    scroll_generation after = scroll_generation before
    && scroll_target after = scroll_target before
    && scroll_outcome after = scroll_outcome before
  ;;

  let retains_continuation state request =
    fold_slots
      (fun retained slot ->
         retained
         || match slot, request with
            | Day_continuation slot, Day request ->
              slot.day = request.day
              && String.equal slot.page_id request.page_id
              && slot.after = request.after
            | Feed_continuation slot, Feed { cursor = Some cursor } -> slot.cursor = cursor
            | _ -> false)
      false
      state
  ;;

  let valid_jump_target state day section key anchor =
    let last, continuation = scan_day state day in
    day_error state ~day = None
    && continuation = None
    && Option.fold ~none:true ~some:(fun knowledge -> knowledge.complete) (Days.find_opt day state.days)
    && match last with
       | Some (index, last_key)
         when index < state.visible_first || index >= state.visible_last_exclusive ->
         anchor = Journal_view.View.Native_list.Center
         && section = string_of_int day && key = last_key
       | _ ->
         let first_older =
           Rrbvec.find_map
             (fun slot ->
                match slot with
                | Top_level entry when Journal_model.journal_day entry.block < day ->
                  Some (string_of_int (Journal_model.journal_day entry.block), slot_key slot)
                | Feed_continuation _ -> Some ("older-days", slot_key slot)
                | _ -> None)
             state.slots
         in
         anchor = Journal_view.View.Native_list.Top && first_older = Some (section, key)
  ;;

  let postcond state event { next; effects } =
    let pending = pending_request state in
    let idle = pending_request next = None in
    let same_rows = state.slots == next.slots in
    let valid_scroll =
      match event with
      | Request_top | Request_jump_down | Cancel_scroll | Complete_scroll _ | Prepend_timeline_entry _ -> true
      | Apply_feed _ | Replace_timeline_entry_page _ ->
        same_scroll state next
        || (match state.jump_day, scroll_target state, scroll_target next with
            | Some day, None, Some (token, section, key, anchor, true) ->
              next.jump_day = None
              && token = Int64.succ (scroll_generation state)
              && scroll_generation next = token
              && scroll_outcome next = None
              && valid_jump_target next day section key anchor
            | _ -> false)
      | _ -> same_scroll state next
    in
    let expected_day = match event with Reset { today } | Set_today { today } -> today | _ -> today state in
    effects = []
    && today next = expected_day
    && (idle || next_request next = None)
    && valid_scroll
    && match event with
       | Reset _ ->
         idle && next_request next = None && not (has_retained next) && retained_slot_count next = 0
       | Set_today _ -> same_rows && pending_request next = pending
       | Begin_request { generation; request } ->
         (match pending, request with
          | None, _ -> pending_request next = Some (generation, request) && same_rows
          | Some (active, _), Feed { cursor = None } when Int64.compare generation active > 0 ->
            pending_request next = Some (generation, request) && same_rows
          | _ -> next == state)
       | Refresh_feed { generation; _ } ->
         (match pending with
          | Some (active, Feed { cursor = None }) when active = generation -> idle
          | _ -> next == state)
       | Apply_feed { generation; _ } ->
         (match pending with
          | Some (active, Feed { cursor = None }) when active = generation -> idle
          | Some (active, (Feed _ as request)) when active = generation ->
            if retains_continuation state request then idle else next == state
          | Some (active, (Day { day; page_id; _ } as request)) when active = generation ->
            let can_complete =
              match state.recovery with
              | Some recovery ->
                recovery.day = day && String.equal recovery.page_id page_id
              | None -> retains_continuation state request
            in
            if can_complete then idle else next == state
          | _ -> next == state)
       | Fail_feed_request { generation } ->
         (match pending with
          | Some (active, Feed _) when active = generation ->
            let demand =
              Option.map
                (fun r ->
                   Day
                     { day = r.day
                     ; page_id = r.page_id
                     ; after = r.next_cursor
                     })
                state.recovery
            in
            idle && same_rows && next_request next = demand
          | _ -> next == state)
       | Fail_day_request { generation; day; stale_cursor; message } ->
         (match pending with
          | Some (active, Day request) when active = generation && request.day = day ->
            idle
            && same_rows
            && (if stale_cursor && request.after <> None && state.recovery = None
                then day_error next ~day = None
                     && next_request next
                        = Some
                            (Day
                               { day
                               ; page_id = request.page_id
                               ; after = None
                               })
                else day_error next ~day = Some message)
          | _ -> next == state)
       | Retry_day { day } ->
         if precond state event
         then
           idle
           && same_rows
           && day_error next ~day = None
           && (match next_request next with
               | Some (Day request) -> request.day = day && request.after = None
               | _ -> false)
         else next == state
       | Observe_visible_range { first_index; last_exclusive } ->
         let first = max 0 (min (retained_slot_count state) first_index) in
         let last = max first (min (retained_slot_count state) last_exclusive) in
         same_rows && pending_request next = pending
         && first_visible_index next = first && next.visible_last_exclusive = last
       | Request_jump_down -> true
       | Request_top ->
         (match scroll_target state with
          | Some _ -> next == state
          | None ->
            let token = Int64.succ (scroll_generation state) in
            same_rows && pending_request next = pending
            && scroll_generation next = token && scroll_outcome next = None
            && scroll_target next
            = Some
                ( token
                , string_of_int (today state)
                , "day:" ^ string_of_int (today state)
                , Journal_view.View.Native_list.Top
                , false ))
       | Cancel_scroll ->
         (match scroll_target state with
          | None -> next == state
          | Some _ ->
            same_rows && pending_request next = pending
            && scroll_generation next = scroll_generation state
            && scroll_target next = None && scroll_outcome next = Some Cancelled)
       | Complete_scroll { token; outcome } ->
         (match scroll_target state with
          | Some (active, _, _, _, _) when active = token ->
            same_rows && pending_request next = pending
            && scroll_generation next = scroll_generation state
            && scroll_target next = None && scroll_outcome next = Some outcome
          | _ -> next == state)
       | Prepend_timeline_entry _ ->
         let token = Int64.succ (scroll_generation state) in
         scroll_generation next = token && scroll_outcome next = None
         && first_visible_index next = 0
         && Option.fold ~none:true ~some:(fun (active, _, _, _, _) -> active = token) (scroll_target next)
       | Replace_timeline_entry_page { page; _ } ->
         (match pending with
          | Some (_, Day request)
            when request.day = page.day
                 && String.equal request.page_id page.id ->
            idle
          | _ -> pending_request next = pending && same_scroll state next)
       | Replace_block _ | Remove_block _ | Replace_timeline_entry _ -> true
  ;;

  let fixture_day = 20260809
  let fixture_page : Journal_graph_projection.page =
    { id = "00000002-0000-4000-8000-000000000001"; day = fixture_day; title = "Fixture day" }
  ;;

  let fixture_entry index =
    let creation_time =
      Journal_time.create
        ~instant_unix_ms:1_786_237_200_000L
        ~local_day:fixture_day
        ~local_minute_of_day:540
      |> Result.get_ok
    in
    let block =
      Journal_model.create
        ~id:(Printf.sprintf "00000001-0000-4000-8000-%012d" index)
        ~page_id:fixture_page.id
        ~journal_day:fixture_day
        ~parent_id:None
        ~sibling_order:(Printf.sprintf "%012d" index)
        ~source:"Fixture block"
        ~task_state:No_status
        ~child_count:0
        ~creation_time
        ~revision:"fixture-1"
        ~last_mutation_id:"00000003-0000-4000-8000-000000000001"
      |> Result.get_ok
    in
    { Journal_graph_projection.block; child_summaries = [] }
  ;;

  let fixture_feed (first : Journal_graph_projection.timeline_entry) : Journal_graph_projection.feed =
    let day_cursor =
      { Journal_graph_projection.after_sibling_order = Journal_model.sibling_order first.block
      ; after_block_id = Journal_model.id first.block
      ; protocol_cursor = None
      }
    in
    { days =
        [ { page = fixture_page
          ; entries = [ first ]
          ; has_more_entries = true
          ; continuation = Some day_cursor
          }
        ]
    ; slot_count = 3
    ; continuation =
        Some
          { before_day = Some fixture_day
          ; skipped_day = None
          ; after_page = None
          }
    ; prioritized_day = None
    }
  ;;

  let day_completion_feed state (value : Journal_graph_projection.timeline_entry_page) =
    let page =
      match pending_request state with
      | Some (_, Day { day; page_id; _ }) ->
        { fixture_page with id = page_id; day }
      | Some (_, Feed _) | None -> fixture_page
    in
    let continuation =
      match retained_slot state (retained_slot_count state - 1) with
      | Some (Feed_continuation { cursor }) -> Some cursor
      | Some _ | None -> None
    in
    { Journal_graph_projection.days =
        [ { page
          ; entries = value.entries
          ; has_more_entries = Option.is_some value.continuation
          ; continuation = value.continuation
          }
        ]
    ; slot_count = 1 + List.length value.entries
    ; continuation
    ; prioritized_day = None
    }
  ;;

  let arb_input_event state =
    let open QCheck in
    let first = fixture_entry 1 in
    let count = retained_slot_count state in
    let initial generation = Begin_request { generation; request = Feed { cursor = None } } in
    let supersede generation events =
      if generation = Int64.max_int then events else initial (Int64.succ generation) :: events
    in
    let scroll =
      match scroll_target state with
      | None -> [ Request_top ]
      | Some (token, _, _, _, _) ->
        [ Request_top
        ; Cancel_scroll
        ; Complete_scroll { token; outcome = Succeeded }
        ; Complete_scroll { token = Int64.pred token; outcome = Cancelled }
        ]
    in
    let paging =
      match pending_request state with
      | None ->
        let demanded = Option.map (fun request -> Begin_request { generation = 2L; request }) (next_request state) in
        let retry = Option.map (fun _ -> Retry_day { day = fixture_day }) (day_error state ~day:fixture_day) in
        initial 1L :: (Option.to_list demanded @ Option.to_list retry)
      | Some (generation, Feed { cursor }) ->
        let feed = fixture_feed first in
        let completions =
          match cursor with
          | None ->
            [ Apply_feed { generation; feed }; Refresh_feed { generation; feed; complete = true } ]
          | Some _ ->
            [ Apply_feed { generation; feed = { feed with days = []; slot_count = 0; continuation = None } } ]
        in
        supersede generation
          (Fail_feed_request { generation }
           :: Fail_feed_request { generation = Int64.pred generation }
           :: completions)
      | Some (generation, Day { day; after; _ }) ->
        let entries =
          if day <> fixture_day then []
          else if after = None then [ first; fixture_entry 2 ]
          else [ fixture_entry 2 ]
        in
        let value = { Journal_graph_projection.entries; continuation = None } in
        supersede generation
          [ Apply_feed { generation; feed = day_completion_feed state value }
          ; Fail_day_request { generation; day; stale_cursor = true; message = "Fixture failure" }
          ; Fail_day_request
              { generation = Int64.pred generation; day; stale_cursor = false; message = "Fixture failure" }
          ]
    in
    oneof_list ~print:show_input_event
      (Observe_visible_range { first_index = 0; last_exclusive = count }
       :: Observe_visible_range { first_index = count; last_exclusive = count }
       :: Prepend_timeline_entry first
       :: Reset { today = fixture_day }
       :: (paging @ scroll))
  ;;
end
