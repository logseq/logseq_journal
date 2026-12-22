module Confirmation = Journal_graph_mutation_confirmation
module Test = Confirmation.Test
module Graph = Confirmation.Graph
module Read = Worker_pure_read

let check state event =
  let context = Test.show_input_event event ^ " in " ^ Test.show state in
  if not (Test.precond state event) then failwith ("inadmissible input: " ^ context);
  let transition = Test.step state event in
  if not (Test.postcond state event transition) then failwith ("invalid transition: " ^ context);
  transition
;;

let scheduled state event =
  let { Test.next; effects } = check state event in
  match effects with
  | [Confirmation.Read_summary { read; _ }] -> next, read
  | _ -> failwith "confirmation did not schedule a read"
;;

let expect_superseded state read stamp =
  match (check state (Confirmation.Stale_cursor { read; stamp })).effects with
  | [Confirmation.Failed "The target confirmation was superseded."] -> ()
  | _ -> failwith "superseded read proceeded"
;;

let live state read = Confirmation.awaiting state read && Confirmation.current state read
let gone state read = not (Confirmation.awaiting state read) && not (Confirmation.current state read)

let schedule_read ?supersedes ?(after = false) label expected_stamp state event =
  let transition = Confirmation.step state event in
  match transition.effects with
  | [Confirmation.Read_summary { source_epoch; read }] when source_epoch = expected_stamp ->
    let positioned =
      match Confirmation.worker_query read with
      | Confirmation.Worker.Block_summary { after = Some _; _ } -> after
      | Confirmation.Worker.Block_summary { after = None; _ } -> not after
    in
    let replaced = Option.fold ~none:true ~some:(gone transition.next) supersedes in
    if not (live transition.next read && positioned && replaced) then
      failwith (label ^ ": scheduled read did not replace and position correctly");
    transition.next, read
  | _ -> failwith (label ^ ": expected one Read_summary at its epoch")
;;

let present_fixture () =
  let target = "f2000000-0000-4000-9000-000000000001" in
  let uuid text = Graph.Uuid.of_string text |> Result.get_ok in
  let page_uuid = uuid "f2000000-0000-4000-8000-000000000001" in
  let target_uuid = uuid target in
  let timestamp = 1_788_192_000_000L in
  let page : Graph.page =
    { uuid = page_uuid; name = "20261221"; title = "2026-12-21"
    ; kind = Graph.Journal_page { journal_day = 20261221 }
    ; created_at_ms = timestamp; updated_at_ms = timestamp
    ; tags = []; properties = []; recycled = false }
  in
  let block : Graph.block =
    { uuid = target_uuid; title = "Paginated target"; parent = page_uuid; page = page_uuid
    ; order = "a"; created_at_ms = timestamp; updated_at_ms = timestamp
    ; refs = []; tags = []; properties = []; reactions = []; bot_authored = false }
  in
  let record : Worker_pure_data.block_record =
    { block; task_status = None; rendered_page_title = page.title; tag_titles = [] }
  in
  let _, _, _, session = Coordination_test_fixture.fixture 1111L in
  let budget =
    Read.read_budget session
      ~maximum_items:Worker_pure_data.default_page_size ~maximum_bytes:65536
    |> Result.get_ok
  in
  let query = Read.Block_summary { block = target_uuid; after = None } in
  let cursor token : Worker_pure_data.child_member Read.continuation =
    let cursor = Graph.Cursor.of_string token |> Result.get_ok in
    Read.For_worker.continuation ~owner:session ~key:(Read.query_key budget query) ~budget ~cursor
  in
  let start stamp = Confirmation.Start { purpose = Updated { block_id = target }; stamp } in
  let summary ?next ~generation ~projection_revision ~scope_revision read stamp =
    let value =
      Read.For_worker.block_summary
        ~lookup:(Worker_pure_data.V2_present_block { value = record; revision = "target-1" })
        ~page:(Some (Worker_pure_data.V2_present_page { page; revision = "page-1" }))
        ~items:[] ~next:(Option.map cursor next) ~generation ~projection_revision ~scope_revision
    in
    Confirmation.Summary { read; stamp; value }
  in
  start, summary
;;

let test_repeated_snapshot_changes_terminate () =
  let start, summary = present_fixture () in
  let event ?next revision read stamp =
    summary ?next ~generation:"g" ~projection_revision:revision ~scope_revision:"s" read stamp
  in
  let schedule ?next ?supersedes label stamp state revision read =
    schedule_read ?supersedes ~after:(Option.is_some next) label stamp state
      (event ?next revision read stamp)
  in
  let state, read0 =
    schedule_read "initial target" 1L (Confirmation.initial () |> Result.get_ok) (start 1L)
  in
  let state, read1 = schedule ~next:"page-1" ~supersedes:read0 "first page" 2L state "p1" read0 in
  let state, read2 = schedule ~supersedes:read1 "first change" 3L state "p2" read1 in
  let state, read3 = schedule ~next:"page-2" ~supersedes:read2 "second first page" 4L state "p2" read2 in
  let state, read4 = schedule ~supersedes:read3 "second change" 5L state "p3" read3 in
  let state, read5 = schedule ~next:"page-3" ~supersedes:read4 "third first page" 6L state "p3" read4 in
  let terminal = Confirmation.step state (event "p4" read5 7L) in
  (match terminal.effects with
   | [Confirmation.Failed _] -> ()
   | [Confirmation.Retry_exhausted] -> failwith "snapshot changes exhausted stale-cursor retries"
   | _ -> failwith "third snapshot change did not emit one Failed");
  let finished state = not (Confirmation.awaiting state read5) && Confirmation.current state read5 in
  if not (finished terminal.next) then failwith "snapshot failure lost its finished stamp";
  let ignored label state event =
    let transition = Confirmation.step state event in
    if transition.effects <> [] || not (finished transition.next) then
      failwith (label ^ ": late event changed or published the finished read");
    transition.next
  in
  let state = ignored "duplicate summary" terminal.next (event "p5" read5 8L) in
  let state = ignored "duplicate cursor" state (Confirmation.Stale_cursor { read = read5; stamp = 9L }) in
  let state = ignored "duplicate failure" state (Confirmation.Read_failed { read = read5; message = "late" }) in
  let reset = Confirmation.step state Confirmation.Reset in
  if reset.effects <> [] || not (gone reset.next read5) then
    failwith "Reset did not clear the finished confirmation stamp";
  match (Confirmation.step reset.next (event "p6" read5 10L)).effects with
  | [Confirmation.Failed _] -> ()
  | _ -> failwith "Reset did not supersede the late summary"
;;

let test_reset_invalidates_awaiting_targets () =
  let start, summary = present_fixture () in
  let separate_target = "f2000000-0000-4000-9000-000000000002" in
  let delete stamp =
    Confirmation.Start
      { purpose = Confirmation.Delete_conflict_refresh { block_id = separate_target }; stamp }
  in
  let initial = Confirmation.initial () |> Result.get_ok in
  let state, read_a = schedule_read "target A" 1L initial (start 1L) in
  let state, read_b = schedule_read "target B" 2L state (delete 2L) in
  let cleared state = gone state read_a && gone state read_b in
  if not (live state read_a && live state read_b) then failwith "targets did not await";
  let reset = Confirmation.step state Confirmation.Reset in
  if reset.effects <> [] || not (cleared reset.next) then
    failwith "Reset did not invalidate every awaiting target";
  let superseded label state event =
    let transition = Confirmation.step state event in
    (match transition.effects with
     | [Confirmation.Failed _] -> ()
     | _ -> failwith (label ^ ": invalidated read did not report superseded"));
    if not (cleared transition.next) then failwith (label ^ ": late event revived an invalidated read");
    transition.next
  in
  let state =
    superseded "late summary" reset.next
      (summary ~generation:"g" ~projection_revision:"p1" ~scope_revision:"s" read_a 3L)
  in
  let state = superseded "late cursor" state (Confirmation.Stale_cursor { read = read_b; stamp = 4L }) in
  let state = superseded "late failure" state (Confirmation.Read_failed { read = read_a; message = "late" }) in
  let state, fresh_a = schedule_read "fresh A" 5L state (start 5L) in
  let state, fresh_b = schedule_read "fresh B" 6L state (delete 6L) in
  if not (live state fresh_a && live state fresh_b && cleared state) then
    failwith "fresh scheduling did not isolate old reads";
  let late = Confirmation.step state (Confirmation.Stale_cursor { read = read_a; stamp = 7L }) in
  (match late.effects with
   | [Confirmation.Failed _] -> ()
   | _ -> failwith "late event after fresh scheduling did not report superseded");
  if not (live late.next fresh_a && live late.next fresh_b && cleared late.next) then
    failwith "late old read disturbed fresh scheduling"
;;

let () =
  let initial = Test.initial () |> Result.get_ok in
  let target = "f1000000-0000-4000-8000-000000000001" in
  let separate_target = "f1000000-0000-4000-8000-000000000002" in
  let start block_id stamp = Confirmation.Start { purpose = Updated { block_id }; stamp } in
  let delete = Confirmation.Delete_conflict_refresh { block_id = separate_target } in
  let retry read stamp = Confirmation.Stale_cursor { read; stamp } in
  let state, first = scheduled initial (start target 1L) in
  let state, separate = scheduled state (Start { purpose = delete; stamp = 2L }) in
  let state, replaced = scheduled state (start target 3L) in
  expect_superseded state first 4L;
  let state, first_retry = scheduled state (retry replaced 4L) in
  expect_superseded state replaced 5L;
  let state, second_retry = scheduled state (retry first_retry 5L) in
  expect_superseded state first_retry 6L;
  (match (check state (retry second_retry 6L)).effects with
   | [Confirmation.Retry_exhausted] -> ()
   | _ -> failwith "confirmation exceeded its retry budget");
  let state, separate_retry = scheduled state (retry separate 6L) in
  let uuid = Confirmation.Graph.Uuid.of_string separate_target |> Result.get_ok in
  let missing =
    Worker_pure_read.For_worker.block_summary
      ~lookup:(V2_missing_block { uuid; revision = "missing" })
      ~page:None ~items:[] ~next:None ~scope_revision:"scope" ~generation:"generation"
      ~projection_revision:"projection"
  in
  let deliver read = check state (Confirmation.Summary { read; value = missing; stamp = 7L }) in
  (match (deliver separate).effects with
   | [Confirmation.Failed "The target confirmation was superseded."] -> ()
   | _ -> failwith "a superseded summary settled the deletion");
  let terminal = deliver separate_retry in
  (match terminal.effects with
   | [Confirmation.Absent { purpose; block_id }]
     when purpose = delete && block_id = separate_target -> ()
   | _ -> failwith "the current summary did not settle the deletion");
  if not (Confirmation.current terminal.next separate_retry) then
    failwith "finishing lost the stamp for publication";
  let repeated =
    check terminal.next (Confirmation.Summary { read = separate_retry; value = missing; stamp = 7L })
  in
  let late_retry = check terminal.next (retry separate_retry 7L) in
  if repeated.effects <> [] || late_retry.effects <> [] then
    failwith
      (Printf.sprintf "finished confirmation emitted instructions (repeated summary: %d, late stale cursor: %d)"
         (List.length repeated.effects) (List.length late_retry.effects));
  let message = "Worker could not read the target." in
  let failed = check state (Confirmation.Read_failed { read = separate_retry; message }) in
  (match failed.effects with
   | [Confirmation.Failed actual] when actual = message -> ()
   | _ -> failwith "ordinary read failure lost the original message");
  let late_summary =
    check failed.next (Confirmation.Summary { read = separate_retry; value = missing; stamp = 7L })
  in
  let late_cursor = check failed.next (retry separate_retry 7L) in
  if late_summary.effects <> [] || late_cursor.effects <> []
     || Confirmation.awaiting failed.next separate_retry
     || not (Confirmation.current failed.next separate_retry)
  then
    failwith
      (Printf.sprintf "failed read did not finish (late summary: %d, late stale cursor: %d)"
         (List.length late_summary.effects) (List.length late_cursor.effects));
  let state = (check terminal.next Reset).next in
  expect_superseded state separate_retry 7L;
  let random = Random.State.make [| 0x5a17 |] in
  ignore
    (List.fold_left
       (fun state _ ->
         let arb = Test.arb_input_event state in
         let event = QCheck.Gen.generate1 ~rand:random arb.gen in
         (check state event).next)
       initial
       (List.init 128 Fun.id));
  test_repeated_snapshot_changes_terminate ();
  test_reset_invalidates_awaiting_targets ()
;;
