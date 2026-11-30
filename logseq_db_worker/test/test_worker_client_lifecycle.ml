module Lifecycle = Logseq_db_worker_lui.Journal_worker.Lifecycle
module Test = Logseq_db_worker_lui.Journal_worker.Test

let check_lifecycle_traces () =
  let check_trace seed =
    let rand = Random.State.make [| seed |] in
    let rec run remaining state =
      if remaining = 0
      then true
      else (
        let event = QCheck.Gen.generate1 ~rand (Test.arb_input_event state).gen in
        if not (Test.precond state event)
        then
          QCheck.Test.fail_reportf
            "Generated inadmissible %s in %s"
            (Test.show_input_event event)
            (Test.show state);
        let transition = Test.step state event in
        if not (Test.postcond state event transition)
        then
          QCheck.Test.fail_reportf
            "%s in %s led to %s or issued incorrect instructions"
            (Test.show_input_event event)
            (Test.show state)
            (Test.show transition.next);
        run (remaining - 1) transition.next)
    in
    match Test.initial () with
    | Ok initial ->
      if
        initial.phase <> Lifecycle.Starting
        || initial.stop_requested
        || not initial.startup_pending
      then QCheck.Test.fail_reportf "Incorrect initial state: %s" (Test.show initial);
      run 24 initial
    | Error _ -> .
  in
  QCheck.Test.check_exn
    ~rand:(Random.State.make [| 19 |])
    (QCheck.Test.make
       ~count:1000
       ~name:"worker client lifecycle preserves startup and stop ordering"
       QCheck.int
       check_trace)
;;

let () = check_lifecycle_traces ()
