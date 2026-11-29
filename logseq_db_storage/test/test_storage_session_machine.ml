module Machine = Logseq_db_storage.Storage_session.Machine
module Contract = Machine.Test
module Diagnostic = Logseq_db_types.Failure_diagnostic

let checkpoint_failed =
  Error
    (Diagnostic.create ~operation:"workerOperation" ~reason:"storageCheckpointFailed" ()
     |> Diagnostic.encode)
;;

let release_failed =
  Error
    (Diagnostic.create ~operation:"workerOperation" ~reason:"storageCloseFailed" ()
     |> Diagnostic.encode)
;;

let events =
  let open Machine in
  [ Requested Stage
  ; Requested (Commit_staged Fresh)
  ; Requested (Commit_staged Consumed)
  ; Requested Read
  ; Requested Write
  ; Requested Close
  ; Staging_failed (Begin_rejected "capture already active")
  ; Staging_failed (Finish_rejected "capture rejected")
  ; Staging_failed (Raised_during_stage "staging exception")
  ; Write_completed (Ok ())
  ; Write_completed (Error "durable write failure")
  ; Close_completed { checkpoint = Ok (); release = Ok () }
  ; Close_completed { checkpoint = checkpoint_failed; release = Ok () }
  ; Close_completed { checkpoint = Ok (); release = release_failed }
  ; Close_completed { checkpoint = checkpoint_failed; release = release_failed }
  ]
;;

let check_transition state event =
  let label = Contract.show state ^ ": " ^ Contract.show_input_event event in
  Alcotest.(check bool) (label ^ " is admissible") true (Contract.precond state event);
  let transition = Contract.step state event in
  Alcotest.(check bool) label true (Contract.postcond state event transition);
  transition.next
;;

let check_lifecycle () =
  let open Machine in
  let (Ok opened) = Contract.initial () in
  let fatal =
    check_transition
      (check_transition opened (Requested (Commit_staged Fresh)))
      (Write_completed (Error "durable write failure"))
  in
  let closed =
    check_transition
      (check_transition fatal (Requested Close))
      (Close_completed { checkpoint = checkpoint_failed; release = release_failed })
  in
  let rand = Random.State.make [| 29 |] in
  List.iter
    (fun state ->
       List.filter (Contract.precond state) events
       |> List.iter (fun event -> ignore (check_transition state event));
       QCheck.Gen.generate ~rand ~n:32 (Contract.arb_input_event state).gen
       |> List.iter (fun event -> ignore (check_transition state event)))
    [ opened; fatal; closed ]
;;

let () =
  Alcotest.run
    "Storage session machine"
    [ "lifecycle", [ Alcotest.test_case "requests and completions" `Quick check_lifecycle ] ]
;;
