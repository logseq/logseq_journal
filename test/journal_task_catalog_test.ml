module Catalog = Journal_task_catalog
module Test = Catalog.TEST
module Graph = Catalog.Graph
module Worker = Catalog.Worker
open Catalog

let uuid n =
  Printf.sprintf "a6500000-0000-4000-8000-%012d" n
  |> Graph.Uuid.of_string
  |> Result.get_ok

let a, b, c, old, property = uuid 1, uuid 2, uuid 3, uuid 4, uuid 5

let definition uuid order title =
  Graph.{ uuid; order; title; ident = None; checkbox_state = None }

let initial max_deletions =
  Catalog.limits ~page_size:2 ~max_deletions |> Test.initial |> Result.get_ok

let require name valid = Alcotest.(check bool) name true valid

let step state event =
  let description = Test.show_input_event event ^ " from " ^ Test.show state in
  require ("admissible " ^ description) (Test.precond state event);
  let transition = Test.step state event in
  require ("contract " ^ description) (Test.postcond state event transition);
  transition

let first_page state event =
  match step state event with
  | { next; effects = [ Read_page (page, None) ] } -> next, page
  | _ -> Alcotest.fail "expected one first-page read"

let fixture_continuation () =
  let _, _, _, session = Coordination_test_fixture.fixture 1913L in
  let budget = Worker.read_budget session ~maximum_items:2 ~maximum_bytes:65536 |> Result.get_ok in
  let cursor = Graph.Cursor.of_string "page-two" |> Result.get_ok in
  Worker_pure_read.For_worker.continuation ~owner:session ~budget
    ~key:(Worker_pure_read.query_key budget (Worker.Task_statuses None)) ~cursor

let result ?next ?default_status items : Catalog.page_result =
  { property_uuid = Some property; default_status; items; next }

let snapshot_titles (value : Catalog.snapshot) =
  Rrbvec.to_list value.items |> List.map (fun (d : Graph.task_status_definition) -> d.title)

let test_paged_delta_fences () =
  let state, seed = first_page (initial 8) (Graph_ready 1L) in
  let old_a = definition a "a" "old-a" and omitted = definition old "z" "omitted" in
  let state = (step state (Page_received (seed, result ~default_status:a [old_a; omitted]))).next in
  let state, page = first_page state (Reload 2L) in
  let cursor = fixture_continuation () in
  let first = Page_received (page, result ~next:cursor ~default_status:a [definition b "q" "old-b"]) in
  let state, following =
    match step state first with
    | { next; effects = [ Read_page (following, Some after) ] } ->
      require "the sealed continuation is forwarded" (after == cursor);
      next, following
    | _ -> Alcotest.fail "expected a continuation and no early publication"
  in
  let stale_page = step state first in
  require "a completed page cannot initiate its continuation twice" (stale_page.effects = []);
  let change = step state (Changes { first_epoch = 4L; ids = [c; b; a; a] }) in
  (match change.effects with
   | [ Read_definitions
         [ { epoch = 5L; ids = [first; second] }; { epoch = 4L; ids = [third] } ] ] ->
     require "point reads deduplicate and batch in UUID order" ([first; second; third] = [a; b; c])
   | _ -> Alcotest.fail "unexpected point read batching");
  let state = change.next in
  (* A newer batch supersedes only the matching ID in the previous batch. *)
  let state = (step state (Changes { first_epoch = 6L; ids = [b] })).next in
  let newest_b = definition b "m" "new-b" and newest_c = definition c "m" "new-c" in
  let state =
    (step state (Definitions_received { epoch = 6L; slots = [b, Some newest_b]; next_epoch = 7L })).next
  in
  let state =
    (step state (Definitions_received { epoch = 5L; slots = [a, None; b, None]; next_epoch = 7L })).next
  in
  let state =
    (step state (Definitions_received { epoch = 4L; slots = [c, Some newest_c]; next_epoch = 7L })).next
  in
  match step state (Page_received (following, result ~default_status:a [old_a; definition b "q" "stale-b"])) with
  | { next; effects = [ Publish value ] } ->
    require "final page completes the scan and clears the deleted default" (value.complete && value.default_status = None);
    Alcotest.(check (list string)) "late page cannot revive a deletion or overwrite a newer delta"
      ["new-b"; "new-c"] (snapshot_titles value);
    require "an omitted old definition is no longer available"
      (not (Catalog.status_available next (Graph.Uuid.to_string old)))
  | _ -> Alcotest.fail "expected the final catalog"

let test_resync_failure_and_overflow () =
  let state, first = first_page (initial 1) (Graph_ready 1L) in
  let state =
    (step state (Page_received (first, result ~default_status:b [definition a "a" "a"; definition b "b" "b"]))).next
  in
  let state, interrupted = first_page state (Reload 2L) in
  let point = step state (Changes { first_epoch = 3L; ids = [a; b] }) in
  let point_read =
    match point.effects with
    | [ Read_definitions [read] ] -> Catalog.Definitions read
    | _ -> Alcotest.fail "expected one definition batch"
  in
  let error = Logseq_db_worker.Error.create ~code:Storage_busy ~message:"pending read failed" ~details:[] |> Result.get_ok in
  let failure read = Catalog.Failed { read; request_id = uuid 10; error; message = "pending read failed" } in
  let result = step point.next (Definitions_received { epoch = 3L; slots = [a, None; b, None]; next_epoch = 4L }) in
  let restarted =
    match result.effects with
    | [ Read_page (page, None); Publish value ] ->
      require "overflow restarts before publishing the incomplete delta"
        (page.epoch = 4L && not value.complete && snapshot_titles value = [] && value.default_status = None);
      page
    | _ -> Alcotest.fail "expected an ordered restart and publication"
  in
  let state = (step result.next (failure point_read)).next in
  let state = (step state (failure (Catalog_page interrupted))).next in
  let failed = step state (failure (Catalog_page restarted)) in
  (match failed.effects with
   | [ Publish_failure (value, failure) ] ->
     require "a live failure publishes the retained, incomplete catalog"
       (not value.complete && failure.error == error && snapshot_titles value = [])
   | _ -> Alcotest.fail "expected a current failure publication");
  let state, latest = first_page failed.next (Reload 5L) in
  let state = (step state (Page_received (latest, { property_uuid = Some property; default_status = Some b
    ; items = [definition b "b" "restored"]; next = None }))).next in
  let pending = step state (Changes { first_epoch = 6L; ids = [b] }) in
  let resynced = (step pending.next Resync).next in
  require "resync retains the default until the replacement scan"
    (Catalog.default_status resynced = Some b);
  let late = step resynced (Definitions_received { epoch = 6L; slots = [b, None]; next_epoch = 7L }) in
  require "resync retires outstanding point reads"
    (late.effects = [] && Catalog.default_status late.next = Some b);
  let state, refreshed = first_page late.next (Graph_ready 7L) in
  let state = (step state (Abandoned (Catalog_page refreshed))).next in
  require "a cancelled page cannot report failure" ((step state (failure (Catalog_page refreshed))).effects = []);
  let reset = step state Reset in
  require "reset removes the previous graph's default" (Catalog.default_status reset.next = None)

let continue_page state page payload =
  match step state (Page_received (page, payload)) with
  | { next; effects = [ Read_page (following, Some _) ] } -> next, following
  | _ -> Alcotest.fail "expected a continuation"

let test_retired_point_keeps_advertised_default () =
  let state, page = first_page (initial 8) (Graph_ready 1L) in
  let next = fixture_continuation () in
  let state, _ = continue_page state page (result ~next ~default_status:c [definition b "b" "b"]) in
  let pending = step state (Changes { first_epoch = 3L; ids = [c] }) in
  let state, page = first_page pending.next (Reload 4L) in
  let state, _ = continue_page state page (result ~next ~default_status:c []) in
  let older = step state (Definitions_received { epoch = 3L; slots = [c, None]; next_epoch = 6L }) in
  require "an older owned point read leaves the newer advertised default intact"
    (older.effects = [] && Catalog.default_status older.next = Some c);
  let pending = step older.next (Changes { first_epoch = 6L; ids = [c] }) in
  let resynced = (step pending.next Resync).next in
  let late = step resynced (Definitions_received { epoch = 6L; slots = [c, None]; next_epoch = 7L }) in
  require "a retired point read leaves the advertised default intact"
    (late.effects = [] && Catalog.default_status late.next = Some c)

let test_deleted_default_stays_absent_on_late_page_failure () =
  let state, page = first_page (initial 8) (Graph_ready 1L) in
  let next = fixture_continuation () in
  let state, following =
    continue_page state page (result ~next ~default_status:c [definition b "b" "b"])
  in
  let pending = step state (Changes { first_epoch = 3L; ids = [c] }) in
  let deleted = step pending.next (Definitions_received { epoch = 3L; slots = [c, None]; next_epoch = 4L }) in
  let state, tail =
    continue_page deleted.next following (result ~next ~default_status:c [definition c "c" "stale-c"])
  in
  let message = "tail page failed" in
  let error = Logseq_db_worker.Error.create ~code:Storage_busy ~message ~details:[] |> Result.get_ok in
  let failed = step state (Failed { read = Catalog_page tail; request_id = uuid 10; error; message }) in
  (match failed.effects with
   | [ Publish_failure (value, _) ] ->
     require "failure retains the deletion fence for the default"
       (value.default_status = None && snapshot_titles value = ["b"])
   | _ -> Alcotest.fail "expected the tail-page failure");
  match deleted.effects with
  | [ Publish value ] ->
    require "the deletion publishes the change to the default alone"
      (value.default_status = None && snapshot_titles value = ["b"])
  | _ -> Alcotest.fail "expected publication for a default-only change"

let check_generated_traces () =
  let property =
    QCheck.Test.make ~count:200 ~name:"state-dependent catalog transitions" QCheck.int
      (fun seed ->
         let random = Random.State.make [|seed|] in
         let rec run remaining state =
           if remaining = 0 then true
           else
             let event = (Test.arb_input_event state).QCheck.gen random in
             let result = step state event in
             run (remaining - 1) result.next
         in
         run 80 (initial 2))
  in
  QCheck.Test.check_exn ~rand:(Random.State.make [|901377|]) property

let () =
  Alcotest.run "task catalog"
    [ "pure reducer"
    , [ Alcotest.test_case "paged delta and prune fences" `Quick test_paged_delta_fences
      ; Alcotest.test_case "overflow, failure, resync and reset" `Quick test_resync_failure_and_overflow
      ; Alcotest.test_case "retired point keeps the advertised default" `Quick test_retired_point_keeps_advertised_default
      ; Alcotest.test_case "late page failure keeps a deleted default absent" `Quick
          test_deleted_default_stays_absent_on_late_page_failure
      ; Alcotest.test_case "generated legal traces" `Quick check_generated_traces
      ]
    ]
