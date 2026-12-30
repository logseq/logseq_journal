module Timeline = struct
  include Journal_timeline_state

  let empty ~today = Test.initial { today } |> Result.get_ok
  let advance state event = (Test.step state event).next
  let reset state ~today = advance state (Reset { today })
  let begin_request state ~generation request = advance state (Begin_request { generation; request })
  let apply_feed state ~generation feed = advance state (Apply_feed { generation; feed })
  let refresh_feed state ~generation ~complete feed =
    advance state (Refresh_feed { generation; complete; feed })
  let apply_timeline_entry_page state ~generation value =
    apply_feed state ~generation (Test.day_completion_feed state value)
  let fail_feed_request state ~generation = advance state (Fail_feed_request { generation })
  let fail_day_request state ~generation ~day ~stale_cursor ~message =
    advance state (Fail_day_request { generation; day; stale_cursor; message })
  let retry_day state ~day = advance state (Retry_day { day })
  let replace_block state block = advance state (Replace_block block)
  let remove_block state ~block_id = advance state (Remove_block { block_id })
  let replace_timeline_entry state entry = advance state (Replace_timeline_entry entry)
  let replace_timeline_entry_page state ~page value =
    advance state (Replace_timeline_entry_page { page; value })
  let prepend_timeline_entry state entry = advance state (Prepend_timeline_entry entry)
  let observe_visible_range state ~first_index ~last_exclusive =
    advance state (Observe_visible_range { first_index; last_exclusive })
  let request_jump_down state = advance state Request_jump_down
  let complete_scroll state ~token ~outcome = advance state (Complete_scroll { token; outcome })
end

let retained_slots state =
  Timeline.fold_slots (fun slots slot -> slot :: slots) [] state |> List.rev
;;

module Ui = Journal_view
module ID = Journal_ids

let fail format = Printf.ksprintf failwith format

let require condition format =
  Printf.ksprintf (fun message -> if not condition then failwith message) format
;;

let require_equal_string_list actual expected label =
  if actual <> expected
  then
    fail
      "%s\nexpected: [%s]\nactual:   [%s]"
      label
      (String.concat "; " expected)
      (String.concat "; " actual)
;;

let id prefix index =
  let kind =
    match prefix with
    | "block" -> 1
    | "page" -> 2
    | "mutation" -> 3
    | _ -> 9
  in
  Printf.sprintf "%08d-0000-4000-8000-%012d" kind index
;;

let creation_time ?(day = 20260809) ?(minute = 540) () =
  let midnight =
    match day with
    | 20260807 -> 1_786_032_000_000L
    | 20260808 -> 1_786_118_400_000L
    | 20260809 -> 1_786_204_800_000L
    | _ -> fail "unsupported creation-time fixture day: %d" day
  in
  Journal_time.create
    ~instant_unix_ms:Int64.(add midnight (of_int (minute * 60_000)))
    ~local_day:day
    ~local_minute_of_day:minute
  |> function
  | Ok value -> value
  | Error error -> fail "creation-time fixture failed: %s" error
;;

let block
      ?(day = 20260809)
      ?page_id
      ?parent_id
      ?(order = "000000000001")
      ?(source = "Journal entry")
      ?(task_state = Journal_model.No_status)
      ?(child_count = 0)
      ?(revision = "block-1")
      index
  =
  Journal_model.create
    ~id:(id "block" index)
    ~page_id:(Option.value ~default:(id "page" day) page_id)
    ~journal_day:day
    ~parent_id
    ~sibling_order:order
    ~source
    ~task_state
    ~child_count
    ~creation_time:(creation_time ~day ())
    ~revision
    ~last_mutation_id:(id "mutation" index)
  |> function
  | Ok value -> value
  | Error error -> fail "block fixture failed: %s" error
;;

let page day title : Journal_graph_projection.page = { id = id "page" day; day; title }

let tied_page index day title : Journal_graph_projection.page =
  { id = Printf.sprintf "a1000000-0000-4000-8000-%012d" index; day; title }

let entry ?(child_summaries = []) block : Journal_graph_projection.timeline_entry =
  { block; child_summaries }
;;

let feed ?(more = false) days : Journal_graph_projection.feed =
  let slot_count =
    List.fold_left
      (fun count (day : Journal_graph_projection.day_feed) ->
         count + 1 + List.length day.entries + if day.has_more_entries then 1 else 0)
      0
      days
  in
  { days
  ; slot_count
  ; continuation =
      (if more
       then
         Option.map
           (fun (d : Journal_graph_projection.day_feed) ->
              Journal_graph_projection.
                { before_day = Some d.page.day; skipped_day = None; after_page = None })
           (List.sort
              (fun (a : Journal_graph_projection.day_feed) b ->
                 Int.compare a.page.day b.page.day)
              days
            |> List.find_opt (fun _ -> true))
       else None)
  ; prioritized_day = None
  }
;;
let continuation_of_entries ~more entries =
  if not more
  then None
  else (
    match List.rev entries with
    | [] -> fail "a continued day fixture must contain at least one entry"
    | (entry : Journal_graph_projection.timeline_entry) :: _ ->
      Some
        { Journal_graph_projection.after_sibling_order =
            Journal_model.sibling_order entry.block
        ; after_block_id = Journal_model.id entry.block

        ; protocol_cursor = None
        })
;;

let day_feed ?(more = false) day title blocks : Journal_graph_projection.day_feed =
  let entries = List.map (fun block -> entry block) blocks in
  { page = page day title
  ; entries
  ; has_more_entries = more
  ; continuation = continuation_of_entries ~more entries
  }
;;

let day_feed_entries ?(more = false) day title entries : Journal_graph_projection.day_feed
  =
  { page = page day title
  ; entries
  ; has_more_entries = more
  ; continuation = continuation_of_entries ~more entries
  }
;;
let tied_day_feed ?(more = false) (page : Journal_graph_projection.page) blocks =
  let entries = List.map entry blocks in
  { Journal_graph_projection.page
  ; entries
  ; has_more_entries = more
  ; continuation = continuation_of_entries ~more entries
  }
;;

let timeline_page ?(continuation = None) blocks
  : Journal_graph_projection.timeline_entry_page
  =
  { entries = List.map (fun block -> entry block) blocks; continuation }
;;

let begin_and_apply_feed ~generation ~before_day value state =
  let state =
    Timeline.begin_request
      state
      ~generation
      (Timeline.Feed
         { cursor =
             Option.map
               (fun day ->
                  Journal_graph_projection.{ before_day = Some day; skipped_day = None; after_page = None })
               before_day
         })
  in
  Timeline.apply_feed state ~generation value
;;
let slot_keys state = retained_slots state |> List.map Timeline.slot_key
let observe_all_slots state =
  Timeline.observe_visible_range state ~first_index:0
    ~last_exclusive:(Timeline.retained_slot_count state)
let day_continuations state =
  List.filter_map
    (function Timeline.Day_continuation value -> Some (value.page_id, value.after) | _ -> None)
    (retained_slots state)

let test_projection_order_today_suppression_and_continuations () =
  let today_late = block ~order:"b" ~source:"Today B" 3 in
  let today_tie_b = block ~order:"a" ~source:"Today tie B" 2 in
  let today_tie_a = block ~order:"a" ~source:"Today tie A" 1 in
  let older_late = block ~day:20260808 ~order:"z" ~source:"Older Z" 5 in
  let older_early = block ~day:20260808 ~order:"a" ~source:"Older A" 4 in
  let value =
    feed
      ~more:true
      [ day_feed 20260808 "Saturday, August 8" [ older_late; older_early ]
      ; day_feed ~more:true 20260809 "Today" [ today_late; today_tie_b; today_tie_a ]
      ]
  in
  let state =
    Timeline.empty ~today:20260809
    |> begin_and_apply_feed ~generation:1L ~before_day:None value
  in
  require_equal_string_list
    (slot_keys state)
    [ "block:" ^ Journal_model.id today_tie_a
    ; "block:" ^ Journal_model.id today_tie_b
    ; "block:" ^ Journal_model.id today_late
    ; ("day-continuation:20260809:" ^ id "page" 20260809)
    ; "day:20260808"
    ; "block:" ^ Journal_model.id older_early
    ; "block:" ^ Journal_model.id older_late
    ; "feed-continuation:20260808"
    ]
    "timeline ordering or continuation projection changed";
  require
    (List.for_all
       (function
         | Timeline.Day_heading page -> page.day <> 20260809
         | Timeline.Top_level _
         | Timeline.Day_continuation _
         | Timeline.Feed_continuation _ -> true)
       (retained_slots state))
    "Today must not render a duplicate day heading"
;;

let require_day_request request ~day label =
  match request with
  | Some (Timeline.Day candidate) ->
    require
      (candidate.day = day)
      "%s targeted day %d instead of %d"
      label
      candidate.day
      day;
    Timeline.Day candidate
  | Some (Timeline.Feed _) | None -> fail "%s did not produce a day request" label
;;

let test_visible_range_demand_drains_in_order_without_another_event () =
  let today_first = block ~source:"Today first" 6 in
  let older_first = block ~day:20260808 ~source:"Older first" 7 in
  let observed =
    Timeline.empty ~today:20260809
    |> begin_and_apply_feed
         ~generation:1L
         ~before_day:None
         (feed
            [ day_feed ~more:true 20260809 "Today" [ today_first ]
            ; day_feed ~more:true 20260808 "Older" [ older_first ]
            ])
    |> Timeline.observe_visible_range ~first_index:0 ~last_exclusive:6
  in
  let first_request =
    require_day_request
      (Timeline.next_request observed)
      ~day:20260809
      "initial visible demand"
  in
  let today_page =
    [ block ~order:"b" ~source:"Today second" 8
    ; block ~order:"c" ~source:"Today third" 9
    ; block ~order:"d" ~source:"Today fourth" 15
    ]
  in
  let after_first =
    Timeline.begin_request observed ~generation:2L first_request
    |> fun state ->
    Timeline.apply_timeline_entry_page state ~generation:2L (timeline_page today_page)
  in
  let second_request =
    require_day_request
      (Timeline.next_request after_first)
      ~day:20260808
      "remaining visible demand"
  in
  let settled =
    Timeline.begin_request after_first ~generation:3L second_request
    |> fun state ->
    Timeline.apply_timeline_entry_page
      state
      ~generation:3L
      (timeline_page [ block ~day:20260808 ~order:"b" ~source:"Older second" 16 ])
  in
  require
    (Timeline.next_request settled = None)
    "completed visible demand required another range event"
;;

let test_visible_range_demand_stops_on_stale_or_nonadvancing_page () =
  let first = block ~source:"Cursor guard first" 17 in
  let observed =
    Timeline.empty ~today:20260809
    |> begin_and_apply_feed
         ~generation:10L
         ~before_day:None
         (feed [ day_feed ~more:true 20260809 "Today" [ first ] ])
    |> Timeline.observe_visible_range ~first_index:0 ~last_exclusive:2
  in
  let request =
    require_day_request
      (Timeline.next_request observed)
      ~day:20260809
      "cursor guard demand"
  in
  let waiting = Timeline.begin_request observed ~generation:11L request in
  let stale =
    Timeline.apply_timeline_entry_page
      waiting
      ~generation:9L
      (timeline_page [ block ~order:"b" ~source:"Stale" 18 ])
  in
  require
    (Timeline.next_request stale = None)
    "a stale page response scheduled follow-up demand";
  let repeated_cursor =
    match request with
    | Timeline.Day { after; _ } -> after
    | Feed _ -> assert false
  in
  let nonadvancing =
    Timeline.apply_timeline_entry_page
      waiting
      ~generation:11L
      (timeline_page ~continuation:repeated_cursor [])
  in
  require
    (Timeline.next_request nonadvancing = None)
    "a non-advancing page cursor created an automatic request loop"
;;

let test_static_parent_never_requests_inline_children () =
  let parent = block ~child_count:400 30 in
  let state =
    Timeline.empty ~today:20260809
    |> begin_and_apply_feed
         ~generation:1L
         ~before_day:None
         (feed [ day_feed 20260809 "Today" [ parent ] ])
    |> Timeline.observe_visible_range ~first_index:0 ~last_exclusive:1
  in
  require (Timeline.next_request state = None) "static parent requested inline children";
  require_equal_string_list
    (slot_keys state)
    [ "block:" ^ Journal_model.id parent ]
    "static parent materialized inline child slots"
;;

let test_stale_generations_and_page_append () =
  let first = block ~source:"First" 20 in
  let second = block ~order:"b" ~source:"Second" 21 in
  let base =
    Timeline.empty ~today:20260809
    |> begin_and_apply_feed
         ~generation:10L
         ~before_day:None
         (feed [ day_feed ~more:true 20260809 "Today" [ first ] ])
    |> Timeline.observe_visible_range ~first_index:0 ~last_exclusive:2
  in
  let cursor =
    match Timeline.next_request base with
    | Some (Timeline.Day { after = Some cursor; _ }) -> cursor
    | _ -> fail "initial day continuation is missing its compound cursor"
  in
  let waiting =
    Timeline.begin_request
      base
      ~generation:11L
      (Timeline.Day { day = 20260809; page_id = (id "page" 20260809); after = Some cursor })
  in
  let stale =
    Timeline.apply_timeline_entry_page waiting ~generation:9L (timeline_page [ second ])
  in
  require
    (slot_keys stale = slot_keys waiting)
    "stale page response mutated timeline state";
  let appended =
    Timeline.apply_timeline_entry_page waiting ~generation:11L (timeline_page [ second ])
  in
  require_equal_string_list
    (slot_keys appended)
    [ "block:" ^ Journal_model.id first; "block:" ^ Journal_model.id second ]
    "day page did not replace its continuation"
;;

let test_authoritative_timeline_entry_replaces_summary_by_stable_parent_id () =
  let parent = block ~source:"Summary parent" ~child_count:1 22 in
  let first_summary : Journal_graph_projection.child_summary =
    { block_id = id "block" 23; source = "Original summary"; asset_file_type = None }
  in
  let initial_entry = entry ~child_summaries:[ first_summary ] parent in
  let state =
    Timeline.empty ~today:20260809
    |> begin_and_apply_feed
         ~generation:1L
         ~before_day:None
         (feed [ day_feed_entries 20260809 "Today" [ initial_entry ] ])
  in
  let refreshed_summary : Journal_graph_projection.child_summary =
    { block_id = id "block" 24; source = "Promoted summary"; asset_file_type = None }
  in
  let refreshed =
    Timeline.replace_timeline_entry
      state
      (entry ~child_summaries:[ refreshed_summary ] parent)
  in
  (match retained_slots refreshed with
   | Timeline.Top_level { child_summaries = [ summary ]; _ } :: _ ->
     require
       (String.equal summary.block_id refreshed_summary.block_id
        && String.equal summary.source refreshed_summary.source)
       "authoritative parent entry did not replace the summary"
   | _ -> fail "authoritative entry replacement changed the top-level slot role");
  require
    (slot_keys refreshed = slot_keys state)
    "authoritative entry replacement changed stable slot identity"
;;

let make_page start count =
  List.init count (fun offset ->
    let index = start + offset in
    block
      ~order:(Printf.sprintf "%012d" index)
      ~source:(Printf.sprintf "Durable record %05d" index)
      index)
;;

let test_ten_thousand_record_projection_preserves_loaded_history () =
  let initial_blocks = make_page 0 64 in
  let state =
    ref
      (Timeline.empty ~today:20260809
       |> begin_and_apply_feed
            ~generation:1L
            ~before_day:None
            (feed ~more:false [ day_feed ~more:true 20260809 "Today" initial_blocks ])
       |> Timeline.observe_visible_range ~first_index:63 ~last_exclusive:65)
  in
  let generation = ref 2L in
  let next_index = ref 64 in
  while !next_index < 10_000 do
    let count = min 64 (10_000 - !next_index) in
    let blocks = make_page !next_index count in
    let last = List.hd (List.rev blocks) in
    let continuation =
      if !next_index + count < 10_000
      then
        Some
          { Journal_graph_projection.after_sibling_order =
              Journal_model.sibling_order last
          ; after_block_id = Journal_model.id last

          ; protocol_cursor = None
          }
      else None
    in
    let after =
      match Timeline.next_request !state with
      | Some (Timeline.Day { after; _ }) -> after
      | _ -> fail "durable catch-up lost its day continuation at %d" !next_index
    in
    state
    := Timeline.begin_request
         !state
         ~generation:!generation
         (Timeline.Day { day = 20260809; page_id = (id "page" 20260809); after });
    state
    := Timeline.apply_timeline_entry_page
         !state
         ~generation:!generation
         (timeline_page ~continuation blocks);
    state
    := Timeline.observe_visible_range
         !state
         ~first_index:(Timeline.retained_slot_count !state - 1)
         ~last_exclusive:(Timeline.retained_slot_count !state);
    next_index := !next_index + count;
    generation := Int64.succ !generation
  done;
  require (Timeline.retained_slot_count !state = 10_000) "logical count lost records";
  let retained = !state in
  require
    (Timeline.find_block retained ~block_id:(id "block" 0) <> None)
    "loaded history lost the earliest block";
  let top = Timeline.observe_visible_range retained ~first_index:0 ~last_exclusive:12 in
  require
    (Option.get (Timeline.retained_slot top 0)
     |> Timeline.slot_key
     = "block:" ^ id "block" 0)
    "scrolling back could not render the earliest loaded row"
;;

let test_block_replacement () =
  let original =
    block ~task_state:(Journal_model.Status "00000002-1615-5853-7700-000000000000") 40
  in
  let state =
    Timeline.empty ~today:20260809
    |> begin_and_apply_feed
         ~generation:1L
         ~before_day:None
         (feed [ day_feed 20260809 "Today" [ original ] ])
  in
  let updated =
    block
      ~task_state:(Journal_model.Status "00000002-1827-5820-8200-000000000000")
      ~revision:"block-2"
      40
  in
  let replaced = Timeline.replace_block state updated in
  require
    (List.exists
       (function
         | Timeline.Top_level entry ->
           Journal_model.task_state entry.block
           = Journal_model.Status "00000002-1827-5820-8200-000000000000"
         | _ -> false)
       (retained_slots replaced))
    "task replacement did not update the projected block"
;;

let test_populated_feed_refresh_preserves_position () =
  let parent = block ~child_count:1 ~order:"m" 42 in
  let leading =
    List.init 10 (fun index ->
      block ~order:(String.make 1 (Char.chr (Char.code 'a' + index))) (43 + index))
  in
  let trailing = block ~order:"z" 54 in
  let initial =
    Timeline.empty ~today:20260809
    |> begin_and_apply_feed
         ~generation:1L
         ~before_day:None
         (feed [ day_feed 20260809 "Today" (leading @ [ parent; trailing ]) ])
  in
  let populated =
    initial |> Timeline.observe_visible_range ~first_index:8 ~last_exclusive:12
  in
  let populated_anchor = Timeline.first_visible_index populated in
  let refreshed_parent = block ~child_count:1 ~order:"m" ~revision:"block-2" 42 in
  let refreshed =
    Timeline.begin_request populated ~generation:3L (Timeline.Feed { cursor = None })
    |> fun state ->
    Timeline.apply_feed
      state
      ~generation:3L
      (feed [ day_feed 20260809 "Today" (leading @ [ refreshed_parent; trailing ]) ])
  in
  require
    (Timeline.first_visible_index refreshed = populated_anchor && populated_anchor > 0)
    "calendar refresh moved the visible anchor"
;;

let test_initial_feed_refresh_supersedes_pending_pagination () =
  let first = block 46 in
  let paging =
    Timeline.empty ~today:20260809
    |> begin_and_apply_feed
         ~generation:1L
         ~before_day:None
         (feed [ day_feed ~more:true 20260809 "Today" [ first ] ])
    |> Timeline.observe_visible_range ~first_index:0 ~last_exclusive:2
  in
  let day_request =
    match Timeline.next_request paging with
    | Some (Timeline.Day _ as request) -> request
    | Some (Timeline.Feed _) | None ->
      fail "refresh supersession fixture omitted pagination"
  in
  let refreshing =
    Timeline.begin_request paging ~generation:2L day_request
    |> fun state ->
    Timeline.begin_request state ~generation:3L (Timeline.Feed { cursor = None })
  in
  require
    (Timeline.pending_request refreshing = Some (3L, Timeline.Feed { cursor = None }))
    "a foreground refresh did not supersede obsolete pagination";
  let replacement = feed ~more:true [ day_feed 20260809 "Today" [ first ] ] in
  let check_paging state =
    require
      (Timeline.next_request state = Some (Timeline.Feed { cursor = replacement.continuation }))
      "visible older days stalled after feed replacement"
  in
  check_paging (Timeline.refresh_feed refreshing ~generation:3L ~complete:true replacement);
  check_paging (Timeline.apply_feed refreshing ~generation:3L replacement)
;;

let test_prepend_first_today_entry_before_older_days () =
  let state =
    Timeline.empty ~today:20260809
    |> begin_and_apply_feed
         ~generation:1L
         ~before_day:None
         (feed [ day_feed 20260808 "Older" [ block ~day:20260808 42 ] ])
  in
  let today = entry (block ~day:20260809 ~order:"0" 43) in
  let prepended = Timeline.prepend_timeline_entry state today in
  match retained_slots prepended with
  | Timeline.Top_level actual :: Timeline.Day_continuation continuation :: Timeline.Day_heading older :: _ ->
    require
      (String.equal (Journal_model.id actual.block) (Journal_model.id today.block))
      "first today Capture did not become the first Timeline entry";
    require
      (continuation.day = 20260809 && continuation.after = None)
      "first today Capture did not retain an initial day-pagination request";
    require (older.day = 20260808) "older day heading moved ahead of today's Capture"
  | _ -> fail "first today Capture was inserted outside the visible day ordering"
;;

let test_static_child_delete_is_ignored_and_parent_delete_repairs_heading () =
  let parent = block ~day:20260808 ~child_count:1 510 in
  let state =
    Timeline.empty ~today:20260809
    |> begin_and_apply_feed
         ~generation:1L
         ~before_day:None
         (feed [ day_feed 20260808 "Older" [ parent ] ])
  in
  let child =
    block ~day:20260808 ~parent_id:(Journal_model.id parent) ~source:"Visible child" 511
  in
  require
    (slot_keys (Timeline.remove_block state ~block_id:(Journal_model.id child)) = slot_keys state)
    "static child preview exposed a delete path";
  (match retained_slots state with
   | Timeline.Day_heading _ :: Timeline.Top_level entry :: _ ->
     require
       (Journal_model.child_count entry.block = 1)
       "rejected child delete mutated the retained parent"
   | _ -> fail "static child delete changed parent projection shape");
  let root_only =
    Timeline.empty ~today:20260809
    |> begin_and_apply_feed
         ~generation:3L
         ~before_day:None
         (feed [ day_feed 20260808 "Older" [ parent ] ])
  in
  let deleted = Timeline.remove_block root_only ~block_id:(Journal_model.id parent) in
  require_equal_string_list (slot_keys deleted) [] "last dated row left an orphan heading";
  require
    (slot_keys (Timeline.remove_block deleted ~block_id:"forged") = slot_keys deleted)
    "forged delete ID changed the timeline"
;;

let paginating_day () =
  let initial = block ~order:"b" 1 in
  let state =
    Timeline.empty ~today:20260809
    |> begin_and_apply_feed
         ~generation:1L
         ~before_day:None
         (feed ~more:true [ day_feed ~more:true 20260809 "Today" [ initial ] ])
  in
  let after = continuation_of_entries ~more:true [ entry initial ] in
  Timeline.begin_request state ~generation:2L (Day { day = 20260809; page_id = (id "page" 20260809); after })
;;

let stale_day state generation =
  Timeline.fail_day_request
    state
    ~generation
    ~day:20260809
    ~stale_cursor:true
    ~message:"Changed"
;;

let begin_next state generation =
  match Timeline.next_request state with
  | None -> fail "missing next recovery request"
  | Some request -> Timeline.begin_request state ~generation request
;;

let test_stale_day_rebuild_is_atomic_and_generation_owned () =
  let pending = paginating_day () in
  let ignored = stale_day pending 99L in
  require
    (Timeline.pending_request ignored = Timeline.pending_request pending)
    "obsolete failure cleared a request";
  let recovering = stale_day pending 2L in
  require
    (Timeline.pending_request recovering = None)
    "stale request retained pending ownership";
  require
    (Timeline.next_request recovering = Some (Day { day = 20260809; page_id = (id "page" 20260809); after = None }))
    "recovery reused the stale cursor";
  let recovering = begin_next recovering 3L in
  let continuation = continuation_of_entries ~more:true [ entry (block ~order:"a" 2) ] in
  let staged =
    Timeline.apply_timeline_entry_page
      recovering
      ~generation:3L
      (timeline_page ~continuation [ block ~order:"a" 2 ])
  in
  require_equal_string_list
    (slot_keys staged)
    (slot_keys pending)
    "partial recovery changed visible rows";
  let staged = begin_next staged 4L in
  let late =
    Timeline.apply_timeline_entry_page staged ~generation:3L (timeline_page [ block 9 ])
  in
  require
    (Timeline.pending_request late = Timeline.pending_request staged)
    "late chunk stole recovery ownership";
  let complete =
    Timeline.apply_timeline_entry_page
      late
      ~generation:4L
      (timeline_page [ block ~order:"c" 3 ])
  in
  require_equal_string_list
    (slot_keys complete)
    [ "block:" ^ id "block" 2; "block:" ^ id "block" 3; "feed-continuation:20260809" ]
    "recovery did not replace deleted rows in sibling order";
  require (Timeline.pending_request complete = None) "recovery did not complete";
  require
    (Timeline.day_error complete ~day:20260809 = None)
    "successful recovery retained error"
;;

let test_repeated_staleness_stops_until_retry_and_does_not_block_feed () =
  let state =
    paginating_day ()
    |> fun state -> stale_day state 2L |> fun state -> begin_next state 3L
  in
  let failed = stale_day state 3L in
  require
    (Timeline.pending_request failed = None)
    "repeated stale result retained Loading";
  require
    (Option.is_some (Timeline.day_error failed ~day:20260809))
    "repeated stale result has no retry state";
  let failed =
    Timeline.observe_visible_range
      failed
      ~first_index:0
      ~last_exclusive:(Timeline.retained_slot_count failed)
  in
  require
    (Timeline.next_request failed = Some (Feed { cursor = Some {before_day=Some 20260809;skipped_day=None;after_page=None} }))
    "failed day blocked older days or automatically retried";
  let retried = Timeline.retry_day failed ~day:20260809 in
  require
    (Timeline.next_request retried = Some (Day { day = 20260809; page_id = (id "page" 20260809); after = None }))
    "explicit Retry did not reset recovery";
  let retried = begin_next retried 4L in
  let ignored = stale_day retried 3L in
  require
    (Timeline.pending_request ignored = Timeline.pending_request retried)
    "older Retry failure cleared newer request";
  let complete =
    Timeline.apply_timeline_entry_page ignored ~generation:4L (timeline_page [ block 4 ])
  in
  require (Timeline.day_error complete ~day:20260809 = None) "Retry did not recover"
;;

let test_terminal_day_failure_and_listener_supersession () =
  let state = paginating_day () in
  let failed =
    Timeline.fail_day_request
      state
      ~generation:2L
      ~day:20260809
      ~stale_cursor:false
      ~message:"Unavailable"
  in
  require
    (Timeline.pending_request failed = None)
    "ordinary read failure retained pending ownership";
  require
    (Timeline.next_request failed = None)
    "ordinary failure automatically started recovery";
  let recovering = stale_day state 2L |> fun state -> begin_next state 3L in
  List.iter
    (fun (label, update) ->
       let changed = update recovering in
       require
         (Timeline.pending_request changed = None)
         "%s retained superseded recovery ownership" label;
       require
         (Timeline.next_request changed = Some (Day { day = 20260809; page_id = (id "page" 20260809); after = None }))
         "%s stranded local recovery" label;
       require
         (Timeline.day_error changed ~day:20260809 = None)
         "%s exposed normal local invalidation as a retry error" label;
       let late =
         Timeline.apply_timeline_entry_page changed ~generation:3L (timeline_page [ block 9 ])
       in
       require_equal_string_list (slot_keys late) (slot_keys changed)
         (label ^ " accepted a superseded recovery completion"))
    [ "entry update", (fun state ->
        Timeline.replace_timeline_entry state (entry (block ~source:"Live update" 1)))
    ; "capture", (fun state ->
        Timeline.prepend_timeline_entry state (entry (block ~order:"0" 2)))
    ; "delete", (fun state -> Timeline.remove_block state ~block_id:(id "block" 1))
    ];
  let deleted = Timeline.remove_block recovering ~block_id:(id "block" 1) in
  let deleted = begin_next deleted 4L in
  let deleted =
    Timeline.apply_timeline_entry_page deleted ~generation:4L (timeline_page [])
  in
  require
    (Timeline.day_error deleted ~day:20260809 = None)
    "deleting the last visible entry made a retained journal unavailable";
  let changed = Timeline.replace_block recovering (block ~source:"Live update" 1) in
  require
    (Timeline.pending_request changed = None)
    "live update did not invalidate staging";
  let late =
    Timeline.apply_timeline_entry_page changed ~generation:3L (timeline_page [ block 2 ])
  in
  require_equal_string_list
    (slot_keys late)
    (slot_keys changed)
    "late recovery overwrote a listener update";
  require
    (Timeline.next_request late = Some (Day { day = 20260809; page_id = (id "page" 20260809); after = None }))
    "listener update stranded local pagination instead of restarting recovery";
  require
    (Timeline.day_error late ~day:20260809 = None)
    "normal listener invalidation became a user retry error";
  let restarted = begin_next late 4L in
  let completed =
    Timeline.apply_timeline_entry_page
      restarted
      ~generation:4L
      (timeline_page [ block ~source:"Live update" 1; block ~order:"z" 2 ])
  in
  require
    (Timeline.next_request completed = None)
    "listener recovery did not finish";
  require
    (Option.map Journal_model.source (Timeline.find_block completed ~block_id:(id "block" 1))
     = Some "Live update")
    "listener recovery lost the current entry";
  let fresh_graph = Timeline.empty ~today:20260809 in
  let late_graph =
    Timeline.apply_timeline_entry_page
      fresh_graph
      ~generation:3L
      (timeline_page [ block 2 ])
  in
  require
    (Timeline.retained_slot_count late_graph = 0)
    "old graph completion populated a new graph"
;;

let test_feed_refresh_supersedes_recovery_between_chunks () =
  let state =
    paginating_day ()
    |> fun state -> stale_day state 2L |> fun state -> begin_next state 3L
  in
  let continuation = continuation_of_entries ~more:true [ entry (block 2) ] in
  let staged =
    Timeline.apply_timeline_entry_page
      state
      ~generation:3L
      (timeline_page ~continuation [ block 2 ])
  in
  let refreshed =
    begin_and_apply_feed
      ~generation:4L
      ~before_day:None
      (feed [ day_feed 20260809 "Today" [ block 5 ] ])
      staged
  in
  require
    (Timeline.next_request refreshed = None)
    "feed refresh revived superseded staging";
  require_equal_string_list
    (slot_keys refreshed)
    [ "block:" ^ id "block" 5 ]
    "feed refresh lost its authoritative rows"
;;

let test_recovery_advances_across_small_packets () =
  let state = paginating_day () |> fun state -> stale_day state 2L in
  let rec chunks generation count state =
    if count = 31 then state else (
      let state = begin_next state generation in
      let value = block ~order:(Printf.sprintf "%04d" count) (count + 10) in
      let continuation = continuation_of_entries ~more:true [ entry value ] in
      let updated = Timeline.apply_timeline_entry_page state ~generation
        (timeline_page ~continuation [ value ]) in
      require (Timeline.day_error updated ~day:20260809 = None)
        "bounded recovery failed instead of advancing at packet %d" count;
      if count < 30 then require_equal_string_list (slot_keys updated) (slot_keys state)
        "incomplete recovery changed visible rows";
      chunks (Int64.succ generation) (count + 1) updated)
  in
  let recovered = chunks 3L 0 state in
  require (Timeline.retained_slot_count recovered = 33)
    "recovery did not publish the rebuilt prefix and continuations";
  require (Timeline.pending_request recovered = None) "completed recovery retained Loading"
;;

let test_deep_recovery_has_no_fixed_total_budget () =
  let values = Array.init 1230 (fun n -> block ~order:(Printf.sprintf "%06d" n) (10000 + n)) in
  let packet offset count = Array.sub values offset count |> Array.to_list in
  let cursor offset = continuation_of_entries ~more:true (List.map entry (packet offset 30)) in
  let initial = Timeline.empty ~today:20260809
    |> begin_and_apply_feed ~generation:1L ~before_day:None
      (feed ~more:true [day_feed ~more:true 20260809 "Today" (packet 0 30)]) in
  let rec load offset generation state =
    if offset = 1200 then state else
    let after = cursor (offset - 30) in
    let state = Timeline.begin_request state ~generation (Day {day=20260809;page_id = (id "page" 20260809);after}) in
    let state = Timeline.apply_timeline_entry_page state ~generation
      (timeline_page ~continuation:(cursor offset) (packet offset 30)) in
    load (offset + 30) (Int64.succ generation) state
  in
  let loaded = load 30 2L initial in
  let loaded = Timeline.observe_visible_range loaded ~first_index:1150 ~last_exclusive:1201 in
  let pending = Timeline.begin_request loaded ~generation:100L
    (Day {day=20260809;page_id = (id "page" 20260809);after=cursor 1170}) in
  let recovering = stale_day pending 100L in
  let rec recover offset generation state =
    let state = begin_next state generation in
    let state = Timeline.apply_timeline_entry_page state ~generation
      (timeline_page ~continuation:(cursor offset) (packet offset 30)) in
    require (Timeline.day_error state ~day:20260809 = None)
      "deep recovery exhausted a fixed budget at offset %d" offset;
    if offset < 1200 then (
      require_equal_string_list (slot_keys state) (slot_keys loaded)
        "partial deep recovery replaced the existing prefix";
      recover (offset + 30) (Int64.succ generation) state)
    else state
  in
  let recovered = recover 0 101L recovering in
  require (Timeline.find_block recovered ~block_id:(id "block" 11229) <> None)
    "deep recovery never reached the next page";
  require (Timeline.first_visible_index recovered = 1150)
    "deep recovery moved a surviving visible anchor";
  require (Timeline.retained_slot_count recovered = 1232)
    "deep recovery dropped rows or continuation"
;;

let test_recovery_rejects_nonadvancing_packets () =
  let state = paginating_day () |> fun state -> stale_day state 2L |> fun state -> begin_next state 3L in
  let value = block ~order:"a" 10 in
  let continuation = continuation_of_entries ~more:true [entry value] in
  let state = Timeline.apply_timeline_entry_page state ~generation:3L
    (timeline_page ~continuation [value]) |> fun state -> begin_next state 4L in
  List.iter (fun packet ->
    let failed = Timeline.apply_timeline_entry_page state ~generation:4L packet in
    require (Option.is_some (Timeline.day_error failed ~day:20260809))
      "nonadvancing recovery did not expose a concrete bug";
    require (Timeline.pending_request failed = None) "invalid packet retained Loading")
    [timeline_page ~continuation [value]; timeline_page ~continuation []]
;;

let test_recovery_work_budget_and_empty_heading_context () =
  let empty_days =
    Timeline.empty ~today:20260809
    |> begin_and_apply_feed
         ~generation:1L
         ~before_day:None
         (feed [ day_feed 20260808 "Saturday" []; day_feed 20260807 "Friday" [] ])
  in
  require_equal_string_list (slot_keys empty_days) [] "empty days left heading spacing"
;;

let test_empty_days_remain_absent_after_history_paging () =
  let day_at index =
    ((2026 - (index / 336)) * 10000)
    + ((12 - (index mod 336 / 28)) * 100)
    + 28
    - (index mod 28)
  in
  let rec append batch before state =
    if batch = 180
    then state
    else (
      let days =
        List.init 3 (fun offset ->
          day_feed (day_at ((batch * 3) + offset)) "Empty journal" [])
      in
      let state =
        begin_and_apply_feed
          ~generation:(Int64.of_int (batch + 1))
          ~before_day:before
          (feed ~more:true days)
          state
      in
      append (batch + 1) (Some (day_at ((batch * 3) + 2))) state)
  in
  let state = append 0 None (Timeline.empty ~today:20990101) in
  require_equal_string_list
    (slot_keys state)
    [ "feed-continuation:" ^ string_of_int (day_at 539) ]
    "rolling empty batches reserved retained headings";
  require (Timeline.retained_slot_count state = 1) "empty batches accumulated virtual extents"
;;

let test_page_replacement_invalidates_pending_continuation () =
  let initial = block 1 in
  let state =
    Timeline.empty ~today:20260809
    |> begin_and_apply_feed
         ~generation:1L
         ~before_day:None
         (feed [ day_feed ~more:true 20260809 "Today" [ initial ] ])
  in
  let after = continuation_of_entries ~more:true [ entry initial ] in
  let state =
    Timeline.begin_request state ~generation:2L (Day { day = 20260809; page_id = (id "page" 20260809); after })
  in
  let replacement = timeline_page [ block ~source:"Authoritative replacement" 2 ] in
  let replaced =
    Timeline.replace_timeline_entry_page state ~page:(page 20260809 "Today") replacement
  in
  require
    (Timeline.pending_request replaced = None)
    "authoritative replacement retained the obsolete pagination request";
  let late =
    Timeline.apply_timeline_entry_page replaced ~generation:2L (timeline_page [ block 3 ])
  in
  require_equal_string_list
    (slot_keys late)
    (slot_keys replaced)
    "late continuation changed the replacement"
;;

let test_capture_identity_converges_with_reconciliation () =
  let captured =
    block
      ~task_state:(Journal_model.Status "00000002-1615-5853-7700-000000000000")
      ~child_count:1
      901
  in
  let updated =
    block
      ~source:"Completed capture"
      ~task_state:(Journal_model.Status "00000002-1615-5853-7700-000000000000")
      ~child_count:1
      901
  in
  let initial =
    Timeline.empty ~today:20260809
    |> begin_and_apply_feed
         ~generation:1L
         ~before_day:None
         (feed ~more:true [ day_feed ~more:true 20260809 "Today" [ captured ] ])
  in
  let initial_keys = slot_keys initial in
  let completed = Timeline.prepend_timeline_entry initial (entry updated) in
  let repeated = Timeline.prepend_timeline_entry completed (entry updated) in
  require_equal_string_list
    (slot_keys repeated)
    initial_keys
    "Capture completion duplicated a reconciled identity or lost child/paging slots";
  require
    (Timeline.retained_slot_count repeated = Timeline.retained_slot_count initial)
    "duplicate completion increased the virtualized count";
  require
    (List.exists
       (function
         | Timeline.Top_level e ->
           Journal_model.source e.block = Journal_model.source updated
         | _ -> false)
       (retained_slots repeated))
    "completion did not update the existing entry";
  let absent = Timeline.empty ~today:20260809 in
  let completed_first = Timeline.prepend_timeline_entry absent (entry captured) in
  let reconciled =
    Timeline.replace_timeline_entry_page
      completed_first
      ~page:(page 20260809 "Today")
      (timeline_page [ updated ])
  in
  let repeated = Timeline.prepend_timeline_entry reconciled (entry updated) in
  require_equal_string_list
    (slot_keys repeated)
    [ "block:" ^ Journal_model.id captured ]
    "completion-before-reconciliation did not converge";
  require
    (Timeline.retained_slot_count repeated = 1)
    "completion-before-reconciliation count changed"
;;

let test_capture_converges_with_later_pagination () =
  let failures = ref [] in
  let check condition message = if not condition then failures := message :: !failures in
  List.iter
    (fun day ->
       let first = block ~day ~order:"a0" 910 in
       let middle = block ~day ~order:"a1" 911 in
       let captured = block ~day ~order:"a2" ~source:"Captured" 912 in
       let authoritative =
         block ~day ~order:"a2" ~source:"Authoritative capture" ~revision:"block-2" 912
       in
       let neighbor = block ~day:20260807 ~order:"a0" 913 in
       let first_cursor = continuation_of_entries ~more:true [ entry first ] in
       let next_cursor = continuation_of_entries ~more:true [ entry middle ] in
       let initial =
         Timeline.empty ~today:20260809
         |> begin_and_apply_feed
              ~generation:1L
              ~before_day:None
              (feed
                 [ day_feed ~more:true day "Capture day" [ first ]
                 ; day_feed 20260807 "Earlier day" [ neighbor ]
                 ])
       in
       let captured_state = Timeline.prepend_timeline_entry initial (entry captured) in
       let apply state generation after value =
         let state =
           Timeline.begin_request state ~generation (Timeline.Day { day; page_id = (id "page" day); after })
         in
         Timeline.apply_timeline_entry_page state ~generation value
       in
       let middle_state =
         apply
           captured_state
           2L
           first_cursor
           (timeline_page ~continuation:next_cursor [ middle ])
       in
       let day_entries state =
         retained_slots state
         |> List.filter_map (function
           | Timeline.Top_level value when Journal_model.journal_day value.block = day ->
             Some value.block
           | _ -> None)
       in
       check
         (List.map Journal_model.id (day_entries middle_state)
          = List.map Journal_model.id [ first; middle; captured ])
         "pagination placed an earlier sibling after Capture";
       let completed =
         apply middle_state 3L next_cursor (timeline_page [ authoritative ])
       in
       check
         (List.map Journal_model.source (day_entries completed)
          = List.map Journal_model.source [ first; middle; authoritative ])
         "final pagination duplicated Capture or retained its stale projection";
       let expected_count = if day = 20260809 then 5 else 6 in
       check
         (Timeline.retained_slot_count completed = expected_count)
         "pagination retained duplicate row slots";
       check
         (Timeline.find_block completed ~block_id:(Journal_model.id neighbor)
          = Some neighbor)
         "pagination modified a neighboring day";
       check
         (Timeline.pending_request completed = None
          && Timeline.next_request completed = None)
         "completed pagination retained a request";
       check
         (slot_keys
            (Timeline.apply_timeline_entry_page
               completed
               ~generation:3L
               (timeline_page [ authoritative ]))
          = slot_keys completed)
         "a repeated completion changed the timeline")
    [ 20260809; 20260808 ];
  require (!failures = []) "%s" (String.concat "\n" (List.rev !failures))
;;

let test_persistent_point_updates_and_delete () =
  let blocks = List.init 512 (fun n -> block ~order:(Printf.sprintf "%012d" n) n) in
  let initial =
    Timeline.empty ~today:20260809
    |> begin_and_apply_feed
         ~generation:1L
         ~before_day:None
         (feed [ day_feed 20260809 "Today" blocks ])
  in
  let replacement = block ~order:"000000000511" ~source:"Updated sibling" 511 in
  Gc.full_major ();
  let live_before = (Gc.stat ()).live_words in
  let updated = Timeline.replace_block initial replacement in
  Gc.full_major ();
  let retained_words = (Gc.stat ()).live_words - live_before in
  require (slot_keys initial = slot_keys updated) "point update changed slot ordering";
  let deleted = Timeline.remove_block initial ~block_id:(id "block" 256) in
  let changed = Timeline.replace_block deleted replacement in
  let inserted = block ~order:"000000000600" 600 |> entry in
  let current = Timeline.prepend_timeline_entry changed inserted in
  let find_source state block_id =
    retained_slots state
    |> List.find_map (function
      | Timeline.Top_level entry when Journal_model.id entry.block = block_id ->
        Some (Journal_model.source entry.block)
      | _ -> None)
  in
  require
    (find_source initial (id "block" 511) = Some "Journal entry")
    "persistent update mutated the retained old state";
  require
    (find_source current (id "block" 511) = Some "Updated sibling")
    "delete discarded an intervening point update";
  require
    (find_source current (id "block" 600) = Some "Journal entry")
    "delete discarded an intervening insertion";
  require
    (find_source current (id "block" 256) = None)
    "committed deletion restored the deleted target";
  require
    (Timeline.retained_slot_count current = 512)
    "Delete discarded a loaded sibling to enforce an obsolete retention cap";
  require
    (retained_words < 600)
    "one point update retained %d new words; expected less than 600 with structural \
     sharing"
    retained_words
;;

let test_empty_day_visibility_boundaries () =
  let load blocks =
    Timeline.empty ~today:20260809
    |> begin_and_apply_feed
         ~generation:1L
         ~before_day:None
         (feed [ day_feed 20260808 "Saturday" blocks ])
  in
  require_equal_string_list (slot_keys (load [])) [] "zero-block day must disappear";
  List.iter
    (fun blocks ->
       let state = load blocks in
       require_equal_string_list (slot_keys state) [] "complete empty day must disappear";
       require (Timeline.retained_slot_count state = 0) "hidden day reserved slots")
    [ []
    ; [ block ~day:20260808 ~source:"" 1 ]
    ; [ block ~day:20260808 ~source:" \t\r\n " 1 ]
    ; [ block ~day:20260808 ~source:"" ~child_count:1 1 ]
    ; [ block ~day:20260808 ~source:"" 1; block ~day:20260808 ~source:" " 2 ]
    ; [ block
          ~day:20260808
          ~source:""
          ~task_state:(Journal_model.Status "00000002-1615-5853-7700-000000000000")
          1
      ]
    ; [ block
          ~day:20260808
          ~source:""
          ~task_state:(Journal_model.Status "00000002-1840-1229-0800-000000000000")
          1
      ]
    ; [ block
          ~day:20260808
          ~source:""
          ~task_state:(Journal_model.Status "00000002-1827-5820-8200-000000000000")
          1
      ]
    ];
  let visible =
    [ [ block ~day:20260808 ~source:"** **" 1 ]
    ; [ Journal_model.with_tag_titles (block ~day:20260808 ~source:"" 1) ~tag_titles:["Work"] ]
    ; [ Journal_model.with_asset_file_type (block ~day:20260808 ~source:"" 1) ~asset_file_type:(Some "png") ]
    ; [ Journal_model.with_asset_file_type (block ~day:20260808 ~source:"" 1) ~asset_file_type:(Some "pdf") ]
    ]
  in
  List.iter
    (fun blocks ->
       require
         (Timeline.retained_slot_count (load blocks) = 1 + List.length blocks)
         "qualifying day was hidden")
    visible
;;

let test_empty_day_mutations_and_delete () =
  let placeholder = block ~day:20260808 ~source:" " 1 in
  let sibling = block ~day:20260808 ~order:"b" 2 in
  let older = block ~day:20260807 3 in
  let initial =
    Timeline.empty ~today:20260809
    |> begin_and_apply_feed
         ~generation:1L
         ~before_day:None
         (feed
            [ day_feed 20260808 "Saturday" [ placeholder ]
            ; day_feed 20260807 "Friday" [ older ]
            ])
  in
  let older_keys = [ "day:20260807"; "block:" ^ Journal_model.id older ] in
  require_equal_string_list
    (slot_keys initial)
    older_keys
    "initial placeholder visibility";
  require
    (Option.is_some
       (Timeline.find_block initial ~block_id:(Journal_model.id placeholder)))
    "hidden placeholder lost its graph identity";
  let content = block ~day:20260808 ~source:"Written later" 1 in
  let visible = Timeline.replace_block initial content in
  require
    (Timeline.retained_slot_count visible = 4)
    "editing hidden block did not restore its heading";
  let hidden = Timeline.replace_timeline_entry visible (entry placeholder) in
  require_equal_string_list (slot_keys hidden) older_keys "clearing content left a gap";
  let task =
    Timeline.replace_block
      hidden
      (block
         ~day:20260808
         ~source:""
         ~task_state:(Journal_model.Status "00000002-1615-5853-7700-000000000000")
         1)
  in
  require (Timeline.retained_slot_count task = 2) "status-only parent restored its card";
  let child =
    Timeline.replace_block hidden (block ~day:20260808 ~source:"" ~child_count:1 1)
  in
  require (Timeline.retained_slot_count child = 2) "child count restored an empty parent";
  let hidden = Timeline.replace_block child placeholder in
  let two = Timeline.prepend_timeline_entry hidden (entry sibling) in
  require (Timeline.retained_slot_count two = 4) "creation restored an empty sibling";
  let deleted = Timeline.remove_block two ~block_id:(Journal_model.id sibling) in
  require_equal_string_list
    (slot_keys deleted)
    older_keys
    "delete failed to hide remaining placeholder";
  let changed = Timeline.replace_block deleted content in
  require (Timeline.retained_slot_count changed = 4) "later edit lost its section";
  require
    (Journal_model.source
       (Option.get (Timeline.find_block changed ~block_id:(Journal_model.id placeholder)))
     = "Written later")
    "delete overwrote a later edit to a hidden sibling";
  let removed = Timeline.remove_block hidden ~block_id:(Journal_model.id placeholder) in
  require
    (Timeline.find_block removed ~block_id:(Journal_model.id placeholder) = None)
    "removing hidden block retained its identity";
  let recreated = Timeline.prepend_timeline_entry removed (entry sibling) in
  require
    (Timeline.retained_slot_count recreated = 4)
    "creation in an empty historical day lost heading";
  let refreshed =
    begin_and_apply_feed
      ~generation:2L
      ~before_day:None
      (feed [ day_feed 20260808 "Saturday" [] ])
      recreated
  in
  require_equal_string_list
    (slot_keys refreshed)
    []
    "refresh did not hide newly empty day";
  let replaced =
    Timeline.replace_timeline_entry_page
      refreshed
      ~page:(page 20260808 "Saturday")
      (timeline_page [ content ])
  in
  require
    (Timeline.retained_slot_count replaced = 2)
    "page completion could not restore a hidden day";
  let today =
    Timeline.empty ~today:20260809
    |> begin_and_apply_feed
         ~generation:1L
         ~before_day:None
         (feed [ day_feed 20260809 "Today" [] ])
    |> fun state -> Timeline.prepend_timeline_entry state (entry (block 5))
  in
  require_equal_string_list
    (slot_keys today)
    [ "block:" ^ id "block" 5 ]
    "today acquired a duplicate heading"
;;

let test_hidden_day_restoration_orders_siblings () =
  let placeholder = block ~day:20260808 ~order:"z" ~source:"" 1 in
  let state =
    Timeline.empty ~today:20260809
    |> begin_and_apply_feed
         ~generation:1L
         ~before_day:None
         (feed [ day_feed 20260808 "Saturday" [ placeholder ] ])
  in
  let earlier = block ~day:20260808 ~order:"a" 2 in
  let restored = Timeline.prepend_timeline_entry state (entry earlier) in
  require_equal_string_list
    (slot_keys restored)
    [ "day:20260808"
    ; "block:" ^ Journal_model.id earlier
    ]
    "restoring a hidden sibling broke its source order";
  let parent = block ~day:20260808 ~order:"z" ~source:"" ~child_count:1 1 in
  let visible = Timeline.replace_block state parent in
  let hidden = Timeline.replace_block visible placeholder in
  require_equal_string_list
    (slot_keys hidden)
    []
    "removing last child left its empty parent";
  require
    (Timeline.pending_request hidden = None)
    "hidden parent held pending child ownership"
;;

let test_empty_day_pagination_and_failure () =
  let placeholder = block ~day:20260808 ~source:"" 1 in
  let initial =
    Timeline.empty ~today:20260809
    |> begin_and_apply_feed
         ~generation:1L
         ~before_day:None
         (feed ~more:true [ day_feed ~more:true 20260808 "Saturday" [ placeholder ] ])
    |> fun state -> Timeline.observe_visible_range state ~first_index:0 ~last_exclusive:4
  in
  let request = Option.get (Timeline.next_request initial) in
  let pending = Timeline.begin_request initial ~generation:2L request in
  let failed =
    Timeline.fail_day_request
      pending
      ~generation:2L
      ~day:20260808
      ~stale_cursor:false
      ~message:"Offline"
  in
  require
    (List.mem ("day-continuation:20260808:" ^ id "page" 20260808) (slot_keys failed))
    "failed partial day lost retry affordance";
  let completed =
    Timeline.apply_timeline_entry_page pending ~generation:2L (timeline_page [])
  in
  require_equal_string_list
    (slot_keys completed)
    [ "feed-continuation:20260808" ]
    "complete placeholder day was not removed";
  require
    (Timeline.next_request completed = Some (Feed { cursor = Some {before_day=Some 20260808;skipped_day=None;after_page=None} }))
    "hidden day stopped visible feed demand";
  let empty_batch =
    begin_and_apply_feed
      ~generation:3L
      ~before_day:(Some 20260808)
      (feed ~more:true [ day_feed 20260807 "Friday" [] ])
      completed
  in
  require
    (Timeline.next_request empty_batch = Some (Feed { cursor = Some {before_day=Some 20260807;skipped_day=None;after_page=None} }))
    "empty batch did not advance by fetched boundary";
  let populated =
    begin_and_apply_feed
      ~generation:4L
      ~before_day:(Some 20260807)
      (feed [ day_feed 20260807 "Friday" [ block ~day:20260807 3 ] ])
      empty_batch
  in
  require (Timeline.retained_slot_count populated = 2) "older populated date became unreachable";
  let unknown = { (day_feed 20260808 "Saturday" []) with has_more_entries = true } in
  let state =
    Timeline.empty ~today:20260809
    |> begin_and_apply_feed ~generation:1L ~before_day:None (feed [ unknown ])
  in
  require_equal_string_list
    (slot_keys state)
    [ "day:20260808"; ("day-continuation:20260808:" ^ id "page" 20260808) ]
    "unknown day was mistaken for empty"
;;

let test_empty_day_retained_fragment_and_anchor () =
  let blocks =
    List.init 520 (fun index ->
      block
        ~day:20260808
        ~order:(Printf.sprintf "%04d" index)
        ~source:(if index = 519 then "" else "Content")
        (index + 1))
  in
  let state =
    Timeline.empty ~today:20260809
    |> begin_and_apply_feed
         ~generation:1L
         ~before_day:None
         (feed [ day_feed 20260808 "Saturday" blocks ])
  in
  let fragment =
    List.fold_left
      (fun state index -> Timeline.remove_block state ~block_id:(id "block" index))
      state
      (List.init 511 (fun i -> i + 9))
  in
  require
    (not (List.mem ("block:" ^ id "block" 520) (slot_keys fragment)))
    "loaded nonempty siblings restored an empty parent";
  let placeholder = block ~day:20260808 ~source:"" 701 in
  let state =
    Timeline.empty ~today:20260809
    |> begin_and_apply_feed
         ~generation:1L
         ~before_day:None
         (feed
            [ day_feed 20260808 "Saturday" [ block ~day:20260808 701 ]
            ; day_feed
                20260807
                "Friday"
                (List.init 60 (fun i -> block ~day:20260807 (i + 800)))
            ])
    |> fun state ->
    Timeline.observe_visible_range state ~first_index:30 ~last_exclusive:35
  in
  let visible_anchor state =
    Timeline.retained_slot state (Timeline.first_visible_index state)
    |> Option.get
    |> Timeline.slot_key
  in
  let anchor = visible_anchor state in
  let hidden = Timeline.replace_block state placeholder in
  require
    (Timeline.retained_slot_count hidden = Timeline.retained_slot_count state - 2)
    "hidden section count was stale";
  require
    (visible_anchor hidden = anchor)
    "hiding a preceding day moved the visible anchor";
  let restored = Timeline.replace_block hidden (block ~day:20260808 701) in
  require
    (visible_anchor restored = anchor)
    "restoring a preceding day moved the visible anchor"
;;

let test_parent_insertion_preserves_all_loaded_rows () =
  let parent = block ~order:"z" ~child_count:4 520 in
  let state =
    Timeline.empty ~today:20260809
    |> begin_and_apply_feed
         ~generation:1L
         ~before_day:None
         (feed
            [ day_feed
                20260809
                "Today"
                (List.init 519 (fun index ->
                   block ~order:(Printf.sprintf "%04d" index) (index + 1)))
            ])
  in
  let state = Timeline.prepend_timeline_entry state (entry parent) in
  let loaded = state in
  require
    (Timeline.retained_slot_count loaded = 520)
    "parent insertion discarded loaded rows"
;;


let test_jump_down_targets_last_block_then_previous_day () =
  let today_first = block ~order:"a" ~source:"Today first" 601 in
  let today_last = block ~order:"z" ~source:"Today last" 602 in
  let older_first = block ~day:20260808 ~order:"a" ~source:"Older first" 603 in
  let oldest_blocks =
    List.init 3 (fun index ->
      block ~day:20260807 ~order:(Printf.sprintf "%04d" index) ~source:"Oldest" (604 + index))
  in
  let state =
    Timeline.empty ~today:20260809
    |> begin_and_apply_feed
         ~generation:1L
         ~before_day:None
         (feed
            [ day_feed 20260809 "Today" [ today_first; today_last ]
            ; day_feed 20260808 "Older" [ older_first ]
            ; day_feed 20260807 "Oldest" oldest_blocks
            ])
    |> Timeline.observe_visible_range ~first_index:0 ~last_exclusive:1
  in
  let jumped = Timeline.request_jump_down state in
  let token = Timeline.scroll_generation jumped in
  require
    (Timeline.scroll_target jumped
     = Some (token, "20260809", "block:" ^ id "block" 602, Ui.View.Native_list.Center, true))
    "first downward jump did not center the current day's last block with animation";
  let completed = Timeline.complete_scroll jumped ~token ~outcome:Ui.Event.Payload.Succeeded in
  let visible =
    Timeline.observe_visible_range completed ~first_index:0 ~last_exclusive:3
  in
  let older = Timeline.request_jump_down visible in
  require
    (Timeline.scroll_target older
     = Some
         ( Timeline.scroll_generation older
         , "20260808"
         , "block:" ^ id "block" 603
         , Ui.View.Native_list.Top
         , true ))
    "second downward jump did not target the previous day's first block with animation";
  let older_token = Timeline.scroll_generation older in
  let sparse_visible =
    Timeline.complete_scroll older ~token:older_token ~outcome:Ui.Event.Payload.Succeeded
    |> Timeline.observe_visible_range ~first_index:0 ~last_exclusive:7
  in
  let oldest = Timeline.request_jump_down sparse_visible in
  require
    (Timeline.scroll_target oldest
     = Some
         ( Timeline.scroll_generation oldest
         , "20260807"
         , "block:" ^ id "block" 604
         , Ui.View.Native_list.Top
         , true ))
    "a visible sparse day did not advance directly to the next older day";
  let oldest_token = Timeline.scroll_generation oldest in
  let oldest_visible =
    Timeline.complete_scroll oldest ~token:oldest_token ~outcome:Ui.Event.Payload.Succeeded
    |> Timeline.observe_visible_range ~first_index:5 ~last_exclusive:7
  in
  let oldest_last = Timeline.request_jump_down oldest_visible in
  require
    (Timeline.scroll_target oldest_last
     = Some
         ( Timeline.scroll_generation oldest_last
         , "20260807"
         , "block:" ^ id "block" 606
         , Ui.View.Native_list.Center
         , true ))
    "an entered longer day did not center its invisible last block"
;;

let test_jump_down_loads_incomplete_day_before_scrolling () =
  let first = block ~order:"a" ~source:"Today first" 611 in
  let state =
    Timeline.empty ~today:20260809
    |> begin_and_apply_feed
         ~generation:1L
         ~before_day:None
         (feed [ day_feed ~more:true 20260809 "Today" [ first ] ])
    |> Timeline.observe_visible_range ~first_index:0 ~last_exclusive:1
  in
  let waiting = Timeline.request_jump_down state in
  require
    (Timeline.scroll_target waiting = None)
    "incomplete day jumped before its last block was loaded";
  let request =
    require_day_request (Timeline.next_request waiting) ~day:20260809 "jump pagination"
  in
  let second = block ~order:"z" ~source:"Today last" 612 in
  let pending = Timeline.begin_request waiting ~generation:2L request in
  let completion =
    Timeline.Apply_feed { generation = 2L; feed = feed [ day_feed 20260809 "Today" [ second ] ] }
  in
  let loaded = Timeline.advance pending completion in
  require
    (Timeline.scroll_target loaded
     = Some
         ( Timeline.scroll_generation loaded
         , "20260809"
         , "block:" ^ id "block" 612
         , Ui.View.Native_list.Center
         , true ))
    "completed jump pagination did not center the loaded last block with animation";
  let replacement =
    Timeline.Replace_timeline_entry_page
      { page = page 20260809 "Today"; value = timeline_page [ first; second ] }
  in
  let replaced = Timeline.Test.step pending replacement in
  let token = Int64.succ (Timeline.scroll_generation pending) in
  require
    (Timeline.pending_request replaced.next = None
     && Timeline.scroll_generation replaced.next = token
     && Timeline.scroll_target replaced.next
        = Some (token, "20260809", "block:" ^ Journal_model.id second, Ui.View.Native_list.Center, true))
    "same-day replacement did not center the final block exactly once";
  require
    (Timeline.Test.postcond pending replacement replaced)
    "replacement postcondition rejected the resumed jump";
  let late = Timeline.Test.step replaced.next completion in
  require
    (late.next == replaced.next && late.effects = [])
    "late feed completion changed the jump after same-day replacement"
;;

let test_initial_feed_resumes_waiting_jump () =
  let day = 20260809 in
  let first = block ~order:"a" 613 in
  let last = block ~order:"z" 614 in
  let waiting =
    Timeline.empty ~today:day
    |> fun state ->
    Timeline.begin_request state ~generation:1L (Feed { cursor = None })
    |> fun state ->
    Timeline.replace_timeline_entry_page
      state
      ~page:(page day "Today")
      (timeline_page ~continuation:(continuation_of_entries ~more:true [ entry first ]) [ first ])
    |> Timeline.request_jump_down
  in
  require
    (Timeline.pending_request waiting = Some (1L, Timeline.Feed { cursor = None })
     && Timeline.scroll_target waiting = None)
    "downward jump must wait behind the initial feed";
  let replaced =
    Timeline.begin_request waiting ~generation:2L (Feed { cursor = None })
    |> fun state ->
    Timeline.replace_timeline_entry_page state ~page:(page day "Today") (timeline_page [ first; last ])
  in
  List.iter
    (fun event ->
       let transition = Timeline.Test.step replaced event in
       require
         (transition.next == replaced && Timeline.Test.postcond replaced event transition)
         "rejected %s resumed a waiting jump from %s to %s"
         (Timeline.Test.show_input_event event)
         (Timeline.Test.show replaced)
         (Timeline.Test.show transition.next))
    [ Timeline.Apply_feed { generation = 1L; feed = feed [] }
    ; Timeline.Fail_day_request
        { generation = 2L; day = 20260809; stale_cursor = false; message = "wrong-kind" }
    ];
  let event =
    Timeline.Apply_feed { generation = 1L; feed = feed [ day_feed day "Today" [ first; last ] ] }
  in
  let transition = Timeline.Test.step waiting event in
  let token = Int64.succ (Timeline.scroll_generation waiting) in
  require
    (Timeline.scroll_generation transition.next = token
     && Timeline.scroll_target transition.next
        = Some (token, string_of_int day, "block:" ^ Journal_model.id last, Ui.View.Native_list.Center, true))
    "initial feed completion did not center the waiting jump on the last block";
  require
    (Timeline.Test.postcond waiting event transition)
    "Apply_feed postcondition rejected the native scroll for a waiting downward jump";
  let wrong_target =
    Timeline.replace_timeline_entry_page
      transition.next
      ~page:(page day "Today")
      (timeline_page [ first; last; block ~order:"zz" 615 ])
  in
  require
    (not (Timeline.Test.postcond waiting event { transition with next = wrong_target }))
    "Apply_feed postcondition accepted centering the penultimate block";
  let visible = Timeline.observe_visible_range waiting ~first_index:0 ~last_exclusive:1 in
  let older = block ~day:20260808 616 in
  let event =
    Timeline.Apply_feed
      { generation = 1L
      ; feed = feed [ day_feed day "Today" [ first ]; day_feed 20260808 "Older" [ older ] ]
      }
  in
  let transition = Timeline.Test.step visible event in
  require
    (Timeline.scroll_target transition.next
     = Some (token, "20260808", "block:" ^ Journal_model.id older, Ui.View.Native_list.Top, true)
     && Timeline.Test.postcond visible event transition)
    "a waiting jump with the last block visible should advance to the first older block"
;;

let test_jump_down_after_first_capture_loads_absent_day () =
  let state =
    Timeline.empty ~today:20260809
    |> begin_and_apply_feed
         ~generation:1L
         ~before_day:None
         (feed [ day_feed 20260808 "Older" [ block ~day:20260808 613 ] ])
    |> fun state -> Timeline.prepend_timeline_entry state (entry (block ~day:20260809 ~order:"0" 614))
  in
  let state =
    Timeline.complete_scroll
      state
      ~token:(Timeline.scroll_generation state)
      ~outcome:Ui.Event.Payload.Succeeded
    |> Timeline.observe_visible_range ~first_index:0 ~last_exclusive:1
  in
  let waiting = Timeline.request_jump_down state in
  require
    (Timeline.scroll_target waiting = None)
    "first Capture jumped before establishing whether the new day was complete";
  (match Timeline.next_request waiting with
   | Some (Timeline.Day { day = 20260809; page_id = _; after = None }) -> ()
   | Some (Timeline.Day { after = Some _; _ }) ->
     fail "first Capture jump pagination did not start at the day's initial cursor"
   | Some (Timeline.Day _) | Some (Timeline.Feed _) | None ->
     fail "first Capture jump did not produce an initial day request")
;;

let test_jump_down_availability_reflects_empty_timeline () =
  let empty = Timeline.empty ~today:20260809 in
  require
    (not (Timeline.jump_down_available empty))
    "empty Timeline offered an unavailable downward jump";
  let populated =
    Timeline.empty ~today:20260809
    |> begin_and_apply_feed
         ~generation:1L
         ~before_day:None
         (feed [ day_feed 20260809 "Today" [ block 620 ] ])
    |> Timeline.observe_visible_range ~first_index:0 ~last_exclusive:1
  in
  require
    (not (Timeline.jump_down_available populated))
    "a fully visible final journal offered an unavailable downward jump"
;;

let test_capture_scroll_commands_are_explicit () =
  let initial =
    Timeline.empty ~today:20260809
    |> begin_and_apply_feed
         ~generation:1L
         ~before_day:None
         (feed [ day_feed 20260809 "Today" (make_page 0 20) ])
  in
  let scrolled =
    Timeline.observe_visible_range initial ~first_index:10 ~last_exclusive:20
  in
  let captured =
    Timeline.prepend_timeline_entry scrolled (entry (block ~order:"new" 30001))
  in
  require
    (Timeline.scroll_generation captured > Timeline.scroll_generation scrolled)
    "Capture did not request a new native scroll command";
  require
    (Timeline.first_visible_index captured = 0)
    "Capture did not reset pagination visibility to the top";
  require
    (Timeline.scroll_target captured
     = Some (Timeline.scroll_generation captured, "20260809", "block:" ^ id "block" 0, Ui.View.Native_list.Top, false))
    "Capture must target the first Journal row, not its chronologically later insertion";
  let observed =
    Timeline.observe_visible_range captured ~first_index:0 ~last_exclusive:10
  in
  require
    (Timeline.scroll_generation observed = Timeline.scroll_generation captured)
    "native visibility repeated the Capture scroll command";
  let updated =
    Timeline.replace_block observed (block ~order:"new" ~source:"Updated" 30001)
  in
  require
    (Timeline.scroll_generation updated = Timeline.scroll_generation captured)
    "background content update requested a scroll reset";
  let second =
    Timeline.prepend_timeline_entry updated (entry (block ~order:"newer" 30002))
  in
  require
    (Timeline.scroll_generation second > Timeline.scroll_generation captured)
    "second Capture reused the previous native scroll command"
;;

let test_capture_scroll_terminal_ownership () =
  let first =
    Timeline.prepend_timeline_entry
      (Timeline.empty ~today:20260809)
      (entry (block ~order:"first" 40001))
  in
  let token = Timeline.scroll_generation first in
  let request = Timeline.scroll_target first in
  require (Option.is_some request) "Capture must freeze a row target";
  let refreshed =
    Timeline.reset first ~today:20260809
    |> begin_and_apply_feed
         ~generation:2L
         ~before_day:None
         (feed [ day_feed 20260809 "Today" [ block ~order:"first" 40001 ] ])
  in
  require
    (Timeline.scroll_target refreshed = request)
    "same-graph feed refresh cancelled an uncompleted Capture scroll";
  let observed = Timeline.observe_visible_range first ~first_index:0 ~last_exclusive:1 in
  require
    (Timeline.scroll_target observed = request)
    "visibility must not complete scrolling";
  let second =
    Timeline.prepend_timeline_entry observed (entry (block ~order:"second" 40002))
  in
  let latest = Timeline.scroll_target second in
  List.iter
    (fun outcome ->
       let stale = Timeline.complete_scroll second ~token ~outcome in
       require
         (Timeline.scroll_target stale = latest)
         "stale completion consumed a replacement scroll";
       let completed =
         Timeline.complete_scroll
           stale
           ~token:(Timeline.scroll_generation second)
           ~outcome
       in
       require
         (Timeline.scroll_target completed = None)
         "terminal outcome did not release scroll request";
       require
         (Timeline.scroll_outcome completed = Some outcome)
         "terminal outcome was lost";
       let duplicate = Timeline.complete_scroll completed ~token ~outcome in
       require
         (Timeline.scroll_outcome duplicate = Some outcome)
         "duplicate completion changed state")
    Ui.Event.Payload.
      [ Succeeded; Missing_target; Cancelled; Superseded; Positioning_failed ]
;;

let test_parent_only_cards_and_point_updates () =
  let tagged =
    Journal_model.with_tag_titles
      (block ~day:20260808 ~source:"" 4)
      ~tag_titles:[ "Work" ]
  in
  let image =
    Journal_model.with_asset_file_type
      (block ~day:20260808 ~source:"" 5)
      ~asset_file_type:(Some "png")
  in
  let file =
    Journal_model.with_asset_file_type
      (block ~day:20260808 ~source:"" 6)
      ~asset_file_type:(Some "pdf")
  in
  let invalid =
    block
      ~day:20260808
      ~source:""
      ~task_state:(Journal_model.Status "00000002-1840-1229-0800-000000000000")
      ~child_count:10001
      1
  in
  let content = block ~day:20260808 3 in
  let state =
    Timeline.empty ~today:20260809
    |> begin_and_apply_feed
         ~generation:1L
         ~before_day:None
         (feed
            [ day_feed
                20260808
                "Saturday"
                [ invalid
                ; block ~day:20260808 ~source:" \t" 2
                ; content
                ; tagged
                ; image
                ; file
                ]
            ])
  in
  require_equal_string_list
    (slot_keys state)
    ("day:20260808" :: List.map (fun n -> "block:" ^ id "block" n) [ 3; 4; 5; 6 ])
    "children or status kept an empty parent, or metadata-only parent disappeared";
  let cleared =
    Timeline.replace_block state (block ~day:20260808 ~source:"" ~child_count:3 3)
  in
  require
    (not (List.mem ("block:" ^ id "block" 3) (slot_keys cleared)))
    "clearing a parent kept its card because children exist";
  let restored = Timeline.replace_timeline_entry cleared (entry content) in
  require
    (List.mem ("block:" ^ id "block" 3) (slot_keys restored))
    "canonical content could not restore a previously filtered parent";
  let statuses = Timeline.replace_block restored invalid in
  require
    (not (List.mem ("block:" ^ id "block" 1) (slot_keys statuses)))
    "status-only point update restored an empty card"
;;

let test_partial_day_parent_restore () =
  let summary : Journal_graph_projection.child_summary =
    { block_id = id "block" 771; source = "Preserved summary"; asset_file_type = None }
  in
  let original = block ~day:20260808 ~order:"b" ~child_count:4 770 in
  let count state =
    Timeline.fold_slots
      (fun n -> function
         | Top_level _ -> n + 1
         | _ -> n)
      0
      state
  in
  let failures = ref [] in
  List.iter
    (fun partial ->
       List.iter
         (fun use_entry ->
            List.iter
              (fun restore ->
                 try
                   let first_entry = entry ~child_summaries:[ summary ] original in
                   let day =
                     { (day_feed ~more:partial 20260808 "Saturday" [ original ]) with
                       entries = [ first_entry ]
                     }
                   in
                   let first =
                     Timeline.empty ~today:20260809
                     |> begin_and_apply_feed
                          ~generation:1L
                          ~before_day:None
                          (feed [ day ])
                   in
                   let update state value =
                     if use_entry
                     then
                       Timeline.replace_timeline_entry
                         state
                         (entry ~child_summaries:[ summary ] value)
                     else Timeline.replace_block state value
                   in
                   let cleared =
                     update
                       first
                       (block ~day:20260808 ~order:"b" ~source:"" ~child_count:4 770)
                   in
                   require (count cleared = 0) "partial-day clear kept an empty card";
                   let restored = update cleared restore in
                   Printf.printf
                     "partial=%b interface=%s cards=%d->%d->%d\n%!"
                     partial
                     (if use_entry then "entry" else "block")
                     (count first)
                     (count cleared)
                     (count restored);
                   require
                     (count restored = 1)
                     "partial=%b interface=%s qualifying parent did not restore"
                     partial
                     (if use_entry then "entry" else "block");
                   let duplicate = update restored restore in
                   require
                     (count duplicate = 1)
                     "repeated restoration duplicated the parent";
                   let shown =
                     Timeline.fold_slots
                       (fun found -> function
                          | Top_level e -> Some e
                          | _ -> found)
                       None
                       duplicate
                     |> Option.get
                   in
                   require
                     (shown.child_summaries = [ summary ])
                     "model restoration dropped retained child summaries";
                   require
                     (Timeline.pending_request duplicate = None)
                     "restoration started another read";
                   let cursors =
                     Timeline.fold_slots
                       (fun acc -> function
                          | Day_continuation { after; _ } -> after :: acc
                          | _ -> acc)
                       []
                       duplicate
                   in
                   require
                     (cursors = if partial then [ day.continuation ] else [])
                     "restoration changed continuation";
                   let earlier = block ~day:20260808 ~order:"a" 769 in
                   let sorted =
                     Timeline.prepend_timeline_entry duplicate (entry earlier)
                   in
                   let ids =
                     Timeline.fold_slots
                       (fun acc -> function
                          | Top_level e -> Journal_model.id e.block :: acc
                          | _ -> acc)
                       []
                       sorted
                     |> List.rev
                   in
                   require_equal_string_list
                     ids
                     [ Journal_model.id earlier; Journal_model.id original ]
                     "restoration broke sibling order"
                 with
                 | Failure s -> failures := s :: !failures)
              [ block ~day:20260808 ~order:"b" ~source:"Restored" ~child_count:4 770
              ; Journal_model.with_tag_titles
                  (block ~day:20260808 ~order:"b" ~source:"" ~child_count:4 770)
                  ~tag_titles:[ "Work" ]
              ; Journal_model.with_asset_file_type
                  (block ~day:20260808 ~order:"b" ~source:"" ~child_count:4 770)
                  ~asset_file_type:(Some "pdf")
              ])
         [ false; true ])
    [ false; true ];
  require (!failures = []) "%s" (String.concat "\n" (List.rev !failures))
;;

let test_sync_prefix_retains_history_and_anchor () =
  let roots = List.init 80 (fun i -> block ~order:(Printf.sprintf "%04d" i) (1000 + i)) in
  let older =
    List.init 10 (fun i ->
      block ~day:20260808 ~order:(Printf.sprintf "%04d" i) (2000 + i))
  in
  let loaded =
    Timeline.empty ~today:20260809
    |> begin_and_apply_feed
         ~generation:1L
         ~before_day:None
         (feed
            [ day_feed ~more:true 20260809 "Today" roots
            ; day_feed 20260808 "Yesterday" older
            ])
    |> Timeline.observe_visible_range ~first_index:65 ~last_exclusive:70
  in
  let anchor state =
    Timeline.retained_slot state (Timeline.first_visible_index state)
    |> Option.map Timeline.slot_key
  in
  let prefix = List.tl (List.take 31 roots) in
  let refreshed =
    Timeline.begin_request loaded ~generation:2L (Timeline.Feed { cursor = None })
    |> fun state ->
    Timeline.refresh_feed
      state
      ~generation:2L
      ~complete:true
      (feed ~more:true [ day_feed ~more:true 20260809 "Today" prefix ])
  in
  require (anchor refreshed = anchor loaded) "sync prefix lost the stable visible anchor";
  let ids state =
    retained_slots state
    |> List.filter_map (function
      | Timeline.Top_level e -> Some (Journal_model.id e.block)
      | _ -> None)
  in
  require
    (List.length (ids refreshed) = 89)
    "sync prefix discarded loaded same-day or older suffix";
  require
    (not (List.mem (Journal_model.id (List.hd roots)) (ids refreshed)))
    "deleted prefix root survived refresh";
  let exhausted =
    Timeline.begin_request refreshed ~generation:3L (Timeline.Feed { cursor = None })
    |> fun state ->
    Timeline.refresh_feed
      state
      ~generation:3L
      ~complete:true
      (feed [ day_feed 20260809 "Today" (List.take 10 roots) ])
  in
  require
    (List.length (ids exhausted) = 10)
    "authoritative exhaustion retained deleted suffix";
  let unchanged =
    Timeline.refresh_feed loaded ~generation:999L ~complete:true (feed [])
  in
  require (unchanged == loaded) "stale refresh modified the loaded timeline"
;;

let test_unified_batch_continues_across_days () =
  let roots = List.init 40 (fun i -> block ~order:(Printf.sprintf "%04d" i) (3000+i)) in
  let older = List.init 20 (fun i -> block ~day:20260808 ~order:(Printf.sprintf "%04d" i) (4000+i)) in
  let loaded = Timeline.empty ~today:20260809
    |> begin_and_apply_feed ~generation:1L ~before_day:None
      (feed ~more:true [day_feed ~more:true 20260809 "Today" (List.take 30 roots);day_feed ~more:true 20260808 "Yesterday" (List.take 10 older)])
    |> Timeline.observe_visible_range ~first_index:36 ~last_exclusive:39 in
  let anchor state = Timeline.retained_slot state (Timeline.first_visible_index state) |> Option.map Timeline.slot_key in
  let continuation = List.find_map (function Timeline.Day_continuation d -> Some d.after | _ -> None) (retained_slots loaded) |> Option.get in
  let pending = Timeline.begin_request loaded ~generation:2L (Timeline.Day {day=20260809;page_id = (id "page" 20260809);after=continuation}) in
  let batch = feed ~more:true [day_feed 20260809 "Today" (List.drop 30 roots);day_feed ~more:true 20260808 "Yesterday" older] in
  let complete = Timeline.apply_feed pending ~generation:2L batch in
  let ids state = retained_slots state |> List.filter_map (function Timeline.Top_level e -> Some (Journal_model.id e.block) | _ -> None) in
  require (List.length (ids complete)=60) "continued batch did not append thirty roots across dates";
  require (List.length (List.sort_uniq String.compare (ids complete))=60) "continued batch duplicated roots";
  require (anchor complete=anchor loaded) "cross-date batch lost the visible UUID anchor";
  require (Timeline.pending_request complete=None) "continued batch retained pending request";
  let duplicate = Timeline.apply_feed complete ~generation:2L batch in
  require (duplicate==complete) "duplicate batch completion changed Timeline"
;;

let test_older_feed_failure_releases_request () =
  let loaded=Timeline.empty ~today:20260809
    |> begin_and_apply_feed ~generation:1L ~before_day:None
      (feed ~more:true [day_feed 20260809 "Today" [block 8000]])
    |> Timeline.observe_visible_range ~first_index:0 ~last_exclusive:2 in
  let pending=Timeline.begin_request loaded ~generation:2L (Timeline.Feed { cursor = Some {before_day=Some 20260809;skipped_day=None;after_page=None} }) in
  let ignored=Timeline.fail_feed_request pending ~generation:1L in
  require (ignored==pending) "old feed failure retired a newer request";
  let failed=Timeline.fail_feed_request pending ~generation:2L in
  require (Timeline.pending_request failed=None) "older-date failure left pagination pending";
  require (Timeline.next_request failed=None) "older-date failure started an automatic retry loop";
  require (slot_keys failed=slot_keys loaded) "older-date failure discarded retained rows";
  let retried=Timeline.observe_visible_range failed ~first_index:0 ~last_exclusive:2 in
  require (Timeline.next_request retried=Some (Timeline.Feed { cursor = Some {before_day=Some 20260809;skipped_day=None;after_page=None} })) "new visible demand cannot retry older dates"
;;

let prefix_root_ids state =
  Timeline.fold_slots (fun ids -> function
    | Timeline.Top_level e -> Journal_model.id e.block :: ids
    | _ -> ids) [] state |> List.rev
;;

let require_prefix_identity state expected =
  let keys = slot_keys state in
  require (List.length keys = List.length (List.sort_uniq String.compare keys))
    "prefix/suffix merge duplicated a native slot key";
  require_equal_string_list (prefix_root_ids state)
    (List.map Journal_model.id expected) "prefix/suffix merge lost or reordered roots"
;;

let prefix_anchor state =
  Timeline.retained_slot state (Timeline.first_visible_index state)
  |> Option.map Timeline.slot_key
;;

let load_prefix_history count =
  let roots = List.init count (fun i -> block ~order:(Printf.sprintf "%04d" i) (9000+i)) in
  let first = List.take 30 roots in
  let initial = Timeline.empty ~today:20260809
    |> begin_and_apply_feed ~generation:1L ~before_day:None
      (feed [day_feed ~more:true 20260809 "Today" first]) in
  let after = continuation_of_entries ~more:true (List.map entry first) in
  let loaded = Timeline.begin_request initial ~generation:2L (Timeline.Day {day=20260809;page_id = (id "page" 20260809);after})
    |> fun state -> Timeline.apply_timeline_entry_page state ~generation:2L
      (timeline_page (List.drop 30 roots)) in
  require_prefix_identity loaded roots;
  roots, loaded
;;

let refresh_prefix state ~generation ~complete roots =
  Timeline.begin_request state ~generation (Timeline.Feed { cursor = None })
  |> fun state -> Timeline.refresh_feed state ~generation ~complete
    (feed [day_feed ~more:true 20260809 "Today" roots])
;;

let check_reordered_prefix ~partial ~delete () =
  let count = if delete then 32 else 31 in
  let roots, loaded = load_prefix_history count in
  let loaded = Timeline.observe_visible_range loaded ~first_index:10 ~last_exclusive:13 in
  let moved = block ~order:"-001" ~source:"Remote moved root" ~revision:"block-2" (9000+count-1) in
  let expected = moved :: List.filteri (fun i _ -> i <> count-1 && (not delete || i <> 5)) roots in
  let prefix = List.take (if partial then 10 else 30) expected in
  let refreshed = refresh_prefix loaded ~generation:3L ~complete:(not partial) prefix in
  require_prefix_identity refreshed expected;
  require (Journal_model.source (Option.get (Timeline.find_block refreshed ~block_id:(Journal_model.id moved))) = "Remote moved root")
    "old suffix content replaced the fresh prefix value";
  require (prefix_anchor refreshed = prefix_anchor loaded) "reorder moved an unaffected UUID anchor";
  require (Timeline.scroll_generation refreshed = Timeline.scroll_generation loaded)
    "prefix refresh introduced a scroll command";
  let refreshed = if partial then
      refresh_prefix refreshed ~generation:3L ~complete:true (List.take 30 expected)
    else refreshed in
  require_prefix_identity refreshed expected;
  let repeated = refresh_prefix refreshed ~generation:4L ~complete:true (List.take 30 expected) in
  require_prefix_identity repeated expected;
  require (retained_slots repeated = retained_slots refreshed) "same prefix refresh changed the presented slots";
  let page_first = Timeline.replace_timeline_entry_page loaded
      ~page:(page 20260809 "Today") (timeline_page expected) in
  let prefix_after = refresh_prefix page_first ~generation:3L ~complete:true (List.take 30 expected) in
  require_prefix_identity prefix_after expected;
  require (prefix_anchor prefix_after = prefix_anchor loaded) "reverse refresh order moved the surviving anchor";
  let reconciled = Timeline.replace_timeline_entry_page repeated
      ~page:(page 20260809 "Today") (timeline_page (List.tl expected)) in
  require_prefix_identity reconciled (List.tl expected);
  require (prefix_anchor reconciled = prefix_anchor loaded) "authoritative deletion moved the surviving anchor"
;;

let check_cross_day_prefix_move ~complete_older () =
  let today = List.init 30 (fun i -> block ~order:(Printf.sprintf "%04d" i) (9100+i)) in
  let old = block ~day:20260808 ~order:"0000" 9200 in
  let initial = Timeline.empty ~today:20260809
    |> begin_and_apply_feed ~generation:1L ~before_day:None
      (feed ~more:true [day_feed 20260809 "Today" today]) in
  let loaded = initial |> begin_and_apply_feed ~generation:2L ~before_day:(Some 20260809)
      (feed [day_feed ~more:(not complete_older) 20260808 "Yesterday" [old]])
    |> Timeline.observe_visible_range ~first_index:31 ~last_exclusive:32 in
  let moved = block ~order:"-001" ~revision:"block-2" ~source:"Moved into Today" 9200 in
  let expected = moved :: today in
  let refreshed = refresh_prefix loaded ~generation:3L ~complete:true (List.take 30 expected) in
  require_prefix_identity refreshed expected;
  require (prefix_anchor refreshed = prefix_anchor loaded) "cross-day move lost its visible UUID anchor";
  require (Journal_model.journal_day (Option.get (Timeline.find_block refreshed ~block_id:(Journal_model.id moved))) = 20260809)
    "old suffix copy won over the moved prefix root";
  if complete_older then (
    require (not (List.mem "day:20260808" (slot_keys refreshed))) "moving the last root left an empty old-day heading";
    require_prefix_identity (Timeline.remove_block refreshed ~block_id:(Journal_model.id moved)) today)
  else (
    let after = continuation_of_entries ~more:true [entry old] in
    require (List.exists (function Timeline.Day_continuation d -> d.day=20260808 && d.after=after | _ -> false)
        (retained_slots refreshed)) "move discarded the unread old-day continuation";
    let rest = [block ~day:20260808 ~order:"0001" 9201;block ~day:20260808 ~order:"0002" 9202] in
    let completed = Timeline.begin_request refreshed ~generation:4L (Timeline.Day {day=20260808;page_id = (id "page" 20260808);after})
      |> fun state -> Timeline.apply_timeline_entry_page state ~generation:4L (timeline_page rest) in
    require_prefix_identity completed (expected @ rest);
    require (prefix_anchor completed = prefix_anchor refreshed) "later page moved the retained UUID anchor";
    let cleared = List.fold_left (fun state b -> Timeline.remove_block state ~block_id:(Journal_model.id b)) completed rest in
    require_prefix_identity cleared expected;
    require (not (List.mem "day:20260808" (slot_keys cleared))) "moved suffix identity corrupted the old-day count")
;;

let check_root_reordered_out_of_prefix () =
  let roots, loaded = load_prefix_history 31 in
  let loaded = Timeline.observe_visible_range loaded ~first_index:10 ~last_exclusive:13 in
  let moved = block ~order:"9999" ~revision:"block-2" 9000 in
  let first = List.tl roots in
  let refreshed = refresh_prefix loaded ~generation:3L ~complete:true first in
  require_prefix_identity refreshed first;
  require (prefix_anchor refreshed = prefix_anchor loaded) "outward reorder moved an unaffected anchor";
  let after = continuation_of_entries ~more:true (List.map entry first) in
  let completed = Timeline.begin_request refreshed ~generation:4L (Timeline.Day {day=20260809;page_id = (id "page" 20260809);after})
    |> fun state -> Timeline.apply_timeline_entry_page state ~generation:4L (timeline_page [moved]) in
  require_prefix_identity completed (first @ [moved]);
  require (prefix_anchor completed = prefix_anchor loaded) "pagination lost the surviving anchor";
  let duplicate = Timeline.apply_timeline_entry_page completed ~generation:4L (timeline_page [moved]) in
  require (duplicate == completed) "duplicate page completion changed the reordered history"
;;

let test_prefix_identity_merge () =
  let failures = ref [] in
  List.iter (fun (name, run) -> try run () with Failure message -> failures := (name ^ ": " ^ message) :: !failures)
    [ "same-day reorder", check_reordered_prefix ~partial:false ~delete:false
    ; "partial prefix reorder", check_reordered_prefix ~partial:true ~delete:false
    ; "reorder and prefix deletion", check_reordered_prefix ~partial:false ~delete:true
    ; "move from exhausted older day", check_cross_day_prefix_move ~complete_older:true
    ; "move from paginated older day", check_cross_day_prefix_move ~complete_older:false
    ; "reorder out of prefix then paginate", check_root_reordered_out_of_prefix ];
  require (!failures = []) "%s" (String.concat "\n" (List.rev !failures))
;;

let test_today_priority_projection_and_refresh () =
  let today = 20260808
  and future = 20260809
  and older = 20260807 in
  let roots day start count =
    List.init count (fun i -> block ~day ~order:(Printf.sprintf "%04d" i) (start + i))
  in
  let future_roots = roots future 15000 61
  and today_roots = roots today 16000 61
  and older_roots = roots older 17000 3 in
  let cursor before_day =
    Journal_graph_projection.{ before_day; skipped_day = Some today; after_page = None }
  in
  let priority ?continuation days =
    { (feed days) with prioritized_day = Some today; continuation }
  in
  let all_ids state = prefix_root_ids state in
  let assert_state state expected label =
    let ids = all_ids state in
    require
      (List.sort String.compare ids
       = List.sort String.compare (List.map Journal_model.id expected))
      "%s lost or duplicated a root"
      label;
    let days =
      Timeline.fold_slots
        (fun xs -> function
           | Timeline.Top_level e -> Journal_model.journal_day e.block :: xs
           | _ -> xs)
        []
        state
      |> List.rev
    in
    require
      (days = List.sort (fun a b -> Int.compare b a) days)
      "%s changed display date order"
      label
  in
  let failures = ref [] in
  let check name f =
    try f () with
    | Failure m -> failures := (name ^ ": " ^ m) :: !failures
  in
  check "deferred future pages precede loaded Today" (fun () ->
    let initial =
      Timeline.empty ~today
      |> begin_and_apply_feed
           ~generation:1L
           ~before_day:None
           (priority
              ~continuation:(cursor None)
              [ day_feed today "Today" (List.take 30 today_roots) ])
    in
    let initial =
      Timeline.observe_visible_range initial ~first_index:5 ~last_exclusive:8
    in
    let anchor = prefix_anchor initial in
    let next =
      Timeline.begin_request initial ~generation:2L (Feed { cursor = Some (cursor None) })
      |> fun state ->
      Timeline.apply_feed
        state
        ~generation:2L
        (priority
           ~continuation:(cursor (Some future))
           [ day_feed ~more:true future "Future" (List.take 30 future_roots) ])
    in
    assert_state
      next
      (List.take 30 future_roots @ List.take 30 today_roots)
      "future date page";
    require
      (prefix_anchor next = anchor)
      "inserting future dates moved the Today UUID anchor");
  List.iter
    (fun count ->
       check (Printf.sprintf "refresh Today size %d" count) (fun () ->
         let loaded =
           Timeline.empty ~today
           |> begin_and_apply_feed
                ~generation:1L
                ~before_day:None
                (feed
                   [ day_feed future "Future" future_roots
                   ; day_feed today "Today" today_roots
                   ; day_feed older "Older" older_roots
                   ])
         in
         let loaded =
           Timeline.observe_visible_range loaded ~first_index:72 ~last_exclusive:75
         in
         let anchor = prefix_anchor loaded in
         let today_selected = List.take (min 30 count) today_roots in
         let days =
           (if count = 0
            then []
            else [ day_feed ~more:(count > 30) today "Today" today_selected ])
           @
           if count < 30
           then
             [ day_feed ~more:true future "Future" (List.take (30 - count) future_roots) ]
           else []
         in
         let value =
           priority
             ~continuation:(cursor (if count >= 30 then None else Some future))
             days
         in
         let loaded =
           if count <> 1
           then loaded
           else (
             let partial =
               priority
                 ~continuation:(cursor None)
                 [ day_feed today "Today" today_selected ]
             in
             let staged =
               Timeline.begin_request loaded ~generation:2L (Feed { cursor = None })
               |> fun state ->
               Timeline.refresh_feed state ~generation:2L ~complete:false partial
             in
             assert_state
               staged
               (future_roots @ today_selected @ older_roots)
               "Today-first partial refresh";
             staged)
         in
         let next =
           Timeline.begin_request loaded ~generation:2L (Feed { cursor = None })
           |> fun state -> Timeline.refresh_feed state ~generation:2L ~complete:true value
         in
         let retained_today =
           if count > 30 then today_roots else List.take count today_roots
         in
         assert_state
           next
           (future_roots @ retained_today @ older_roots)
           "priority refresh";
         if count > 30
         then
           require
             (prefix_anchor next = anchor)
             "priority refresh moved retained UUID anchor";
         require
           (Timeline.refresh_feed next ~generation:1L ~complete:true value == next)
           "retired priority response changed state"))
    [ 0; 1; 30; 61 ];
  List.iter
    (fun toward_today ->
       check
         (if toward_today
          then "future root moves to priority Today"
          else "Today root moves to future prefix")
         (fun () ->
            let original_today = List.take 1 today_roots in
            let loaded =
              Timeline.empty ~today
              |> begin_and_apply_feed
                   ~generation:1L
                   ~before_day:None
                   (feed
                      [ day_feed future "Future" future_roots
                      ; day_feed today "Today" original_today
                      ; day_feed older "Older" older_roots
                      ])
            in
            let source =
              if toward_today
              then List.hd (List.rev future_roots)
              else List.hd original_today
            in
            let source_id = Journal_model.id source in
            let index =
              List.find_index
                (function
                  | Timeline.Top_level e -> Journal_model.id e.block = source_id
                  | _ -> false)
                (retained_slots loaded)
              |> Option.get
            in
            let loaded =
              Timeline.observe_visible_range
                loaded
                ~first_index:index
                ~last_exclusive:(index + 1)
            in
            let moved =
              block
                ~day:(if toward_today then today else future)
                ~order:"-001"
                ~source:"Moved root"
                ~revision:"block-2"
                (if toward_today then 15060 else 16000)
            in
            let future_after =
              if toward_today then List.take 60 future_roots else moved :: future_roots
            in
            let today_after = if toward_today then moved :: original_today else [] in
            let value =
              priority
                [ day_feed today "Today" today_after
                ; day_feed
                    ~more:true
                    future
                    "Future"
                    (List.take (30 - List.length today_after) future_after)
                ]
            in
            let next =
              Timeline.begin_request loaded ~generation:2L (Feed { cursor = None })
              |> fun state ->
              Timeline.refresh_feed state ~generation:2L ~complete:true value
            in
            assert_state
              next
              (future_after @ today_after @ older_roots)
              "cross-range UUID move";
            require
              (prefix_anchor next = prefix_anchor loaded)
              "cross-range move lost its UUID anchor";
            let cleared =
              List.fold_left
                (fun state root ->
                   Timeline.remove_block state ~block_id:(Journal_model.id root))
                next
                future_after
            in
            assert_state cleared (today_after @ older_roots) "future deletion after move";
            require
              (not (List.mem ("day:" ^ string_of_int future) (slot_keys cleared)))
              "cross-range move corrupted old-day count"))
    [ true; false ];
  if !failures <> [] then fail "%s" (String.concat "\n" (List.rev !failures))
;;

let test_cross_page_ownership () =
  let today = 20260808
  and source = 20260807
  and target = 20260809 in
  let a = block ~day:source ~order:"a" 21001
  and b = block ~day:source ~order:"b" 21002 in
  let f1 = block ~day:target ~order:"a" 22001
  and f2 = block ~day:target ~order:"b" 22002 in
  let t = block ~day:today 23001 in
  let moved = block ~day:target ~order:"-1" ~revision:"moved" 21001 in
  let initial () =
    Timeline.empty ~today
    |> begin_and_apply_feed
         ~generation:1L
         ~before_day:None
         (feed
            [ day_feed target "Future" [ f1; f2 ]
            ; day_feed today "Today" [ t ]
            ; day_feed source "Past" [ a; b ]
            ])
  in
  let root_entries state =
    Timeline.fold_slots
      (fun rows -> function
         | Timeline.Top_level e -> e :: rows
         | _ -> rows)
      []
      state
    |> List.rev
  in
  let invariant label state =
    let rows = root_entries state in
    let ids =
      List.map
        (fun (e : Journal_graph_projection.timeline_entry) -> Journal_model.id e.block)
        rows
    in
    require
      (List.length ids = List.length (List.sort_uniq String.compare ids))
      "%s published duplicate root UUIDs"
      label;
    List.iter
      (fun (e : Journal_graph_projection.timeline_entry) ->
         require
           (Journal_model.parent_id e.block = None)
           "%s published a child as a root"
           label;
         require
           (Journal_model.page_id e.block = id "page" (Journal_model.journal_day e.block))
           "%s published inconsistent page/date ownership"
           label)
      rows;
    let order
          (a : Journal_graph_projection.timeline_entry)
          (b : Journal_graph_projection.timeline_entry)
      =
      let da = Journal_model.journal_day a.Journal_graph_projection.block
      and db = Journal_model.journal_day b.Journal_graph_projection.block in
      match Int.compare db da with
      | 0 ->
        compare
          (Journal_model.sibling_order a.block, Journal_model.id a.block)
          (Journal_model.sibling_order b.block, Journal_model.id b.block)
      | n -> n
    in
    require (rows = List.sort order rows) "%s broke chronological/sibling grouping" label
  in
  let expect label state values =
    invariant label state;
    require
      (List.sort
         String.compare
         (List.map
            (fun (e : Journal_graph_projection.timeline_entry) ->
               Journal_model.id e.block)
            (root_entries state))
       = List.sort String.compare (List.map Journal_model.id values))
      "%s lost or duplicated roots"
      label
  in
  let failures = ref [] in
  let check name f =
    try f () with
    | Failure m -> failures := (name ^ ": " ^ m) :: !failures
  in
  List.iter
    (fun order ->
       check (String.concat "/" order) (fun () ->
         let state = ref (initial ()) in
         let anchor_index =
           List.find_index
             (function
               | Timeline.Top_level e -> Journal_model.id e.block = Journal_model.id b
               | _ -> false)
             (retained_slots !state)
           |> Option.get
         in
         state
         := Timeline.observe_visible_range
              !state
              ~first_index:anchor_index
              ~last_exclusive:(anchor_index + 1);
         let anchor = prefix_anchor !state in
         List.iter
           (fun action ->
              (state
               := match action with
                  | "point" -> Timeline.replace_block !state moved
                  | "source" ->
                    Timeline.replace_timeline_entry_page
                      !state
                      ~page:(page source "Past")
                      (timeline_page [ b ])
                  | "target" ->
                    Timeline.replace_timeline_entry_page
                      !state
                      ~page:(page target "Future")
                      (timeline_page [ moved; f1; f2 ])
                  | _ -> assert false);
              invariant action !state;
              require
                (prefix_anchor !state = anchor)
                "%s lost surviving UUID anchor"
                action)
           order;
         expect "move converged" !state [ moved; f1; f2; t; b ];
         let edited =
           block
             ~day:source
             ~order:"b"
             ~source:"Normal P002 edit"
             ~revision:"edited"
             21002
         in
         state := Timeline.replace_block !state edited;
         state
         := Timeline.replace_timeline_entry_page
              !state
              ~page:(page source "Past")
              (timeline_page [ edited ]);
         expect "edit after move" !state [ moved; f1; f2; t; edited ];
         let removed = Timeline.remove_block !state ~block_id:(Journal_model.id edited) in
         require
           (not (List.mem ("day:" ^ string_of_int source) (slot_keys removed)))
           "source count retained an empty heading"))
    [ [ "point"; "source"; "target" ]
    ; [ "point"; "target"; "source" ]
    ; [ "source"; "point"; "target" ]
    ; [ "source"; "target"; "point" ]
    ; [ "target"; "point"; "source" ]
    ; [ "target"; "source"; "point" ]
    ];
  check "root becomes a child" (fun () ->
    let child = block ~day:target ~parent_id:(Journal_model.id f1) ~order:"c" 21001 in
    let state = Timeline.replace_block (initial ()) child in
    expect "moved child" state [ f1; f2; t; b ]);
  check "same-day reorder" (fun () ->
    let reordered = block ~day:source ~order:"z" 21001 in
    expect
      "same-day order"
      (Timeline.replace_block (initial ()) reordered)
      [ f1; f2; t; b; reordered ]);
  check "unrequested target range" (fun () ->
    let today_roots =
      List.init 29 (fun i ->
        block ~day:today ~order:(Printf.sprintf "%04d" i) (26000 + i))
    in
    let visible_target = block ~day:target ~order:"0000" 24000
    and unread_target = block ~day:target ~order:"0001" 24001 in
    let cursor =
      Journal_graph_projection.{ before_day = Some target; skipped_day = Some today; after_page = None }
    in
    let initial_feed =
      { (feed
           [ day_feed today "Today" today_roots
           ; day_feed ~more:true target "Future" [ visible_target ]
           ])
        with
        continuation = Some cursor
      ; prioritized_day = Some today
      }
    in
    let state =
      Timeline.empty ~today
      |> begin_and_apply_feed ~generation:1L ~before_day:None initial_feed
    in
    let size = Timeline.retained_slot_count state in
    let state =
      Timeline.observe_visible_range state ~first_index:(size - 2) ~last_exclusive:size
    in
    let request = Timeline.next_request state |> Option.get in
    require
      (request = Timeline.Feed { cursor = Some cursor })
      "Today footer did not select the retained date continuation";
    let state =
      Timeline.begin_request state ~generation:2L request
      |> fun state ->
      Timeline.apply_feed state ~generation:2L (feed [ day_feed source "Past" [ a; b ] ])
    in
    let beyond = block ~day:target ~order:"9999" 21001 in
    let state = Timeline.replace_block state beyond in
    expect "outside loaded target prefix" state (visible_target :: b :: today_roots);
    let state = Timeline.observe_visible_range state ~first_index:0 ~last_exclusive:4 in
    let request = Timeline.next_request state |> Option.get in
    require
      (match request with
       | Timeline.Day { day; _ } -> day = target
       | _ -> false)
      "Future cursor became unreachable";
    let state =
      Timeline.begin_request state ~generation:3L request
      |> fun state ->
      Timeline.apply_timeline_entry_page
        state
        ~generation:3L
        (timeline_page [ unread_target; beyond ])
    in
    expect
      "target continuation reaches moved root"
      state
      ([ visible_target; unread_target; beyond; b ] @ today_roots));
  check "source partial prefix and counts" (fun () ->
    let source_roots =
      List.init 31 (fun i ->
        block ~day:source ~order:(Printf.sprintf "%04d" i) (25000 + i))
    in
    let moved = block ~day:target ~order:"-1" 25027 in
    let state =
      Timeline.empty ~today
      |> begin_and_apply_feed
           ~generation:1L
           ~before_day:None
           (feed
              [ day_feed today "Today" [ t ]
              ; day_feed target "Future" [ f1 ]
              ; day_feed ~more:true source "Past" (List.take 28 source_roots)
              ])
    in
    let after =
      continuation_of_entries ~more:true (List.map entry (List.take 28 source_roots))
    in
    let state =
      Timeline.replace_timeline_entry_page
        state
        ~page:(page target "Future")
        (timeline_page [ moved; f1 ])
    in
    invariant "target before partial source" state;
    require
      (List.exists
         (function
           | Timeline.Day_continuation c -> c.day = source && c.after = after
           | _ -> false)
         (retained_slots state))
      "move removed unread source continuation";
    let current =
      List.filter
        (fun root -> Journal_model.id root <> Journal_model.id moved)
        source_roots
    in
    let selected = List.take 28 current in
    let continuation = continuation_of_entries ~more:true (List.map entry selected) in
    let state =
      Timeline.replace_timeline_entry_page
        state
        ~page:(page source "Past")
        (timeline_page ~continuation selected)
    in
    let state =
      Timeline.begin_request
        state
        ~generation:2L
        (Day { day = source; page_id = (id "page" source); after = continuation })
      |> fun state ->
      Timeline.apply_timeline_entry_page
        state
        ~generation:2L
        (timeline_page (List.drop 28 current))
    in
    expect "source continuation exact set" state (moved :: f1 :: t :: current);
    let state =
      List.fold_left
        (fun state root -> Timeline.remove_block state ~block_id:(Journal_model.id root))
        state
        current
    in
    expect "source removal count" state [ moved; f1; t ];
    require
      (not (List.mem ("day:" ^ string_of_int source) (slot_keys state)))
      "moved source prefix corrupted date count");
  if !failures <> [] then fail "%s" (String.concat "\n" (List.rev !failures))
;;

let test_child_preview_point_updates () =
  let module Graph = Logseq_db_types.Graph_types in
  let module Projection = Journal_graph_projection in
  let uuid value = Graph.Uuid.of_string value |> Result.get_ok in
  let owner day =
    Projection.
      { id =
          Printf.sprintf
            "00000001-%04d-%04d-0000-000000000000"
            (day / 10000)
            (day mod 10000)
      ; day
      ; title = string_of_int day
      }
  in
  let raw ?parent ?asset day index order title : Graph.block =
    let page = uuid (owner day).id in
    { uuid = uuid (id "block" index)
    ; page
    ; parent = Option.value parent ~default:page
    ; title
    ; order
    ; created_at_ms = Journal_time.instant_unix_ms (creation_time ~day ())
    ; updated_at_ms = Journal_time.instant_unix_ms (creation_time ~day ())
    ; refs = []
    ; tags = []
    ; properties =
        Option.fold
          ~none:[]
          ~some:(fun value ->
            [ Graph.
                { ident = "logseq.property.asset/type"
                ; uuid = uuid (id "property" 1)
                ; title = "Asset type"
                ; schema =
                    { property_type = String
                    ; cardinality = One
                    ; hidden = false
                    ; public = false
                    }
                ; values = [ String_value value ]
                ; values_truncated = false
                }
            ])
          asset
    ; reactions = []
    ; bot_authored = false
    }
  in
  let time_context = Projection.{ localtime = Unix.gmtime } in
  let project day roots =
    let items =
      List.concat_map
        (fun ((root : Graph.block), children) ->
           Projection.{ block = root; revision = "root-1"; depth = 0 }
           :: List.map
                (fun child ->
                   Projection.{ block = child; revision = "child-1"; depth = 1 })
                children)
        roots
    in
    Projection.timeline_entry_page
      ~page:(owner day)
      ~time_context
      Graph.{ items; continuation = None }
    |> Result.get_ok
  in
  let point day child =
    Projection.block
      ~page:(owner day)
      ~time_context
      ~revision:"child-2"
      ~child_count:0
      child
    |> Result.get_ok
  in
  let root = raw 20260808 31000 "a" "Parent" in
  let other = raw 20260808 32000 "b" "Other parent" in
  let children =
    List.init 4 (fun n ->
      raw
        ~parent:root.uuid
        ?asset:(if n = 1 then Some "png" else None)
        20260808
        (31100 + n)
        (string_of_int n)
        (Printf.sprintf "Child %d" n))
  in
  let c1 = List.nth children 0
  and c2 = List.nth children 1
  and c4 = List.nth children 3 in
  let initial () =
    Timeline.empty ~today:20260809
    |> begin_and_apply_feed
         ~generation:1L
         ~before_day:None
         (feed
            [ day_feed_entries
                20260808
                "Older"
                (project 20260808 [ root, children; other, [] ]).entries
            ])
  in
  let get state (root : Graph.block) =
    Timeline.fold_slots
      (fun result -> function
         | Timeline.Top_level e
           when Journal_model.id e.block = Graph.Uuid.to_string root.Graph.uuid -> Some e
         | _ -> result)
      None
      state
    |> Option.get
  in
  let expect state root (child : Graph.block) source asset =
    let values = (get state root).child_summaries in
    let summary =
      List.find
        (fun (c : Projection.child_summary) ->
           c.block_id = Graph.Uuid.to_string child.Graph.uuid)
        values
    in
    require (summary.source = source) "child preview retained stale source";
    require (summary.asset_file_type = asset) "child preview retained stale asset type";
    require (List.length values <= 3) "point update exceeded the three-child preview"
  in
  let same_layout before after =
    require_equal_string_list
      (slot_keys after)
      (slot_keys before)
      "child changed root/order/continuation keys";
    let root_values state =
      Timeline.fold_slots
        (fun values -> function
           | Timeline.Top_level e ->
             let b = e.block in
             ( Journal_model.id b
             , Journal_model.source b
             , Journal_model.child_count b
             , Journal_model.sibling_order b
             , Journal_model.page_id b )
             :: values
           | _ -> values)
        []
        state
    in
    require
      (root_values before = root_values after)
      "child changed root content or counts";
    require
      (Timeline.retained_slot_count before = Timeline.retained_slot_count after)
      "child consumed a root slot";
    let anchor state =
      Timeline.retained_slot state (Timeline.first_visible_index state)
      |> Option.map Timeline.slot_key
    in
    require (anchor before = anchor after) "child update moved the scroll anchor";
    let clear state =
      List.fold_left
        (fun state (id, _, _, _, _) -> Timeline.remove_block state ~block_id:id)
        state
        (root_values state)
      |> slot_keys
    in
    require (clear before = clear after) "child update changed retained day counts"
  in
  let failures = ref [] in
  let check name f =
    try
      f ();
      Printf.printf "child preview: PASS %s\n%!" name
    with
    | exn ->
      Printf.printf "child preview: FAIL %s\n%!" name;
      failures := (name ^ ": " ^ Printexc.to_string exn) :: !failures
  in
  check "visible title" (fun () ->
    let before =
      initial () |> Timeline.observe_visible_range ~first_index:1 ~last_exclusive:3
    in
    let changed = { c1 with title = "Child edited" } in
    let after = Timeline.replace_block before (point 20260808 changed) in
    expect after root c1 changed.title None;
    same_layout before after;
    require
      (not (Timeline.equal_presentation before after))
      "changed preview did not invalidate presentation");
  List.iter
    (fun asset ->
       check
         (if asset = None then "asset cleared" else "asset type changed")
         (fun () ->
            let before = initial () in
            let changed = raw ~parent:root.uuid ?asset 20260808 31101 "1" c2.title in
            let after = Timeline.replace_block before (point 20260808 changed) in
            expect after root c2 c2.title asset;
            same_layout before after))
    [ Some "pdf"; None ];
  check "retained same-day suffix after thirty roots" (fun () ->
    let prefix =
      List.init 30 (fun n ->
        raw 20260808 (33000 + n) (Printf.sprintf "%04d" n) "Prefix", [])
    in
    let suffix = { root with order = "9999" } in
    let entries = (project 20260808 prefix).entries in
    let cursor = continuation_of_entries ~more:true entries in
    let before =
      Timeline.empty ~today:20260809
      |> begin_and_apply_feed
           ~generation:1L
           ~before_day:None
           (feed [ day_feed_entries ~more:true 20260808 "Older" entries ])
      |> fun state ->
      Timeline.begin_request state ~generation:2L (Day { day = 20260808; page_id = (id "page" 20260808); after = cursor })
      |> fun state ->
      Timeline.apply_timeline_entry_page
        state
        ~generation:2L
        (project 20260808 [ suffix, children ])
      |> Timeline.observe_visible_range ~first_index:0 ~last_exclusive:4
    in
    let after =
      Timeline.replace_block before (point 20260808 { c1 with title = "Suffix edited" })
    in
    expect after suffix c1 "Suffix edited" None;
    same_layout before after);
  check "retained older day after thirty Today roots" (fun () ->
    let today =
      List.init 30 (fun n ->
        raw 20260809 (34000 + n) (Printf.sprintf "%04d" n) "Today", [])
    in
    let before =
      Timeline.empty ~today:20260809
      |> begin_and_apply_feed
           ~generation:1L
           ~before_day:None
           (feed
              ~more:true
              [ day_feed_entries 20260809 "Today" (project 20260809 today).entries ])
      |> begin_and_apply_feed
           ~generation:2L
           ~before_day:(Some 20260809)
           (feed
              [ day_feed_entries
                  20260808
                  "Older"
                  (project 20260808 [ root, children ]).entries
              ])
    in
    let after =
      Timeline.replace_block before (point 20260808 { c1 with title = "Older edited" })
    in
    expect after root c1 "Older edited" None;
    same_layout before after);
  check "repeat child edit then parent point" (fun () ->
    let before = initial () in
    let after =
      Timeline.replace_block before (point 20260808 { c1 with title = "First edit" })
      |> fun state ->
      Timeline.replace_block state (point 20260808 { c1 with title = "Second edit" })
    in
    expect after root c1 "Second edit" None;
    same_layout before after;
    let parent =
      Projection.block
        ~page:(owner 20260808)
        ~time_context
        ~revision:"root-2"
        ~child_count:4
        { root with title = "Parent edited" }
      |> Result.get_ok
    in
    let after = Timeline.replace_block after parent in
    expect after root c1 "Second edit" None;
    require
      (Journal_model.source (get after root).block = "Parent edited")
      "parent point stopped updating root");
  check "hidden parent restored with current preview" (fun () ->
    let model title =
      Projection.block
        ~page:(owner 20260808)
        ~time_context
        ~revision:"root-2"
        ~child_count:4
        { root with title }
      |> Result.get_ok
    in
    let before =
      initial ()
      |> fun state ->
      Timeline.remove_block state ~block_id:(Graph.Uuid.to_string other.uuid)
      |> fun state -> Timeline.replace_block state (model "")
    in
    let changed =
      Timeline.replace_block
        before
        (point 20260808 { c1 with title = "Hidden child edit" })
    in
    same_layout before changed;
    let restored = Timeline.replace_block changed (model root.title) in
    expect restored root c1 "Hidden child edit" None);
  check "fourth child does not enter preview" (fun () ->
    let before = initial () in
    let after =
      Timeline.replace_block before (point 20260808 { c4 with title = "Fourth edited" })
    in
    require
      ((get before root).child_summaries = (get after root).child_summaries)
      "fourth child replaced preview selection";
    require
      (Timeline.equal_presentation before after)
      "non-preview child invalidated visible content";
    same_layout before after);
  check "point moved to another parent cannot rewrite old preview" (fun () ->
    let before = initial () in
    let moved = { c1 with parent = other.uuid; title = "Moved child" } in
    let after = Timeline.replace_block before (point 20260808 moved) in
    require
      ((get before root).child_summaries = (get after root).child_summaries)
      "moved point used the old parent";
    require ((get after other).child_summaries = []) "point guessed a new child selection";
    same_layout before after);
  check "child of moved parent cannot rewrite old page preview" (fun () ->
    let before = initial () in
    let moved = { c1 with page = uuid (owner 20260809).id; title = "New page child" } in
    let after = Timeline.replace_block before (point 20260809 moved) in
    require
      ((get before root).child_summaries = (get after root).child_summaries)
      "child point mixed new page with old parent entry";
    same_layout before after);
  check "authoritative deletion refills bounded preview" (fun () ->
    let before = initial () in
    let children =
      List.filter
        (fun (c : Graph.block) -> not (Graph.Uuid.equal c.uuid c1.uuid))
        children
    in
    let after =
      Timeline.replace_timeline_entry_page
        before
        ~page:(owner 20260808)
        (project 20260808 [ root, children; other, [] ])
    in
    let ids =
      List.map
        (fun (c : Projection.child_summary) -> c.block_id)
        (get after root).child_summaries
    in
    require
      (ids = List.map (fun (c : Graph.block) -> Graph.Uuid.to_string c.uuid) children)
      "normal delete reconciliation did not refill from fourth child";
    require (List.length ids = 3) "delete reconciliation exceeded preview budget");
  check "authoritative movement replaces preview ownership" (fun () ->
    let before = initial () in
    let moved = { c1 with parent = other.uuid; title = "Moved child" } in
    let children =
      List.filter
        (fun (c : Graph.block) -> not (Graph.Uuid.equal c.uuid c1.uuid))
        children
    in
    let after =
      Timeline.replace_timeline_entry_page
        before
        ~page:(owner 20260808)
        (project 20260808 [ root, children; other, [ moved ] ])
    in
    require
      (not
         (List.exists
            (fun (c : Projection.child_summary) ->
               c.block_id = Graph.Uuid.to_string c1.uuid)
            (get after root).child_summaries))
      "old parent retained moved preview";
    expect after other moved moved.title None;
    require (slot_keys before = slot_keys after) "child movement changed root keys");
  if !failures <> [] then fail "%s" (String.concat "\n" (List.rev !failures))
;;

let test_tied_today_refresh_and_owner_routing () =
  let today = 20260809
  and older = 20260808 in
  let p1 = tied_page 1 today "Today A"
  and p2 = tied_page 2 today "Today B"
  and p3 = tied_page 3 today "Today C"
  and p4 = tied_page 4 older "Yesterday" in
  let mk (page : Journal_graph_projection.page) index order source =
    block ~day:page.day ~page_id:page.id ~order ~source index
  in
  let b1 = mk p1 40001 "0001" "A1"
  and b2 = mk p2 40002 "0001" "B1"
  and b3 = mk p3 40003 "0001" "C1"
  and b4 = mk p4 40004 "0001" "Older" in
  let full =
    { (feed [ tied_day_feed p4 [ b4 ] ]) with
      days = [ tied_day_feed p1 [ b1 ]; tied_day_feed p2 [ b2 ]; tied_day_feed p3 [ b3 ]; tied_day_feed p4 [ b4 ] ]
    ; prioritized_day = Some today
    ; continuation = None
    }
  in
  let loaded =
    Timeline.empty ~today
    |> begin_and_apply_feed ~generation:1L ~before_day:None full
  in
  let expected_ids = List.map Journal_model.id [ b1; b2; b3; b4 ] in
  require (prefix_root_ids loaded = expected_ids) "initial tied Today feed lost roots";
  let refreshed =
    loaded |> observe_all_slots
    |> fun state -> Timeline.begin_request state ~generation:2L (Timeline.Feed { cursor = None })
    |> fun state -> Timeline.refresh_feed state ~generation:2L ~complete:true full
  in
  require
    (List.sort String.compare (prefix_root_ids refreshed) = List.sort String.compare expected_ids)
    "priority refresh dropped tied Today page roots";
  let headings =
    List.filter (function Timeline.Day_heading page -> page.day = older | _ -> false)
      (retained_slots refreshed)
  in
  require (List.length headings = 1) "priority refresh duplicated an older heading";
  let partial =
    { (feed [ tied_day_feed p1 [ b1 ]; tied_day_feed p2 [ b2 ]; tied_day_feed p3 [ b3 ] ]) with
      days = [ tied_day_feed p1 [ b1 ]; tied_day_feed p2 [ b2 ]; tied_day_feed p3 [ b3 ] ]
    ; prioritized_day = Some today
    ; continuation =
        Some
          { Journal_graph_projection.before_day = Some older
          ; skipped_day = None
          ; after_page = None
          }
    }
  in
  let staged =
    loaded |> observe_all_slots
    |> fun state -> Timeline.begin_request state ~generation:3L (Timeline.Feed { cursor = None })
    |> fun state ->
    Timeline.refresh_feed state ~generation:3L ~complete:false partial
  in
  require
    (List.sort String.compare (prefix_root_ids staged) = List.sort String.compare expected_ids)
    "partial priority refresh dropped tied Today page roots";
  require
    (List.exists
       (function Timeline.Feed_continuation _ -> true | _ -> false)
       (retained_slots staged))
    "partial priority refresh dropped the feed continuation";
  let partial_more =
    { (feed []) with
      days =
        [ { page = p1
          ; entries = [ entry b1 ]
          ; has_more_entries = true
          ; continuation =
              continuation_of_entries ~more:true [ entry b1 ]
          }
        ]
    ; prioritized_day = Some today
    ; continuation = None
    }
  in
  let staged_more =
    loaded |> observe_all_slots
    |> fun state -> Timeline.begin_request state ~generation:4L (Timeline.Feed { cursor = None })
    |> fun state ->
    Timeline.refresh_feed state ~generation:4L ~complete:false partial_more
  in
  require
    (List.sort String.compare (prefix_root_ids staged_more)
     = List.sort String.compare expected_ids)
    "tied Today refresh with a continuation dropped sibling or older roots";
  let staged_more_day =
    day_continuations staged_more
  in
  require
    (List.length staged_more_day = 1 && fst (List.hd staged_more_day) = p1.id)
    "tied Today refresh lost or misowned its continuation";
  let day = older in
  let q1 = tied_page 11 day "Yesterday A"
  and q2 = tied_page 12 day "Yesterday B"
  and q3 = tied_page 13 day "Yesterday C" in
  let c1 = mk q1 40101 "0001" "Y-A1"
  and c2 = mk q1 40102 "0002" "Y-A2"
  and c3 = mk q1 40103 "0003" "Y-A3"
  and c4 = mk q2 40201 "0001" "Y-B1"
  and c5 = mk q2 40202 "0002" "Y-B2"
  and c6 = mk q3 40301 "0001" "Y-C1" in
  let feed1 =
    { (feed []) with
      days =
        [ { page = q1
          ; entries = [ entry c1; entry c2 ]
          ; has_more_entries = true
          ; continuation =
              continuation_of_entries ~more:true [ entry c1; entry c2 ]
          }
        ]
    ; continuation =
        Some
          { Journal_graph_projection.before_day = Some day
          ; skipped_day = None
          ; after_page = Some q1.id
          }
    }
  in
  let feed2 =
    { (feed []) with
      days =
        [ { page = q2
          ; entries = [ entry c4; entry c5 ]
          ; has_more_entries = false
          ; continuation = None
          }
        ]
    ; continuation = None
    }
  in
  let s1 =
    Timeline.empty ~today
    |> begin_and_apply_feed ~generation:1L ~before_day:None feed1
  in
  let q1_id, q1_after =
    List.find_map
      (function Timeline.Day_continuation value -> Some (value.page_id, value.after) | _ -> None)
      (retained_slots s1)
    |> Option.get
  in
  require (q1_id = q1.id) "day continuation lost its owning page";
  let next = Timeline.next_request (observe_all_slots s1) |> Option.get in
  require
    (next = Timeline.Day { day; page_id = q1.id; after = q1_after })
    "tied day routing did not target page one";
  let s2 =
    s1
    |> fun state -> Timeline.begin_request state ~generation:2L
         (Timeline.Feed { cursor = feed1.continuation })
    |> fun state -> Timeline.apply_feed state ~generation:2L feed2
  in
  let ids state =
    List.filter_map
      (function Timeline.Top_level value -> Some (Journal_model.id value.block) | _ -> None)
      (retained_slots state)
  in
  require
    (ids s2
     = List.map Journal_model.id [ c1; c2; c4; c5 ])
    "sibling page merge lost page order or entries";
  let s2_continuations = day_continuations s2 in
  require
    (s2_continuations = [ q1.id, q1_after ])
    "sibling page merge dropped or moved page-one continuation";
  let keys = slot_keys s2 in
  require
    (List.length keys = List.length (List.sort_uniq String.compare keys))
    "same-day continuation slot keys collided";
  ignore (Timeline.retired ~before:s1 ~after:s2);
  let s2_next = Timeline.next_request (observe_all_slots s2) |> Option.get in
  require
    (s2_next = Timeline.Day { day; page_id = q1.id; after = q1_after })
    "sibling merge routed demand to the wrong page";
  let p1_completion =
    { (feed []) with
      days =
        [ { page = q1
          ; entries = [ entry c3 ]
          ; has_more_entries = false
          ; continuation = None
          }
        ]
    ; continuation = None
    }
  in
  let s3 =
    s2
    |> fun state -> Timeline.begin_request state ~generation:3L s2_next
    |> fun state -> Timeline.apply_feed state ~generation:3L p1_completion
  in
  require
    (ids s3
     = List.map Journal_model.id [ c1; c2; c3; c4; c5 ])
    "page-one continuation append corrupted page order or sibling roots";
  require
    (day_continuations s3 = [])
    "completed page-one continuation was not retired";
  let issued = ref 0 in
  let check name run =
    incr issued;
    try run () with Failure message -> fail "%s: %s" name message
  in
  check "both incomplete tied continuations" (fun () ->
    let feed2_more =
      { feed2 with
        days =
          [ { page = q2
            ; entries = [ entry c4; entry c5 ]
            ; has_more_entries = true
            ; continuation =
                continuation_of_entries ~more:true [ entry c4; entry c5 ]
            }
          ]
      ; continuation =
          Some
            { Journal_graph_projection.before_day = Some day
            ; skipped_day = None
            ; after_page = Some q2.id
            }
      }
    in
    let both =
      s1
      |> fun state -> Timeline.begin_request state ~generation:2L
           (Timeline.Feed { cursor = feed1.continuation })
      |> fun state -> Timeline.apply_feed state ~generation:2L feed2_more
    in
    let continuations = day_continuations both in
    require
      (List.length continuations = 2)
      "two incomplete tied pages did not keep two continuations";
    require
      (List.length (List.sort_uniq String.compare (slot_keys both))
       = List.length (slot_keys both))
      "two incomplete tied pages reused one slot key";
    require
      (List.map fst continuations = [ q1.id; q2.id ])
      "two incomplete tied pages lost page order";
    let first_request = Timeline.next_request (observe_all_slots both) |> Option.get in
    require
      (match first_request with
       | Timeline.Day value -> value.page_id = q1.id
       | _ -> false)
      "tied visible demand did not start with page one";
    let after_p2 =
      both
      |> fun state -> Timeline.begin_request state ~generation:3L
           (Timeline.Day
              { day
              ; page_id = q2.id
              ; after = snd (List.nth continuations 1)
              })
      |> fun state ->
      Timeline.apply_feed state ~generation:3L
        { (feed []) with
          days =
            [ { page = q2
              ; entries = [ entry c6 ]
              ; has_more_entries = false
              ; continuation = None
              }
            ]
        ; continuation = None
        }
    in
    require
      (List.mem (Journal_model.id c6) (ids after_p2))
      "page-two continuation did not append to its owner";
    let left = List.map fst (day_continuations after_p2) in
    require (left = [ q1.id ]) "draining page two disturbed page-one continuation";
    let all =
      after_p2
      |> fun state -> Timeline.begin_request state ~generation:4L
           (Timeline.Day { day; page_id = q1.id; after = q1_after })
      |> fun state -> Timeline.apply_feed state ~generation:4L p1_completion
    in
    require
      (List.sort String.compare (ids all)
       = List.sort String.compare (List.map Journal_model.id [ c1; c2; c3; c4; c5; c6 ]))
      "draining both tied continuations lost or duplicated roots"
  );
  check "tied day stale failure and retry resume page one" (fun () ->
    let feed2_more =
      { feed2 with
        days =
          [ { page = q2
            ; entries = [ entry c4; entry c5 ]
            ; has_more_entries = true
            ; continuation =
                continuation_of_entries ~more:true [ entry c4; entry c5 ]
            }
          ]
      ; continuation =
          Some
            { Journal_graph_projection.before_day = Some day
            ; skipped_day = None
            ; after_page = Some q2.id
            }
      }
    in
    let both =
      s1
      |> fun state -> Timeline.begin_request state ~generation:2L
           (Timeline.Feed { cursor = feed1.continuation })
      |> fun state -> Timeline.apply_feed state ~generation:2L feed2_more
    in
    let request = Timeline.next_request (observe_all_slots both) |> Option.get in
    let pending =
      Timeline.begin_request both ~generation:3L request
    in
    let recovering =
      Timeline.fail_day_request pending ~generation:3L ~day ~stale_cursor:true
        ~message:"stale"
    in
    require
      (Timeline.next_request recovering
       = Some (Timeline.Day { day; page_id = q1.id; after = None }))
      "stale tied day failure did not restart page one";
    let terminal =
      Timeline.fail_day_request pending ~generation:3L ~day ~stale_cursor:false
        ~message:"terminal"
    in
    require
      (Timeline.day_error terminal ~day = Some "terminal")
      "tied day failure lost day presentation error";
    require
      (Timeline.next_request (observe_all_slots terminal)
       = Some
           (Timeline.Day
              { day
              ; page_id = q2.id
              ; after = snd (List.nth (day_continuations terminal) 1)
              }))
      "terminal page-one failure blocked sibling page demand";
    let retried = Timeline.retry_day terminal ~day in
    require
      (Timeline.next_request retried
       = Some (Timeline.Day { day; page_id = q1.id; after = None }))
      "retry resumed the wrong tied page";
    let completed =
      retried
      |> fun state -> Timeline.begin_request state ~generation:4L
           (Timeline.Day { day; page_id = q1.id; after = None })
      |> fun state -> Timeline.apply_feed state ~generation:4L p1_completion
    in
    require
      (List.mem (Journal_model.id c3) (ids completed)
       && List.mem (Journal_model.id c4) (ids completed))
      "tied recovery append lost page or sibling roots";
    ignore (Timeline.retired ~before:pending ~after:completed)
  );
  require (!issued = 2) "tied timeline checks did not run"
;;

let test_priority_refresh_preserves_uncovered_today_and_deletes_authoritatively () =
  let today = 20260809
  and older = 20260808 in
  let p1 = tied_page 1 today "Today A"
  and p2 = tied_page 2 today "Today B"
  and p3 = tied_page 3 today "Today C"
  and p4 = tied_page 4 older "Yesterday" in
  let mk (page : Journal_graph_projection.page) index order source =
    block ~day:page.day ~page_id:page.id ~order ~source index
  in
  let r1 = mk p1 45001 "0001" "A1"
  and r2 = mk p2 45002 "0001" "B1"
  and r3 = mk p3 45003 "0001" "C1"
  and r4 = mk p4 45004 "0001" "Older" in
  let make_feed ?(continuation = None) ?(prioritized_day = None) days =
    { (feed days) with continuation; prioritized_day }
  in
  let cursor_after (page : Journal_graph_projection.page) =
    { Journal_graph_projection.before_day = None
    ; skipped_day = Some today
    ; after_page = Some page.id
    }
  in
  let refresh state generation complete value =
    state |> observe_all_slots
    |> fun state ->
    Timeline.begin_request state ~generation (Timeline.Feed { cursor = None })
    |> fun state -> Timeline.refresh_feed state ~generation ~complete value
  in
  let require_unique label state =
    let keys = slot_keys state in
    require
      (List.length keys = List.length (List.sort_uniq String.compare keys))
      "%s duplicated a slot key" label
  in
  let require_older_heading label state =
    let headings =
      List.filter
        (function Timeline.Day_heading page -> page.day = older | _ -> false)
        (retained_slots state)
      |> List.length
    in
    require (headings = 1) "%s duplicated or lost the older heading" label
  in
  let feed_continuation state =
    List.find_map
      (function
        | Timeline.Feed_continuation { cursor } -> Some cursor
        | _ -> None)
      (retained_slots state)
  in
  let full_days = [ tied_day_feed p1 [ r1 ]; tied_day_feed p2 [ r2 ]; tied_day_feed p3 [ r3 ]; tied_day_feed p4 [ r4 ] ] in
  let loaded =
    Timeline.empty ~today
    |> begin_and_apply_feed ~generation:1L ~before_day:None
         (make_feed ~prioritized_day:(Some today) full_days)
  in
  let expected_all = List.map Journal_model.id [ r1; r2; r3; r4 ] in
  let check_partial () =
    let c1 = cursor_after p1 in
    let staged =
      refresh loaded 2L false
        (make_feed ~continuation:(Some c1) ~prioritized_day:(Some today)
           [ tied_day_feed p1 [ r1 ] ])
    in
    require
      (prefix_root_ids staged = expected_all)
      "partial priority refresh dropped retained tied Today pages";
    require_unique "partial priority refresh" staged;
    require_older_heading "partial priority refresh" staged;
    require
      (feed_continuation staged = Some c1)
      "partial priority refresh lost the producer continuation";
    require
      (Timeline.next_request (observe_all_slots staged)
       = Some (Timeline.Feed { cursor = Some c1 }))
      "partial priority refresh did not retain feed demand"
  and check_truncated_and_drain () =
    let c2 = cursor_after p2 in
    let truncated =
      refresh loaded 3L true
        (make_feed ~continuation:(Some c2) ~prioritized_day:(Some today)
           [ tied_day_feed p1 [ r1 ]; tied_day_feed p2 [ r2 ] ])
    in
    require
      (prefix_root_ids truncated = expected_all)
      "truncated complete priority refresh dropped a tied Today suffix";
    require_unique "truncated priority refresh" truncated;
    require_older_heading "truncated priority refresh" truncated;
    require
      (feed_continuation truncated = Some c2)
      "truncated priority refresh lost the producer continuation";
    require
      (Timeline.next_request (observe_all_slots truncated)
       = Some (Timeline.Feed { cursor = Some c2 }))
      "truncated priority refresh did not retain feed demand";
    let continuation_feed =
      make_feed ~prioritized_day:(Some today) [ tied_day_feed p3 [ r3 ]; tied_day_feed p4 [ r4 ] ]
    in
    let drained =
      truncated
      |> fun state ->
      Timeline.begin_request state ~generation:4L
        (Timeline.Feed { cursor = Some c2 })
      |> fun state ->
      Timeline.apply_feed state ~generation:4L continuation_feed
    in
    require
      (prefix_root_ids drained = expected_all)
      "eventual continuation drain lost or reordered roots";
    require_unique "eventual continuation drain" drained;
    require_older_heading "eventual continuation drain" drained;
    require
      (feed_continuation drained = None)
      "eventual continuation drain retained the feed slot";
    require
      (Timeline.next_request (observe_all_slots drained) = None)
      "eventual continuation drain left demand";
    ignore (Timeline.retired ~before:truncated ~after:drained)
  and check_authoritative_deletion () =
    let deleted =
      refresh loaded 5L true
        (make_feed ~prioritized_day:(Some today)
           [ tied_day_feed p1 [ r1 ]; tied_day_feed p3 [ r3 ]; tied_day_feed p4 [ r4 ] ])
    in
    require
      (prefix_root_ids deleted = List.map Journal_model.id [ r1; r3; r4 ])
      "authoritative refresh retained a deleted Today page or root";
    require_unique "authoritative deletion" deleted;
    require_older_heading "authoritative deletion" deleted;
    require
      (feed_continuation deleted = None)
      "authoritative deletion retained a feed slot";
    require
      (Timeline.find_block deleted ~block_id:(Journal_model.id r2) = None)
      "authoritative deletion retained the deleted page root";
    ignore (Timeline.retired ~before:loaded ~after:deleted)
  and check_preserved_continuation_owner () =
    let older_cont = continuation_of_entries ~more:true [ entry r3 ] in
    let p3_more =
      { (tied_day_feed ~more:true p3 [ r3 ]) with continuation = older_cont }
    in
    let loaded_more =
      Timeline.empty ~today
      |> begin_and_apply_feed ~generation:1L ~before_day:None
           (make_feed ~prioritized_day:(Some today)
              [ tied_day_feed p1 [ r1 ]; tied_day_feed p2 [ r2 ]; p3_more; tied_day_feed p4 [ r4 ] ])
    in
    let c2 = cursor_after p2 in
    let truncated =
      refresh loaded_more 2L true
        (make_feed ~continuation:(Some c2) ~prioritized_day:(Some today)
           [ tied_day_feed p1 [ r1 ]; tied_day_feed p2 [ r2 ] ])
    in
    require
      (prefix_root_ids truncated = expected_all)
      "truncated refresh dropped an incomplete sibling root";
    require
      (day_continuations truncated = [ p3.id, older_cont ])
      "truncated refresh lost continuation ownership or position";
    require
      (feed_continuation truncated = Some c2)
      "truncated refresh lost the trailing feed continuation";
    require_unique "truncated continuation ownership" truncated
  and check_repeated_truncated_first_packet () =
    let c1 = cursor_after p1 in
    let packet =
      make_feed ~continuation:(Some c1) ~prioritized_day:(Some today)
        [ tied_day_feed p1 [ r1 ] ]
    in
    let only_first =
      Timeline.empty ~today
      |> begin_and_apply_feed ~generation:1L ~before_day:None
           (make_feed ~prioritized_day:(Some today)
              [ tied_day_feed p1 [ r1 ]; tied_day_feed p4 [ r4 ] ])
    in
    let refreshed = refresh only_first 2L true packet in
    let check_state label state =
      require_unique label state;
      require
        (prefix_root_ids state = List.map Journal_model.id [ r1; r4 ])
        "%s lost roots" label;
      let continuations =
        List.filter_map
          (function
            | Timeline.Feed_continuation { cursor } -> Some cursor
            | _ -> None)
          (retained_slots state)
      in
      require
        (continuations = [ c1 ])
        "%s duplicated or lost the truncated packet continuation" label;
      require_older_heading label state
    in
    check_state "first truncated packet refresh" refreshed;
    check_state "repeated truncated packet refresh" (refresh refreshed 3L true packet)
  and check_truncated_root_vs_completed_page () =
    let page = tied_page 10 today "Today single" in
    let s1 = mk page 45101 "0001" "S1"
    and s2 = mk page 45102 "0002" "S2"
    and s3 = mk page 45103 "0003" "S3" in
    let old_after = continuation_of_entries ~more:true [ entry s3 ] in
    let loaded_single =
      Timeline.empty ~today
      |> begin_and_apply_feed ~generation:1L ~before_day:None
           (make_feed ~prioritized_day:(Some today)
              [ { (tied_day_feed ~more:true page [ s1; s2; s3 ]) with continuation = old_after }
              ; tied_day_feed p4 [ r4 ]
              ])
    in
    let truncated =
      refresh loaded_single 2L true
        (make_feed ~prioritized_day:(Some today)
           [ { (tied_day_feed ~more:true page [ s1 ]) with
               continuation = continuation_of_entries ~more:true [ entry s1 ]
             }
           ])
    in
    require
      (prefix_root_ids truncated
       = List.map Journal_model.id [ s1; s2; s3; r4 ])
      "truncated root refresh discarded retained same-page suffix";
    require
      (day_continuations truncated = [ page.id, old_after ])
      "truncated root refresh lost same-page continuation ownership";
    require_older_heading "truncated root refresh" truncated;
    let completed =
      refresh loaded_single 3L true
        (make_feed ~prioritized_day:(Some today)
           [ tied_day_feed page [ s1 ]; tied_day_feed p4 [ r4 ] ])
    in
    require
      (prefix_root_ids completed = List.map Journal_model.id [ s1; r4 ])
      "completed page refresh retained deleted same-page roots";
    require
      (day_continuations completed = [])
      "completed page refresh retained a stale day continuation";
    require_older_heading "completed page refresh" completed;
    require_unique "completed page refresh" completed
  in
  check_partial ();
  check_truncated_and_drain ();
  check_authoritative_deletion ();
  check_preserved_continuation_owner ();
  check_repeated_truncated_first_packet ();
  check_truncated_root_vs_completed_page ()
;;

let test_transition_contract () =
  let module Machine = Timeline.Test in
  let test =
    QCheck.Test.make
      ~name:"Timeline transition contract"
      ~count:150
      QCheck.nat_small
      (fun seed ->
         let rand = Random.State.make [| seed |] in
         let rec run remaining state =
           if remaining = 0
           then true
           else (
             let domain = Machine.arb_input_event state in
             let event = QCheck.Gen.generate1 ~rand domain.gen in
             if not (Machine.precond state event)
             then QCheck.Test.fail_reportf "Invalid generated event %s in %s"
                    (Machine.show_input_event event) (Machine.show state);
             let transition = Machine.step state event in
             if not (Machine.postcond state event transition)
             then QCheck.Test.fail_reportf "Invalid transition %s from %s to %s"
                    (Machine.show_input_event event) (Machine.show state) (Machine.show transition.next);
             run (remaining - 1) transition.next)
         in
         run 80 (Timeline.empty ~today:20260809))
  in
  QCheck.Test.check_exn ~rand:(Random.State.make [| 20260809 |]) test
;;

let () =
  test_priority_refresh_preserves_uncovered_today_and_deletes_authoritatively ();
  test_tied_today_refresh_and_owner_routing ();
  test_transition_contract ();
  test_child_preview_point_updates ();
  test_cross_page_ownership ();
  test_today_priority_projection_and_refresh ();
  test_prefix_identity_merge ();
  test_older_feed_failure_releases_request ();
  test_unified_batch_continues_across_days ();
  test_partial_day_parent_restore ();
  test_parent_only_cards_and_point_updates ();
  test_capture_converges_with_later_pagination ();
  test_jump_down_targets_last_block_then_previous_day ();
  test_jump_down_loads_incomplete_day_before_scrolling ();
  test_initial_feed_resumes_waiting_jump ();
  test_jump_down_after_first_capture_loads_absent_day ();
  test_jump_down_availability_reflects_empty_timeline ();
  test_capture_scroll_commands_are_explicit ();
  test_capture_scroll_terminal_ownership ();
  test_static_parent_never_requests_inline_children ();
  test_parent_insertion_preserves_all_loaded_rows ();
  test_hidden_day_restoration_orders_siblings ();
  test_empty_day_visibility_boundaries ();
  test_empty_day_mutations_and_delete ();
  test_empty_day_pagination_and_failure ();
  test_empty_day_retained_fragment_and_anchor ();
  test_persistent_point_updates_and_delete ();
  test_capture_identity_converges_with_reconciliation ();
  test_stale_day_rebuild_is_atomic_and_generation_owned ();
  test_repeated_staleness_stops_until_retry_and_does_not_block_feed ();
  test_terminal_day_failure_and_listener_supersession ();
  test_feed_refresh_supersedes_recovery_between_chunks ();
  test_recovery_advances_across_small_packets ();
  test_deep_recovery_has_no_fixed_total_budget ();
  test_recovery_rejects_nonadvancing_packets ();
  test_recovery_work_budget_and_empty_heading_context ();
  test_empty_days_remain_absent_after_history_paging ();
  test_page_replacement_invalidates_pending_continuation ();
  test_projection_order_today_suppression_and_continuations ();
  test_visible_range_demand_drains_in_order_without_another_event ();
  test_visible_range_demand_stops_on_stale_or_nonadvancing_page ();
  test_stale_generations_and_page_append ();
  test_authoritative_timeline_entry_replaces_summary_by_stable_parent_id ();
  test_ten_thousand_record_projection_preserves_loaded_history ();
  test_block_replacement ();
  test_sync_prefix_retains_history_and_anchor ();
  test_populated_feed_refresh_preserves_position ();
  test_initial_feed_refresh_supersedes_pending_pagination ();
  test_prepend_first_today_entry_before_older_days ();
  test_static_child_delete_is_ignored_and_parent_delete_repairs_heading ()
;;
