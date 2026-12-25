module U = Logseq_db_worker_pure_reducer.Asset_upload
module T = U.Test
module I = Logseq_db_types.Asset_upload_intent
module A = Logseq_db_types.Asset_descriptor
module C = Logseq_sync_pure_reducer.Core

let get = function
  | Ok value -> value
  | Error _ -> failwith "unexpected error"
;;

let uuid n =
  get
    (Logseq_db_types.Graph_types.Uuid.of_string
       (Printf.sprintf "00000000-0000-4000-8000-%012d" n))
;;

let scope : C.graph_scope =
  { account =
      { managed_sync_origin = Uri.of_string "https://sync.example"
      ; user_id = "user"
      ; account_generation = 1
      ; presentation_generation = 1
      ; lifecycle_generation = 1L
      }
  ; graph_id = uuid 1
  ; graph_generation = 1
  }
;;

let config size : I.config =
  { replace_reference = None
  ; operation_id = uuid 2
  ; origin = "https://sync.example"
  ; account = "user"
  ; graph = uuid 1
  ; asset = uuid 3
  ; version = get (A.version ~checksum:(String.make 64 'a') ~file_type:"png")
  ; title = "Fixture image"
  ; size
  ; staged_file = "staged-file"
  ; target = uuid 4
  ; local_mutation = uuid 5
  ; metadata_mutation = uuid 6
  ; journal_day = None
  ; journal_title = None
  }
;;

let intent = get (I.initial (config 4L))

module Checkpoint_test = I.Test

let checked_checkpoint_step state event =
  let transition = Checkpoint_test.step state event in
  if not (Checkpoint_test.precond state event && Checkpoint_test.postcond state event transition)
  then Alcotest.failf "checkpoint contract failed for %s at %s"
    (Checkpoint_test.show_input_event event) (Checkpoint_test.show state);
  transition
;;

let durable_size_boundary () =
  let maximum = 209715200L in
  let prepared =
    match Checkpoint_test.initial (config maximum) with
    | Ok prepared -> prepared
    | Error message -> Alcotest.fail message
  in
  let local = (checked_checkpoint_step prepared (I.Advance Local_committed)).next in
  let uploading = (checked_checkpoint_step local (I.Advance Uploading)).next in
  let encoded = I.Pure_codec.encode uploading in
  Alcotest.(check bool) "exact ceiling survives recovery" true
    (I.Pure_codec.decode encoded = Ok uploading);
  let contains text part =
    let length = String.length text and part_length = String.length part in
    let rec loop index =
      index + part_length <= length
      && (String.sub text index part_length = part || loop (index + 1))
    in
    loop 0
  in
  Alcotest.(check bool) "canonical block checkpoint includes journal_day" true
    (contains encoded "\"journal_day\":null");
  Alcotest.(check bool) "canonical block checkpoint includes journal_title" true
    (contains encoded "\"journal_title\":null");
  let drop prefix =
    String.split_on_char ',' encoded
    |> List.filter (fun field -> not (String.starts_with ~prefix field))
    |> String.concat ","
  in
  Alcotest.(check bool) "obsolete checkpoint without journal_day is rejected" true
    (Result.is_error (I.Pure_codec.decode (drop "\"journal_day\":")));
  Alcotest.(check bool) "obsolete checkpoint without journal_title is rejected" true
    (Result.is_error (I.Pure_codec.decode (drop "\"journal_title\":")));
  Alcotest.(check bool) "prepare rejects ceiling plus one" true
    (Result.is_error (Checkpoint_test.initial (config (Int64.succ maximum))));
  let oversized =
    let rec replace index =
      if index + 9 > String.length encoded then Alcotest.fail "missing size"
      else if String.sub encoded index 9 = "209715200" then
        String.sub encoded 0 index ^ "209715201" ^
        String.sub encoded (index + 9) (String.length encoded - index - 9)
      else replace (index + 1)
    in
    replace 0
  in
  Alcotest.(check bool) "recovery rejects ceiling plus one" true
    (Result.is_error (I.Pure_codec.decode oversized))
;;

let durable_transition_contract () =
  let initial = get (Checkpoint_test.initial (config 4L)) in
  let random = Random.State.make [|0xA55E7|] in
  let rec walk state remaining =
    if remaining > 0
    then (
      let event = QCheck.Gen.generate1 ~rand:random (Checkpoint_test.arb_input_event state).gen in
      walk (checked_checkpoint_step state event).next (remaining - 1))
  in
  for _ = 1 to 64 do
    walk initial 16
  done
;;

let recovered_checkpoint_round_trip () =
  let round_trip checkpoint =
    match I.Pure_codec.decode (I.Pure_codec.encode checkpoint) with
    | Ok restored when restored = checkpoint -> checkpoint
    | Ok _ -> Alcotest.failf "checkpoint changed on recovery: %s" (I.show checkpoint)
    | Error message -> Alcotest.failf "%s: %s" (I.show checkpoint) message
  in
  let advance state phase =
    let next = get (I.advance state phase) in
    ignore (round_trip next);
    next
  in
  let check_path phase remaining =
    let recovered = get (I.restore intent ~phase ~revision:6) in
    ignore (round_trip recovered);
    List.fold_left
      (fun state next ->
         let advanced = advance state next in
         ignore (advance state Cancelled);
         advanced)
      recovered
      remaining
    |> ignore
  in
  check_path Uploading [ Remote_stored; Metadata_pending; Complete ];
  check_path
    Prepared
    [ Local_committed; Uploading; Remote_stored; Metadata_pending; Complete ];
  let anchor =
    Option.get (Logseq_db_types.Journal_title.journal_page_anchor ~day:20260809)
  in
  let journal =
    get
      (I.initial
         { (config 4L) with
           target = anchor
         ; journal_day = Some 20260809
         ; journal_title = Some "2026-08-09"
         })
  in
  let uploading = round_trip (get (I.advance journal Local_committed)) in
  Alcotest.(check bool) "journal checkpoint retains frozen page title" true
    (uploading.journal_title = Some "2026-08-09");
  Alcotest.(check bool) "journal upload requires its canonical day anchor" true
    (Result.is_error
       (I.initial { (config 4L) with journal_day = Some 20260809; journal_title = Some "2026-08-09" }));
  Alcotest.(check bool) "journal upload requires both day and frozen title" true
    (Result.is_error (I.initial { (config 4L) with journal_title = Some "2026-08-09" })
     && Result.is_error (I.initial { (config 4L) with journal_day = Some 20260809 }))
;;

let one = function
  | [ x ] -> x
  | _ -> Alcotest.fail "expected exactly one owned instruction"
;;

let ticket = function
  | U.Persist (t, _, _)
  | Inspect (t, _)
  | Apply_local (t, _)
  | Put (t, _)
  | Apply_metadata (t, _)
  | Await_publication (t, _)
  | Cancel_operation t -> t
  | Release_staging _ -> Alcotest.fail "no ticket"
;;

let initial ~available =
  let (Ok state) = T.initial { scope; available } in
  state
;;

let step state event =
  let transition = T.step state event in
  if not (T.postcond state event transition)
  then
    Alcotest.failf "%s after %s gave %s"
      (T.show_input_event event) (T.show state) (T.show transition.next);
  transition.next, transition.effects
;;

let complete state instruction completion =
  step state (Completed (ticket instruction, completion))
;;

let persisted state instruction = complete state instruction U.Persisted

let phase state expected =
  Alcotest.(check bool)
    "durable phase"
    true
    (Option.map (fun x -> x.I.phase) (U.checkpoint state) = Some expected)
;;

let started () =
  let t, e = step (initial ~available:true) (Start intent) in
  t, one e
;;

let to_put () =
  let t, e = started () in
  let t, e = persisted t e in
  let t, e = complete t (one e) Local_applied in
  let t, e = persisted t (one e) in
  let t, e = persisted t (one e) in
  t, one e
;;

let status t expected =
  Alcotest.(check bool) "observable upload status" true (U.status t = Some expected)
;;

let presentation_status () =
  Alcotest.(check bool)
    "empty owner has no upload"
    true
    (U.status (initial ~available:true) = None);
  let initial, _ = started () in
  status initial Preparing;
  let sending, put = to_put () in
  status sending Sending;
  let paused, _ = step sending (Availability_changed false) in
  status paused Waiting;
  let resumed, effects = step paused (Availability_changed true) in
  status resumed Sending;
  let failed, _ = complete resumed (one effects) (Failed Network) in
  status failed (Failed_upload Network);
  let stale, _ = complete failed put Put_succeeded in
  status stale (Failed_upload Network);
  let retried, _ = step failed Retry in
  status retried Sending;
  let cancelling, effects = step retried Cancel in
  status cancelling Cancelling;
  let save =
    List.find
      (function
        | U.Persist _ -> true
        | _ -> false)
      effects
  in
  let cancelled, _ = persisted cancelling save in
  status cancelled Cancelled;
  let stopped, _ = step retried Shutdown in
  Alcotest.(check bool) "retired owner has no live status" true (U.status stopped = None)
;;

let ordered_publication () =
  let t, put = to_put () in
  Alcotest.(check bool)
    "upload has durable checkpoint"
    true
    (match put with
     | U.Put (_, i) -> i.phase = Uploading
     | _ -> false);
  let t, e = complete t put Put_succeeded in
  status t Publishing;
  phase t Uploading;
  let saved = one e in
  Alcotest.(check bool)
    "PUT ack first persists remote stored"
    true
    (match saved with
     | U.Persist (_, i, _) -> i.phase = Remote_stored
     | _ -> false);
  let t, e = persisted t saved in
  phase t Remote_stored;
  let t, e = persisted t (one e) in
  phase t Metadata_pending;
  let publish = one e in
  Alcotest.(check bool)
    "stable metadata mutation"
    true
    (match publish with
     | U.Apply_metadata (_, i) -> i.metadata_mutation = intent.metadata_mutation
     | _ -> false);
  let t, e = complete t publish Metadata_applied in
  let t, e = complete t (one e) Publication_acked in
  phase t Metadata_pending;
  let t, e = persisted t (one e) in
  phase t Complete;
  status t Uploaded;
  Alcotest.(check bool)
    "release only after complete durable"
    true
    (match one e with
     | U.Release_staging _ -> true
     | _ -> false)
;;

let recover_remote () =
  let restored = get (I.restore intent ~phase:Remote_stored ~revision:3) in
  let t, e = step (initial ~available:true) (Restore restored) in
  let t, e = complete t (one e) (Inspected Local_present) in
  let _, e = persisted t (one e) in
  Alcotest.(check bool)
    "no second PUT after durable acknowledgement"
    true
    (match one e with
     | U.Apply_metadata _ -> true
     | _ -> false)
;;

let recover_prepared () =
  let t, e = step (initial ~available:true) (Restore intent) in
  let t, e = complete t (one e) (Inspected Local_present) in
  Alcotest.(check bool) "local present commits locally" true (U.local_committed t);
  let t, e = persisted t (one e) in
  let _, e = persisted t (one e) in
  Alcotest.(check bool)
    "no duplicate insertion after lost local ack"
    true
    (match one e with
     | U.Put (_, i) -> i.asset = intent.asset
     | _ -> false)
;;

let cancel_fences () =
  let t, put = to_put () in
  let t, e = step t Cancel in
  Alcotest.(check bool) "cancel keeps local commit" true (U.local_committed t);
  let save =
    List.find
      (function
        | U.Persist _ -> true
        | _ -> false)
      e
  in
  let t, _ = persisted t save in
  phase t Cancelled;
  let t, e = complete t put Put_succeeded in
  phase t Cancelled;
  Alcotest.(check int) "late PUT inert" 0 (List.length e)
;;

let failures () =
  let t, e = started () in
  let t, e = complete t e (Failed (Persistence_failed "disk full")) in
  Alcotest.(check int) "no mutation before durable prepare" 0 (List.length e);
  Alcotest.(check bool) "failure surfaced" true (Option.is_some (U.failure t));
  Alcotest.(check bool) "failed preparation is precommit and retryable" true
    (U.retry_pending t && not (U.local_committed t));
  let cancelled, _ = step t Cancel in
  Alcotest.(check bool) "cancel before commit clears retry" true
    (not (U.local_committed cancelled) && not (U.retry_pending cancelled));
  let retried, e = step t Retry in
  Alcotest.(check bool) "retrying failure is active" false (U.retry_pending retried);
  Alcotest.(check bool)
    "retry preparation"
    true
    (match one e with
     | U.Persist (_, i, None) -> i.phase = Prepared
     | _ -> false)
;;

let failed_insert_retry_resumes_same_work () =
  let t, e = started () in
  let t, e = persisted t e in
  let insert = one e in
  let original_ticket = ticket insert in
  let t, e = complete t insert (Failed (Persistence_failed "local persistence uncertain")) in
  Alcotest.(check int) "failed insert issues no immediate duplicate" 0 (List.length e);
  Alcotest.(check bool) "failed insert retains retry, not commit" true
    (U.retry_pending t && not (U.local_committed t));
  let t, restore_effects = step t (Restore intent) in
  Alcotest.(check int) "restore on failed task is a no-op" 0 (List.length restore_effects);
  let retried, retry_effects = step t Retry in
  Alcotest.(check bool) "retried insert is active" false (U.retry_pending retried);
  Alcotest.(check bool) "retry resumes the same precommit insert" true
    (match one retry_effects with
     | U.Apply_local (next_ticket, next_intent) ->
       next_ticket.U.operation = original_ticket.U.operation
       && next_ticket.scope = original_ticket.scope
       && I.Pure_codec.encode next_intent = I.Pure_codec.encode intent
     | _ -> false)
;;

let duplicate () =
  let t, put = to_put () in
  let t, e = complete t put Put_succeeded in
  let expected = one e in
  let t, e = complete t put Put_succeeded in
  Alcotest.(check int) "duplicate completion does not persist twice" 0 (List.length e);
  Alcotest.(check bool) "stale success keeps local commit" true (U.local_committed t);
  let _, e = persisted t expected in
  Alcotest.(check int) "original persistence still completes" 1 (List.length e)
;;

let cancellation_recovery () =
  let saved = get (I.restore intent ~phase:Uploading ~revision:2) in
  let t, e = step (initial ~available:true) (Restore saved) in
  let t, e = complete t (one e) (Inspected Entity_cancelled) in
  let t, _ = persisted t (one e) in
  phase t Cancelled
;;

let paused_recovery () =
  let saved = get (I.restore intent ~phase:Uploading ~revision:2) in
  let t, effects = step (initial ~available:false) (Restore saved) in
  let t, effects = complete t (one effects) (Inspected Local_present) in
  Alcotest.(check int) "offline restore does not PUT" 0 (List.length effects);
  Alcotest.(check bool) "paused offline work is not retryable" true (U.local_committed t && not (U.retry_pending t));
  phase t Uploading;
  let t, effects = step t Retry in
  Alcotest.(check int) "retry cannot bypass pause" 0 (List.length effects);
  let t, effects = step t (Availability_changed true) in
  let put = one effects in
  Alcotest.(check bool)
    "resume uploads same durable intent"
    true
    (match put with
     | U.Put (_, i) -> i = saved
     | _ -> false);
  let _, effects = step t (Availability_changed true) in
  Alcotest.(check int)
    "repeated availability does not duplicate PUT"
    0
    (List.length effects)
;;

let pause_inflight () =
  let t, old_put = to_put () in
  let t, effects = step t (Availability_changed false) in
  Alcotest.(check bool)
    "pause cancels exact PUT"
    true
    (one effects = U.Cancel_operation (ticket old_put));
  Alcotest.(check bool)
    "old ticket is retired"
    false
    (U.ticket_current t (ticket old_put));
  let t, effects = complete t old_put Put_succeeded in
  Alcotest.(check int) "late success cannot publish" 0 (List.length effects);
  phase t Uploading;
  let t, effects = step t (Availability_changed true) in
  let new_put = one effects in
  Alcotest.(check bool)
    "resume issues a fresh ticket"
    true
    (ticket new_put <> ticket old_put);
  let t, effects = step t (Availability_changed false) in
  Alcotest.(check bool)
    "second pause cancels fresh ticket"
    true
    (one effects = U.Cancel_operation (ticket new_put));
  let t, effects = step t Cancel in
  let t, effects = persisted t (one effects) in
  phase t Cancelled;
  Alcotest.(check bool)
    "cancel releases staging while paused"
    true
    (match one effects with
     | U.Release_staging _ -> true
     | _ -> false);
  let _, effects = step t (Availability_changed true) in
  Alcotest.(check int)
    "availability cannot revive cancelled upload"
    0
    (List.length effects)
;;

let pause_during_checkpoint () =
  let t, effects = started () in
  let t, effects = persisted t effects in
  let t, effects = complete t (one effects) Local_applied in
  let t, effects = persisted t (one effects) in
  let saving = one effects in
  let t, effects = step t (Availability_changed false) in
  Alcotest.(check int) "local persistence is not cancelled" 0 (List.length effects);
  let t, effects = persisted t saving in
  phase t Uploading;
  Alcotest.(check int) "checkpoint completion respects pause" 0 (List.length effects);
  let _, effects = step t (Availability_changed true) in
  Alcotest.(check bool)
    "checkpoint resumes PUT"
    true
    (match one effects with
     | U.Put _ -> true
     | _ -> false)
;;

let committed_checkpoint_cancel () =
  let t, save = started () in
  let t, e = persisted t save in
  let t, e = complete t (one e) Local_applied in
  let t, _ = complete t (one e) (Failed (Persistence_failed "checkpoint")) in
  Alcotest.(check bool) "failed commit checkpoint stays committed" true (U.local_committed t && U.retry_pending t);
  let t, _ = step t Cancel in
  Alcotest.(check bool) "cancel keeps commit and clears retry" true (U.local_committed t && not (U.retry_pending t))
;;

let generated_traces () =
  let trace (available, seed) =
    let rand = Random.State.make [| seed |] in
    let rec run left history state =
      if left = 0
      then true
      else (
        let event = QCheck.Gen.generate1 ~rand (T.arb_input_event state).gen in
        let name = T.show_input_event event in
        let history = name :: history in
        let report reason =
          QCheck.Test.fail_reportf
            "%s at %s\nTrace: %s"
            reason (T.show state) (String.concat " -> " (List.rev history))
        in
        if not (T.precond state event) then report "inadmissible input";
        let transition = T.step state event in
        if not (T.postcond state event transition)
        then report ("unexpected transition to " ^ T.show transition.next);
        run (left - 1) history transition.next)
    in
    run 40 [] (initial ~available)
  in
  QCheck.Test.make ~count:500 ~name:"upload effects respect live tickets and checkpoints"
    QCheck.(pair bool (int_range 0 0xffffff))
    trace
  |> QCheck.Test.check_exn ~rand:(Random.State.make [| 43 |])
;;

let () =
  Alcotest.run
    "asset upload"
    [ ( "durable intent"
      , [ Alcotest.test_case "200 MiB checkpoint boundary" `Quick durable_size_boundary
        ; Alcotest.test_case "checkpoint transition contract" `Quick durable_transition_contract
        ; Alcotest.test_case "recovered checkpoint round trip" `Quick recovered_checkpoint_round_trip
        ] )
    ; ( "public worker reducer"
      , List.map
          (fun (n, f) -> Alcotest.test_case n `Quick f)
          [ "presentation status", presentation_status
          ; "publication ordering", ordered_publication
          ; "remote recovery", recover_remote
          ; "prepared recovery", recover_prepared
          ; "cancel fences", cancel_fences
          ; "persistence failure", failures
          ; "failed insert retry resumes", failed_insert_retry_resumes_same_work
          ; "duplicate completion", duplicate
          ; "deleted entity recovery", cancellation_recovery
          ; "paused recovery", paused_recovery
          ; "pause active PUT", pause_inflight
          ; "pause during checkpoint", pause_during_checkpoint
          ; "commit checkpoint cancel", committed_checkpoint_cancel
          ; "generated upload traces", generated_traces
          ] )
    ]
;;
