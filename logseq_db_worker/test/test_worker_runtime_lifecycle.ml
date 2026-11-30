module Runtime = Logseq_db_worker_lui.Journal_worker_runtime
module Lifecycle = Runtime.Lifecycle
module Test = Runtime.Test

let lifecycle_contract () =
  let inputs =
    Lifecycle.
      [ Start_requested
      ; Domain_spawned
      ; Domain_spawn_failed
      ; Attach_requested
      ; Session_finished
      ; Loop_failed
      ; Shutdown_requested
      ; Shutdown_finished
      ]
  in
  let rand = Random.State.make [| 97 |] in
  let rec visit seen = function
    | [] -> seen
    | state :: pending when List.mem state seen -> visit seen pending
    | state :: pending ->
      let generated =
        QCheck.Gen.generate ~rand ~n:32 (Test.arb_input_event state).gen
      in
      List.iter
        (fun event ->
           if not (Test.precond state event)
           then
             Alcotest.failf
               "Generated %s in %s"
               (Test.show_input_event event)
               (Test.show state))
        generated;
      let pending =
        List.fold_left
          (fun pending event ->
             let transition = Test.step state event in
             if not (Test.postcond state event transition)
             then
               Alcotest.failf
                 "%s in %s reached %s"
                 (Test.show_input_event event)
                 (Test.show state)
                 (Test.show transition.next);
             if Test.precond state event then transition.next :: pending else pending)
          pending inputs
      in
      visit (state :: seen) pending
  in
  let seen = visit [] [ Result.get_ok (Test.initial ()) ] in
  List.iter
    (fun phase ->
       Alcotest.(check bool) "observable phase is reachable" true
         (List.exists (fun state -> Lifecycle.phase state = phase) seen))
    Runtime.[ Not_started; Idle; Attached; Stopping; Stopped; Terminal ]
;;

let () =
  Alcotest.run
    "Worker runtime lifecycle"
    [ "transition contract", [ Alcotest.test_case "reachable states" `Quick lifecycle_contract ] ]
;;
