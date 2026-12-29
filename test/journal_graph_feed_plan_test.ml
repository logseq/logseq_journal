module Feed = Journal_graph_feed_plan
module Test = Feed.Test
module Worker = Feed.Worker
module Fixture = Worker_pure_read.For_worker

let reads transition =
  List.filter_map
    (function Feed.Read {operation;_} -> Some operation | _ -> None)
    transition.Feed.effects

let catalog_ownership () =
  let rec run rng state remaining =
    if remaining = 0 then true else
      let input = QCheck.Gen.generate1 ~rand:rng (Test.arb_input_event state).gen in
      let before = Test.show state in
      let transition = Test.step state input in
      if not (Test.precond state input && Test.postcond state input transition) then
        QCheck.Test.fail_reportf "%s rejected %s" before (Test.show_input_event input);
      if Test.show state <> before then
        QCheck.Test.fail_reportf "%s mutated the input state" (Test.show_input_event input);
      run rng transition.next (remaining - 1)
  in
  let sequences =
    QCheck.Test.make ~name:"catalog events preserve request ownership" ~count:80 QCheck.int
      (fun seed -> run (Random.State.make [|seed|]) (Result.get_ok (Test.initial ())) 64)
  in
  QCheck.Test.check_exn ~rand:(Random.State.make [|1207|]) sequences;
  let initial = Result.get_ok (Test.initial ()) in
  let load = Feed.Load_feed {cursor=None;root_limit=30;day_limit=8;request_generation=7L} in
  let loaded = Test.step initial (Feed.capture initial load) in
  let original = List.hd (reads loaded) in
  let state = loaded.next in
  let failure = Feed.Complete (original, Read_failed Response_too_large) in
  let input = Feed.capture state failure in
  let retried = Test.step state input in
  let retry = List.hd (reads retried) in
  let duplicate = Test.step retried.next (Feed.capture retried.next failure) in
  Alcotest.(check bool) "late completion cannot spend another retry" true
    (duplicate.effects = [] && Feed.is_current duplicate.next retry);
  Alcotest.(check bool) "original snapshot still owns its read" true
    (Feed.is_current state original && Test.postcond state input (Test.step state input))

let reconciliation_limits () =
  let initial = Result.get_ok (Feed.initial ()) in
  let page : Feed.Projection.page =
    { id = "a1000000-0000-4000-8000-000000000001"; day = 20260901; title = "Example" } in
  let check_limit limit expected =
    let input = Feed.capture initial (Reconcile_page {page;limit}) in
    let transition = Feed.step initial input in
    let budgets = List.filter_map (function
      | Feed.Read {maximum_items;_} -> Some maximum_items
      | _ -> None) transition.effects in
    Alcotest.(check (list int)) "reconciliation read budgets" expected budgets;
    Alcotest.(check bool) "contract accepts the transition" true
      (Test.precond initial input && Test.postcond initial input transition);
    transition.effects in
  let ignored = check_limit 0 [] in
  Alcotest.(check bool) "zero limit produces no effects" true (ignored = []);
  let cap = Worker_pure_data.maximum_page_size in
  ignore (check_limit (cap + 1) [cap])

let superseded_date_failure_is_silent () =
  let load state ~day_limit ~request_generation =
    let input = Feed.capture state
      (Load_feed {cursor=None;root_limit=30;day_limit;request_generation}) in
    let transition = Feed.step state input in
    match reads transition with
    | [operation] -> transition.next, operation
    | _ -> Alcotest.fail "expected one date read" in
  let initial = Result.get_ok (Feed.initial ()) in
  let first, old_read = load initial ~day_limit:2 ~request_generation:1L in
  let second, current_read = load first ~day_limit:1 ~request_generation:2L in
  let failure = Feed.Complete (old_read, Read_failed Response_too_large) in
  let input = Feed.capture second failure in
  let transition = Feed.step second input in
  Alcotest.(check bool) "the fenced handle is still pending" true (Test.precond second input);
  Alcotest.(check bool) "late oversize failure produces no effects" true (transition.effects = []);
  Alcotest.(check bool) "the fenced handle was consumed" false
    (Test.precond transition.next (Feed.capture transition.next failure));
  Alcotest.(check bool) "replacement read is still current" true
    (Feed.is_current transition.next current_read);
  Alcotest.(check bool) "contract accepts the silent completion" true
    (Test.postcond second input transition)

let reconcile_previews ~created_at_ms ~properties ~localtime =
  let _, _, _, session = Coordination_test_fixture.fixture 43L in
  let host : Feed.host_facts =
    { validate_session = (fun _ -> Ok ())
    ; context = (fun () -> { today = None; time_context = Ok {localtime} })
    ; tag_titles = (fun _ -> [])
    ; retained_anchor = (fun ~page_id:_ -> None)
    } in
  let apply state command =
    let input = Feed.capture state ~host command in
    let transition = Test.step state input in
    List.iter (function
      | Feed.Publish (Failed {message;_}) -> Alcotest.fail message
      | _ -> ()) transition.effects;
    Alcotest.(check bool) (Test.show_input_event input) true
      (Test.precond state input && Test.postcond state input transition);
    transition
  in
  let issue_reads transition =
    List.filter (function Feed.Read _ -> true | _ -> false) transition.Feed.effects
  in
  let page_id = Coordination_test_fixture.uuid "a1000000-0000-4000-8000-000000000001" in
  let page : Feed.Projection.page =
    { id = Feed.Graph.Uuid.to_string page_id; day = 20260901; title = "Example" } in
  let root suffix : Worker_pure_data.tree_member =
    let uuid = Coordination_test_fixture.uuid ("a1000000-0000-4000-8000-00000000000" ^ suffix) in
    let block : Feed.Graph.block =
      { uuid; title = "Example " ^ suffix; parent = page_id; page = page_id; order = suffix
      ; created_at_ms; updated_at_ms = created_at_ms
      ; refs = []; tags = []; properties; reactions = []; bot_authored = false } in
    { value = {block; task_status = None; rendered_page_title = page.title; tag_titles = []}
    ; revision = suffix; depth = 0; parent = page_id }
  in
  let packet query items =
    let receipt = Fixture.timeline_receipt ~owner:session ~query ~version:"zero" in
    Fixture.timeline_packet ~receipt ~items:(Rrbvec.of_list items) ~next:None
  in
  let initial = Result.get_ok (Test.initial ()) in
  let roots = apply initial (Reconcile_page {page;limit=2}) in
  let previews = match issue_reads roots with
    | [Read {operation;query=(Worker.Timeline_read {query=(Worker.Timeline.Roots _ as roots_query);_} as query);_}] ->
      apply roots.next (Complete (operation, Query_result (Some session, query,
        Ok (packet roots_query [root "2"; root "3"]))))
    | _ -> Alcotest.fail "expected one typed roots request" in
  let finish_preview state = function
    | Feed.Read {operation;query=(Worker.Timeline_read {query=(Worker.Timeline.Preview_children _ as preview_query);_} as query);_} ->
      apply state (Complete (operation, Query_result (Some session, query, Ok (packet preview_query []))))
    | _ -> Alcotest.fail "expected a typed preview request" in
  let finish first last =
    let one = finish_preview previews.next first in
    Alcotest.(check bool) "one preview leaves its sibling pending" true
      (issue_reads one = []);
    let both = finish_preview one.next last in
    match issue_reads both with
    | [Read {operation;query=(Worker.Timeline_check receipts as query);_}] ->
      Alcotest.(check int) "checking one root scope and both empty preview scopes" 3 (Rrbvec.length receipts);
      let checked = Fixture.timeline_check (Rrbvec.map (fun _ -> Ok ()) receipts) in
      let reconciled = apply both.next (Complete (operation, Query_result (Some session, query, checked))) in
      List.find_map (function
        | Feed.Publish (Reconciled {value;_}) ->
          Some (List.length value.entries)
        | _ -> None) reconciled.effects
    | _ -> Alcotest.fail "both previews must issue one same-snapshot check" in
  match issue_reads previews with
  | [first; last] ->
    Alcotest.(check (option int)) "first preview order assembles both roots" (Some 2) (finish first last);
    Alcotest.(check (option int)) "forked snapshot still assembles both roots" (Some 2) (finish last first)
  | _ -> Alcotest.fail "expected concurrent sibling previews"

let previews_are_isolated () =
  reconcile_previews ~created_at_ms:1_788_192_000_000L ~properties:[] ~localtime:Unix.gmtime

let subsecond_timeline_times () =
  let created_at_ms = 1_788_192_000_789L in
  let property : Feed.Graph.property_summary =
    { ident = "user.property/when"
    ; uuid = Coordination_test_fixture.uuid "a1000000-0000-4000-8000-000000000004"
    ; title = "When"
    ; schema = {property_type = Datetime; cardinality = Many; hidden = false; public = false}
    ; values = [Datetime_value {unix_ms = -1L}]
    ; values_truncated = false } in
  let observed = ref [] in
  let localtime seconds =
    observed := seconds :: !observed;
    Unix.gmtime seconds in
  reconcile_previews ~created_at_ms ~properties:[property] ~localtime;
  Alcotest.(check (list (float 0.))) "UTC seconds for a root and a pre-epoch property"
    [-1.; 1_788_192_000.] (List.sort_uniq Float.compare !observed)

type synthetic_page =
  { item : Worker_pure_data.journal_item
  ; roots : Worker_pure_data.tree_member list
  }

type synthetic_backend =
  { pages : synthetic_page list
  ; mutable roots_reads : string list
  }

type queued_read =
  | Queued : Feed.operation * 'a Worker.query * int -> queued_read

let fixture_session = let _, _, _, session = Coordination_test_fixture.fixture 43L in session

let synthetic_uuid value = Feed.Graph.Uuid.of_string value |> Result.get_ok

let rec take count values =
  if count <= 0 then []
  else match values with [] -> [] | value :: rest -> value :: take (count - 1) rest

let rec drop count values =
  if count <= 0 then values
  else match values with [] -> [] | _ :: rest -> drop (count - 1) rest

let cursor_offset = function
  | None -> 0
  | Some cursor -> int_of_string (Fixture.timeline_cursor_position cursor)

let make_backend specs =
  let page_time = 1_788_192_000_000L in
  let pages =
    List.mapi
      (fun page_index (id, day, root_count) ->
         let uuid = synthetic_uuid id in
         let page : Feed.Graph.page =
           { uuid
           ; name = string_of_int day
           ; title = "Journal " ^ id
           ; kind = Feed.Graph.Journal_page { journal_day = day }
           ; created_at_ms = page_time
           ; updated_at_ms = page_time
           ; tags = []
           ; properties = []
           ; recycled = false
           }
         in
         let item : Worker_pure_data.journal_item =
           { page; journal_day = day; revision = "page-1" }
         in
         let roots =
           List.init root_count (fun root_index ->
             let root_id =
               Printf.sprintf "b1000000-0000-4000-8000-%012d"
                 ((page_index * 100) + root_index + 1)
             in
             let block : Feed.Graph.block =
               { uuid = synthetic_uuid root_id
               ; title = Printf.sprintf "Root %d of %s" root_index id
               ; parent = uuid
               ; page = uuid
               ; order = Printf.sprintf "%06d" root_index
               ; created_at_ms = page_time
               ; updated_at_ms = page_time
               ; refs = []
               ; tags = []
               ; properties = []
               ; reactions = []
               ; bot_authored = false
               }
             in
             ( { Worker_pure_data.value =
                   { block
                   ; task_status = None
                   ; rendered_page_title = page.title
                   ; tag_titles = []
                   }
               ; revision = "root-1"
               ; depth = 0
               ; parent = uuid
               }
               : Worker_pure_data.tree_member ))
         in
         { item; roots })
      specs
  in
  let pages =
    List.sort
      (fun (left : synthetic_page) right ->
         let by_day = Int.compare right.item.journal_day left.item.journal_day in
         if by_day <> 0 then by_day
         else
           String.compare
             (Feed.Graph.Uuid.to_string left.item.page.uuid)
             (Feed.Graph.Uuid.to_string right.item.page.uuid))
      pages
  in
  { pages; roots_reads = [] }

let timeline_packet query items next =
  let receipt =
    Fixture.timeline_receipt ~owner:fixture_session ~query ~version:"fixture-1"
  in
  Fixture.timeline_packet ~receipt ~items:(Rrbvec.of_list items) ~next

let respond backend maximum_items (type a) (query : a Worker.query) : Feed.completion =
  match query with
  | Worker.Timeline_read
      { query = (Worker.Timeline.Dates { from_day; through_day; _ } as inner)
      ; after
      } ->
    let from_v = Fixture.journal_day_value from_day in
    let through_v = Fixture.journal_day_value through_day in
    let offset = cursor_offset after in
    let matching =
      List.filter
        (fun (page : synthetic_page) ->
           from_v <= page.item.journal_day && page.item.journal_day <= through_v)
        backend.pages
    in
    let remaining = drop offset matching in
    let selected = take maximum_items remaining in
    let tail = drop maximum_items remaining in
    let next =
      if tail = [] then None
      else Some (string_of_int (offset + List.length selected))
    in
    let packet =
      timeline_packet inner (List.map (fun (page : synthetic_page) -> page.item) selected) next
    in
    Feed.Query_result (Some fixture_session, query, Ok packet)
  | Worker.Timeline_read
      { query = (Worker.Timeline.Roots page as inner); after } ->
    let key = Feed.Graph.Uuid.to_string page in
    backend.roots_reads <- backend.roots_reads @ [ key ];
    let roots =
      match
        List.find_opt
          (fun (entry : synthetic_page) -> Feed.Graph.Uuid.equal entry.item.page.uuid page)
          backend.pages
      with
      | Some entry -> entry.roots
      | None -> []
    in
    let offset = cursor_offset after in
    let remaining = drop offset roots in
    let selected = take maximum_items remaining in
    let tail = drop maximum_items remaining in
    let next =
      if tail = [] then None
      else Some (string_of_int (offset + List.length selected))
    in
    Feed.Query_result (Some fixture_session, query, Ok (timeline_packet inner selected next))
  | Worker.Timeline_read
      { query = (Worker.Timeline.Roots_through_grandchildren { page; _ } as inner)
      ; after
      } ->
    let key = Feed.Graph.Uuid.to_string page in
    backend.roots_reads <- backend.roots_reads @ [ key ];
    let roots =
      match
        List.find_opt
          (fun (entry : synthetic_page) -> Feed.Graph.Uuid.equal entry.item.page.uuid page)
          backend.pages
      with
      | Some entry -> entry.roots
      | None -> []
    in
    let offset = cursor_offset after in
    let remaining = drop offset roots in
    let selected = take maximum_items remaining in
    let tail = drop maximum_items remaining in
    let next =
      if tail = [] then None
      else Some (string_of_int (offset + List.length selected))
    in
    Feed.Query_result (Some fixture_session, query, Ok (timeline_packet inner selected next))
  | Worker.Timeline_read
      { query = (Worker.Timeline.Preview_children _ as inner); after = _ } ->
    Feed.Query_result (Some fixture_session, query, Ok (timeline_packet inner [] None))
  | Worker.Timeline_check receipts ->
    Feed.Query_result
      (Some fixture_session, query, Fixture.timeline_check (Rrbvec.map (fun _ -> Ok ()) receipts))
  | _ -> Alcotest.fail "unexpected Timeline feed query"

let host ~today () : Feed.host_facts =
  { validate_session = (fun _ -> Ok ())
  ; context = (fun () -> { today; time_context = Ok { localtime = Unix.gmtime } })
  ; tag_titles = (fun _ -> [])
  ; retained_anchor = (fun ~page_id:_ -> None)
  }

let run_feed_request backend ?(today = None) state command =
  let host = host ~today () in
  let state = ref state in
  let pending = Queue.create () in
  let publications = ref [] in
  let steps = ref 0 in
  let apply input =
    incr steps;
    if !steps > 200_000 then Alcotest.fail "feed plan did not converge";
    let transition = Test.step !state input in
    Alcotest.(check bool) (Test.show_input_event input) true
      (Test.precond !state input && Test.postcond !state input transition);
    List.iter
      (function
        | Feed.Read { operation; query; maximum_items } ->
          Queue.push (Queued (operation, query, maximum_items)) pending
        | Feed.Publish publication -> publications := publication :: !publications
        | _ -> ())
      transition.effects;
    state := transition.next
  in
  apply (Feed.capture !state ~host command);
  while not (Queue.is_empty pending) do
    let Queued (operation, query, maximum_items) = Queue.pop pending in
    let completion = respond backend maximum_items query in
    apply (Feed.capture !state ~host (Feed.Complete (operation, completion)))
  done;
  let publications = List.rev !publications in
  List.iter
    (function
      | Feed.Failed { message; _ } -> Alcotest.fail ("feed plan failure: " ^ message)
      | _ -> ())
    publications;
  !state, publications

let load_feed backend ?(today = None) state cursor ~root_limit ~day_limit
    request_generation =
  run_feed_request backend ~today state
    (Feed.Load_feed { cursor; root_limit; day_limit; request_generation })

let complete_feed request_generation publications =
  match
    List.find_map
      (function
        | Feed.Loaded { request_generation = generation; feed; complete = true }
          when generation = request_generation -> Some feed
        | _ -> None)
      (List.rev publications)
  with
  | Some feed -> feed
  | None -> Alcotest.fail "expected a complete feed publication"

let partial_feeds request_generation publications =
  List.filter_map
    (function
      | Feed.Loaded { request_generation = generation; feed; complete = false }
        when generation = request_generation -> Some feed
      | _ -> None)
    publications

let page_id index = Printf.sprintf "a1000000-0000-4000-8000-%012d" index
let page_ids (feed : Feed.Projection.feed) =
  List.map (fun (day : Feed.Projection.day_feed) -> day.page.id) feed.days
let entry_count (feed : Feed.Projection.feed) =
  List.fold_left
    (fun count (day : Feed.Projection.day_feed) ->
       count + List.length day.entries)
    0
    feed.days
let sorted_strings values = List.sort String.compare values

let test_same_day_boundary_and_priority_ties () =
  let specs =
    List.init 31 (fun index -> (page_id (index + 1), 20260903, 1))
    @ [ (page_id 900, 20260901, 1) ]
  in
  let backend = make_backend specs in
  let state, first_publications =
    load_feed backend ~today:(Some 20260903) (Result.get_ok (Test.initial ())) None
      ~root_limit:30 ~day_limit:7 1L
  in
  let first = complete_feed 1L first_publications in
  Alcotest.(check int) "root budget boundary" 30 (entry_count first);
  Alcotest.(check bool) "boundary continuation retained" true
    (Option.is_some first.continuation);
  let cursor = Option.get first.continuation in
  Alcotest.(check (option string)) "continuation names the boundary page"
    (Some (page_id 30)) cursor.after_page;
  let _, second_publications =
    load_feed backend ~today:(Some 20260903) state (Some cursor)
      ~root_limit:30 ~day_limit:7 2L
  in
  let second = complete_feed 2L second_publications in
  Alcotest.(check (list string)) "remaining tied page then older control"
    [ page_id 31; page_id 900 ] (page_ids second);
  let combined = page_ids first @ page_ids second in
  Alcotest.(check int) "every tied and older page once" 32
    (List.length (List.sort_uniq String.compare combined));
  Alcotest.(check (list string)) "page storage order"
    (sorted_strings (List.map (fun (id, _, _) -> id) specs))
    (sorted_strings combined);
  let small_specs =
    [ page_id 1, 20260903, 1
    ; page_id 2, 20260903, 1
    ; page_id 3, 20260903, 1
    ; page_id 4, 20260901, 1
    ]
  in
  let small_backend = make_backend small_specs in
  let _, publications =
    load_feed small_backend ~today:(Some 20260903) (Result.get_ok (Test.initial ())) None
      ~root_limit:30 ~day_limit:7 1L
  in
  let fitted = complete_feed 1L publications in
  Alcotest.(check (list string)) "fitted priority keeps every tied today page first"
    [ page_id 1; page_id 2; page_id 3; page_id 4 ] (page_ids fitted);
  Alcotest.(check (option int)) "priority day recorded" (Some 20260903)
    fitted.prioritized_day;
  let drain backend_get allow_today =
    let rec loop state cursor generation pages entries =
      if generation > 100L then Alcotest.fail "priority drain did not converge";
      let state, publications =
        load_feed backend_get ~today:(if allow_today then Some 20260903 else None)
          state cursor ~root_limit:1 ~day_limit:1 generation
      in
      let feed = complete_feed generation publications in
      let pages = pages @ page_ids feed in
      let entries = entries + entry_count feed in
      match feed.continuation with
      | None -> pages, entries, state
      | Some cursor -> loop state (Some cursor) (Int64.succ generation) pages entries
    in
    loop (Result.get_ok (Test.initial ())) None 1L [] 0
  in
  let pages, entries, _ = drain (make_backend small_specs) true in
  Alcotest.(check (list string)) "root-today limit drains every tied today page before older"
    [ page_id 1; page_id 2; page_id 3; page_id 4 ] pages;
  Alcotest.(check int) "priority drain roots once" 4 entries;
  let pages, entries, _ = drain (make_backend specs) false in
  Alcotest.(check int) "chronological tied drain covers every page" 32
    (List.length (List.sort_uniq String.compare pages));
  Alcotest.(check int) "chronological tied drain roots once" 32 entries

let test_tied_multi_root_and_partial_continuations () =
  let specs =
    [ page_id 1, 20260903, 3
    ; page_id 2, 20260903, 2
    ]
  in
  let backend = make_backend specs in
  let state, publications =
    load_feed backend (Result.get_ok (Test.initial ())) None
      ~root_limit:2 ~day_limit:7 1L
  in
  let feed1 = complete_feed 1L publications in
  Alcotest.(check (list string)) "first page fills root budget" [ page_id 1 ]
    (page_ids feed1);
  Alcotest.(check bool) "first page has more roots" true
    (List.exists
       (fun (day : Feed.Projection.day_feed) -> day.has_more_entries)
       feed1.days);
  let cursor = Option.get feed1.continuation in
  Alcotest.(check (option string)) "feed continuation points after first page"
    (Some (page_id 1)) cursor.after_page;
  let _, publications2 =
    load_feed backend state (Some cursor) ~root_limit:2 ~day_limit:7 2L
  in
  let feed2 = complete_feed 2L publications2 in
  Alcotest.(check (list string)) "feed continuation resumes sibling page" [ page_id 2 ]
    (page_ids feed2);
  Alcotest.(check int) "sibling page roots preserved" 2 (entry_count feed2);
  Alcotest.(check int) "feed packets cover both tied pages" 4
    (entry_count feed1 + entry_count feed2);
  Alcotest.(check (list string)) "roots read once per tied page"
    [ page_id 1; page_id 2 ] (sorted_strings backend.roots_reads);
  let partial_specs =
    List.init 4 (fun index -> page_id (index + 1), 20260903, 1)
  in
  let partial_backend = make_backend partial_specs in
  let _, publications =
    load_feed partial_backend (Result.get_ok (Test.initial ())) None
      ~root_limit:2 ~day_limit:7 10L
  in
  let partials = partial_feeds 10L publications in
  Alcotest.(check bool) "bounded feed publishes a partial continuation" true
    (partials <> []);
  List.iteri
    (fun index (partial : Feed.Projection.feed) ->
       let follow_backend = make_backend partial_specs in
       let rec drain state cursor generation pages =
         if generation > 40L then Alcotest.fail "partial continuation drain did not converge";
         let state, publications =
           load_feed follow_backend state cursor ~root_limit:30 ~day_limit:7 generation
         in
         let feed = complete_feed generation publications in
         let pages = pages @ page_ids feed in
         match feed.continuation with
         | None -> state, pages
         | Some cursor ->
           drain state (Some cursor) (Int64.succ generation) pages
       in
       let generation = Int64.add 20L (Int64.of_int index) in
       let _, rest_pages =
         match partial.continuation with
         | None -> Result.get_ok (Test.initial ()), page_ids partial
         | Some cursor ->
           drain (Result.get_ok (Test.initial ())) (Some cursor) generation (page_ids partial)
       in
       Alcotest.(check (list string))
         "partial and continuation cover tied pages once"
         (sorted_strings (List.map (fun (id, _, _) -> id) partial_specs))
         (sorted_strings rest_pages);
       Alcotest.(check int) "partial pages unique" (List.length rest_pages)
         (List.length (List.sort_uniq String.compare rest_pages)))
    partials;
  Alcotest.(check (list string))
    "root reads cover every page once"
    (sorted_strings (List.map (fun (id, _, _) -> id) specs))
    (sorted_strings backend.roots_reads)

let () =
  Alcotest.run "Timeline Feed STM"
    [ "catalog", [Alcotest.test_case "bounded retries and request ownership" `Quick catalog_ownership]
    ; "reconciliation", [Alcotest.test_case "ignore zero and cap oversized reads" `Quick reconciliation_limits]
    ; "supersession", [Alcotest.test_case "late oversized date read is retired" `Quick superseded_date_failure_is_silent]
    ; "timestamps", [Alcotest.test_case "reconcile subsecond roots and properties" `Quick subsecond_timeline_times]
    ; "previews", [Alcotest.test_case "concurrent completions preserve both branches" `Quick previews_are_isolated]
    ; "tied traversal", [Alcotest.test_case "same-day boundary and priority ties" `Quick test_same_day_boundary_and_priority_ties
                       ; Alcotest.test_case "tied multi-root and partial continuations" `Quick test_tied_multi_root_and_partial_continuations]
    ]
