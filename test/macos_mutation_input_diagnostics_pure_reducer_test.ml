let detail_retry_request t =
  let next, retry = Journal_detail.retry_attempt t in
  next, match retry with Some (Journal_detail.Retry_request r) -> Some r | _ -> None

module ID = Journal_ids
module Ui = Journal_view

let open_detail_fixture routes ~block_id ~request_generation =
  let target = Journal_routes.prepare_open routes ~block_id in
  (Journal_routes.Test.step routes (Open_detail (target, request_generation))).next
;;

let require condition message = if not condition then failwith message
let equal expected actual label = require (expected = actual) label

let creation_time =
  Journal_time.create
    ~instant_unix_ms:1_788_192_000_000L
    ~local_day:20260901
    ~local_minute_of_day:0
  |> Result.get_ok
;;

let block
      ?(id = "70000000-0000-4000-a000-000000000001")
      ?(source = "Original")
      ?(revision = "block-1")
      ?parent_id
      ()
  =
  Journal_model.create
    ~id
    ~page_id:"70000000-0000-4000-b000-000000000001"
    ~journal_day:20260901
    ~parent_id
    ~sibling_order:"a"
    ~source
    ~task_state:(Journal_model.Status "00000002-1615-5853-7700-000000000000")
    ~child_count:0
    ~creation_time
    ~revision
    ~last_mutation_id:"70000000-0000-4000-9000-000000000001"
  |> Result.get_ok
;;

let detail () =
  (Result.get_ok (Journal_detail.Test.initial { session_number = 11L; projection = { root = block (); children = { blocks = []; continuation = None } } }))
;;

let edit session_id local_revision base_document_revision text =
  let length = Ui.Text_editing.Utf16.length text in
  Ui.Event.Payload.
    { session_id
    ; local_revision = ID.Text_input.Local_revision.of_int64 local_revision
    ; base_document_revision =
        ID.Text_input.Document_revision.of_int64 base_document_revision
    ; text
    ; selection = { start_utf16 = length; end_utf16 = length }
    ; composing = None
    }
;;

let pasted = "Prefix\n\228\184\173\230\150\135 \240\159\152\128"
let final_source = pasted ^ "!"

let paste session =
  { (edit session 2L 0L pasted) with
    selection = { start_utf16 = 7; end_utf16 = 9 }
  ; composing = Some { start_utf16 = 7; end_utf16 = 9 }
  }
;;

let check_paste value =
  equal pasted (Ui.Text_editing.Value.text value) "complete Unicode paste retained";
  let selection = Ui.Text_editing.Value.selection value in
  equal 7 (Ui.Text_editing.Range.start_utf16 selection) "UTF-16 selection start";
  equal 9 (Ui.Text_editing.Range.end_utf16 selection) "UTF-16 selection end";
  match Ui.Text_editing.Value.composing value with
  | None -> failwith "composition was discarded"
  | Some composing ->
    equal 7 (Ui.Text_editing.Range.start_utf16 composing) "UTF-16 composition start";
    equal 9 (Ui.Text_editing.Range.end_utf16 composing) "UTF-16 composition end"
;;

let save_capture capture =
  Journal_capture.admit_save
    capture
    ~mutation_id:"70000000-0000-4000-9000-000000000002"
    ~block_id:"70000000-0000-4000-a000-000000000002"
    ~sibling_order:"b"
    ~calendar_generation:1L
    ~creation_time
;;

let test_capture_pipeline () =
  let initial = Result.get_ok (Journal_capture.Test.initial { session_number = 10L; source = "" }) in
  let session = Journal_capture.session_id initial in
  let prefix = (Journal_capture.Test.step initial (Native_edit (edit session 1L 0L "Prefix"))).next in
  let capture = (Journal_capture.Test.step prefix (Native_edit (paste session))).next in
  check_paste (Journal_capture.value capture);
  equal session (Journal_capture.session_id capture) "ordinary ack retains session";
  equal Ui.Text_editing.Ack (Journal_capture.update_mode capture) "paste acknowledged";
  equal
    (ID.Text_input.Document_revision.of_int64 2L)
    (Journal_capture.document_revision capture)
    "each accepted edit advances document revision";
  equal
    (ID.Text_input.Local_revision.of_int64 2L)
    (Journal_capture.accepted_local_revision capture)
    "paste local revision acknowledged";
  let capture =
    (Journal_capture.Test.step capture (Native_edit (edit session 3L 0L final_source))).next
  in
  let saving, request = save_capture capture in
  (match request with
   | Some (Journal_graph_request.Capture { command; _ }) ->
     equal final_source command.source "save uses last complete editing value"
   | _ -> failwith "capture did not emit save");
  let editing = (Journal_capture.Test.step saving (Native_edit (edit session 4L 0L "late"))).next in
  equal "late" (Journal_capture.source editing) "next draft remains editable";
  equal (Journal_capture.pending_command saving) (Journal_capture.pending_command editing)
    "next draft cannot change the admitted source or identity";
  require (not (Journal_capture.can_save editing)) "unsettled capture cannot submit a second identity"
;;

let detail_source detail =
  Journal_detail.child_capture detail |> Option.get |> Journal_capture.source
;;

let child_id = "70000000-0000-4000-a000-000000000002"

let append_child detail =
  Journal_detail.admit_child
    detail
    ~mutation_id:"append-detail"
    ~calendar_generation:1L
    ~block_id:child_id
    ~sibling_order:"a"
    ~creation_time
;;

let test_detail_pipeline () =
  let initial = detail () in
  let session = Journal_detail.session_id initial in
  let edited = (Journal_detail.Test.step initial (Edit_child_source pasted)).next in
  equal pasted (detail_source edited) "complete Unicode submission retained";
  equal session (Journal_detail.session_id edited) "submission retains detail session";
  let edited = (Journal_detail.Test.step edited (Edit_child_source final_source)).next in
  let saving, request = append_child edited in
  (match request with
   | Some (Journal_graph_request.Create_child command) ->
     equal final_source command.source "append uses last complete value";
     equal "block-1" command.expected_parent_revision "append retains parent precondition"
   | _ -> failwith "detail did not emit append");
  let editing=(Journal_detail.Test.step saving (Edit_child_source "late")).next in
  equal "late" (detail_source editing) "next child draft remains editable";
  let _,duplicate=append_child editing in
  equal None duplicate "unsettled child cannot submit a second identity";
  let { Journal_detail.next = failed; effects } =
    Journal_detail.Test.step editing (Append_failed (child_id, "offline"))
  in
  equal [] effects "failure does not resubmit";
  equal "late" (detail_source failed) "failure preserves the newer editable draft";
  let _, retried = detail_retry_request failed in
  equal request retried "retry preserves admitted append identity and precondition"
;;

let test_invalid_edits () =
  let capture = Result.get_ok (Journal_capture.Test.initial { session_number = 10L; source = "" }) in
  let session = Journal_capture.session_id capture in
  let capture = (Journal_capture.Test.step capture (Native_edit (edit session 2L 0L "kept"))).next in
  let invalid =
    [ edit session 2L 0L "duplicate"
    ; edit session 1L 0L "out of order"
    ; edit session 3L 2L "future base"
    ; edit (ID.Text_input.Session_id.of_int64 99L) 3L 0L "wrong session"
    ]
  in
  List.iter
    (fun edit ->
       equal capture (Journal_capture.Test.step capture (Native_edit edit)).next "invalid capture edit")
    invalid;
  let initial = detail () in
  let _, request = append_child initial in
  equal None request "empty detail cannot append";
  let saving, _ = append_child (Journal_detail.Test.step initial (Edit_child_source "kept")).next in
  let { Journal_detail.next = unchanged; effects } =
    Journal_detail.Test.step saving (Append_failed ("unrelated", "late"))
  in
  equal saving unchanged "unrelated append completion is fenced";
  equal [] effects "stale failure emits no effect";
  let _, duplicate = append_child saving in
  equal None duplicate "saving detail rejects a duplicate submission"
;;

let test_capture_replacement_fence () =
  let capture = Result.get_ok (Journal_capture.Test.initial { session_number = 10L; source = "" }) in
  let session = Journal_capture.session_id capture in
  let capture = (Journal_capture.Test.step capture (Native_edit (edit session 1L 0L "Prefix"))).next in
  let replaced = (Journal_capture.Test.step capture (Replace_source "Replacement")).next in
  require
    (not (ID.Text_input.Session_id.equal session (Journal_capture.session_id replaced)))
    "programmatic capture replacement must change session";
  equal
    Ui.Text_editing.Force_replace
    (Journal_capture.update_mode replaced)
    "replacement mode";
  equal
    replaced
    (Journal_capture.Test.step replaced (Native_edit (paste session))).next
    "queued paste cannot undo replacement";
  equal
    replaced
    (Journal_capture.Test.step replaced (Replace_source "Replacement")).next
    "identical source keeps session";
  let edit = edit (Journal_capture.session_id replaced) 1L 0L "new session" in
  equal
    "new session"
    (Journal_capture.source (Journal_capture.Test.step replaced (Native_edit edit)).next)
    "new session accepts first edit"
;;

let test_detail_close_reopen () =
  let projection : Journal_graph_projection.detail =
    { root = block (); children = { blocks = []; continuation = None } }
  in
  let block_id = Journal_model.id projection.root in
  let load routes request_generation =
    let routes = open_detail_fixture routes ~block_id ~request_generation in
    (Journal_routes.Test.step routes (Detail_loaded (request_generation, projection))).next
  in
  let routes = Result.get_ok (Journal_routes.Test.initial ()) in
  let routes = load routes 1L in
  let draft = "Unsubmitted draft" in
  let edited =
    (Journal_detail.Test.step (Option.get (Journal_routes.detail routes)) (Edit_child_source draft)).next
  in
  let routes =
    (Journal_routes.Test.step routes (Update_detail { entry_id = None; detail = edited })).next
  in
  require (Option.get (Journal_routes.detail routes) == edited) "edited Detail was not installed";
  let { Journal_routes.next; _ } = Journal_routes.Test.step routes Back in
  equal None (Journal_routes.active_entry_id next) "an unsubmitted draft allows close";
  let reopened = Option.get (Journal_routes.detail (load next 2L)) in
  require
    (not
       (ID.Text_input.Session_id.equal
          (Journal_detail.session_id edited)
          (Journal_detail.session_id reopened)))
    "reopened detail must have a fresh session";
  equal (Some draft)
    (Option.map Journal_capture.source (Journal_detail.child_capture reopened))
    "reopen restores the previous draft"
;;

let test_detail_commit_fence () =
  let edited = (Journal_detail.Test.step (detail ()) (Edit_child_source "Saved")).next in
  let saving, _ = append_child edited in
  let parent = block ~revision:"block-2" () in
  let child =
    block ~id:child_id ~source:"Saved" ~parent_id:(Journal_model.id parent) ()
  in
  let committed = (Journal_detail.Test.step saving (Child_created { child; parent })).next in
  equal None (Journal_detail.child_capture committed) "commit clears submitted draft";
  equal 1L (Journal_detail.composer_revision committed) "commit resets native composer";
  equal (Some child_id) (Journal_detail.reveal_id committed) "commit reveals appended row";
  equal
    committed
    (Journal_detail.Test.step committed (Child_created { child; parent })).next
    "duplicate completion cannot reset composer twice";
  let fresh = (Journal_detail.Test.step committed (Edit_child_source "Next")).next in
  equal
    fresh
    (Journal_detail.Test.step fresh (Child_created { child; parent })).next
    "old completion cannot discard next draft"
;;

let checked_admission_step state event =
  let module Test = Journal_admission_refresh.Test in
  let context = Printf.sprintf "%s from %s" (Test.show_input_event event) (Test.show state) in
  require (Test.precond state event) ("Invalid admission input: " ^ context);
  let transition = Test.step state event in
  require (Test.postcond state event transition)
    (Printf.sprintf "Invalid admission transition: %s to %s" context (Test.show transition.next));
  transition
;;

let test_admission_reopen_fence () =
  let open Journal_admission_refresh in
  let inspection : Worker_pure_data.admission_inspection =
    { active_records = 9
    ; active_bytes = 99
    ; protected_wire_bytes = 3
    ; retained_origin_evidence_bytes = 1
    ; maximum_records = 200
    ; maximum_bytes = 4096
    }
  in
  let initial = match Test.initial () with Ok state -> state | Error _ -> . in
  let opened = Opened { graph_generation = 1; graph_open = true } in
  let first = checked_admission_step initial opened in
  let request =
    match first.effects with
    | [ Inspect_admission request ] -> request
    | _ -> failwith "expected one admission request"
  in
  let closed = checked_admission_step first.next Closed in
  let second = checked_admission_step closed.next opened in
  let completed =
    checked_admission_step second.next (Inspection_completed (request, Inspected inspection))
  in
  equal
    Loading
    (observation completed.next)
    "completion from closed inspection must not replace reopened request";
  equal [] completed.effects "stale completion emits no follow-up"
;;

let test_admission_generated_traces () =
  let module Test = Journal_admission_refresh.Test in
  let initial = match Test.initial () with Ok state -> state | Error _ -> . in
  let rand = Random.State.make [| 38; 17 |] in
  for _ = 1 to 100 do
    let state = ref initial in
    for _ = 1 to 100 do
      let event = QCheck.Gen.generate1 ~rand (Test.arb_input_event !state).gen in
      state := (checked_admission_step !state event).next
    done
  done
;;

let test_detail_reload_after_session_replacement () =
  let projection : Journal_graph_projection.detail =
    { root = block (); children = { blocks = []; continuation = None } }
  in
  let routes =
    (Result.get_ok (Journal_routes.Test.initial ()))
    |> fun routes ->
    (open_detail_fixture routes ~block_id:(Journal_model.id projection.root) ~request_generation:10L)
    |> fun routes ->
    (Journal_routes.Test.step routes (Detail_loaded (10L, projection))).next
  in
  let edited =
    Journal_routes.detail routes
    |> Option.get
    |> fun detail -> (Journal_detail.Test.step detail (Edit_child_source "Pending draft")).next
  in
  let old_session = Journal_detail.session_id edited in
  let routes =
    (Journal_routes.Test.step routes (Update_detail { entry_id = None; detail = edited })).next |> (fun state -> (Journal_routes.Test.step state Runtime_replaced).next)
  in
  let routes =
    (Journal_routes.Test.step routes (Detail_loaded ((Journal_routes.detail_request_generation routes), projection))).next
  in
  let reloaded = Journal_routes.detail routes |> Option.get in
  require
    (not
       (ID.Text_input.Session_id.equal old_session (Journal_detail.session_id reloaded)))
    "reload reused the already-replaced editor session";
  equal
    (Some "Pending draft")
    (Option.map Journal_capture.source (Journal_detail.child_capture reloaded))
    "runtime replacement preserves the retained draft";
  let unchanged =
    (Journal_routes.Test.step routes (Detail_loaded (10L, { projection with root = block ~source:"Stale" () }))).next
  in
  equal routes unchanged "reload rejects the previous detail request completion"
;;

let cases =
  [ "M05 reload after replacement session", test_detail_reload_after_session_replacement
  ; "M06 reopened request correlation", test_admission_reopen_fence
  ; "admission generated traces", test_admission_generated_traces
  ; "M05 Capture full-value pipeline", test_capture_pipeline
  ; "M05 Detail append and retry pipeline", test_detail_pipeline
  ; "M05 invalid revisions and mode guards", test_invalid_edits
  ; "M05 Capture replacement session", test_capture_replacement_fence
  ; "M05 Detail close and reopen", test_detail_close_reopen
  ; "M05 Detail commit session", test_detail_commit_fence
  ]
;;

let () =
  let failures = ref [] in
  List.iter
    (fun (name, run) ->
       try
         run ();
         Printf.printf "PASS %s\n%!" name
       with
       | exn ->
         failures := name :: !failures;
         Printf.printf "FAIL %s: %s\n%!" name (Printexc.to_string exn))
    cases;
  if !failures <> [] then failwith "macOS pure reducer regressions failed";
  print_endline "MACOS_PURE_REDUCER_TESTS_PASSED"
;;
