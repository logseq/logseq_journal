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

let () =
  Alcotest.run "Timeline Feed STM"
    [ "catalog", [Alcotest.test_case "bounded retries and request ownership" `Quick catalog_ownership]
    ; "reconciliation", [Alcotest.test_case "ignore zero and cap oversized reads" `Quick reconciliation_limits]
    ; "supersession", [Alcotest.test_case "late oversized date read is retired" `Quick superseded_date_failure_is_silent]
    ; "timestamps", [Alcotest.test_case "reconcile subsecond roots and properties" `Quick subsecond_timeline_times]
    ; "previews", [Alcotest.test_case "concurrent completions preserve both branches" `Quick previews_are_isolated]
    ]
