module Contract = Mirror_deletion_contract
open Contract
open Machine

let check_trace config trace =
  List.fold_left
    (fun state (event, expected_effects, expected_durable) ->
       let ({ next; effects } as transition) = step state event in
       if
         not
           (postcond state event transition
            && effects = expected_effects
            && is_durable next = expected_durable)
       then failwith (show state ^ ": " ^ show_input_event event);
       next)
    (Result.get_ok (initial config))
    trace
  |> ignore
;;

let cancelled = Cancel_result (Ok ())
let stale = Commit_result (Error Stale)
let committed = Commit_result (Ok Original_receipt)
let release = Release_lease `Checked
let check = Commit_requested None, [ Check_canonical ], false
let checked = Canonical_checked (Some Original), [ Rename_canonical ], false

let check_linearization () =
  check_trace
    (Canonical Original)
    [ Cancel_requested, [ release ], false
    ; Release_finished (Error "lease busy"), [ Cancel_result (Error "lease busy") ], false
    ; check
    ; Canonical_checked (Some Replacement), [ stale ], false
    ; Cancel_requested, [ release ], false
    ; Release_finished (Ok ()), [ cancelled ], false
    ; Canonical_checked (Some Original), [], false
    ; Commit_requested None, [ stale ], false
    ; Cancel_requested, [ cancelled ], false
    ];
  check_trace
    (Legacy_cancelled Held)
    [ Commit_requested None, [ stale ], false
    ; Cancel_requested, [ release ], false
    ; Release_finished (Ok ()), [ cancelled ], false
    ; ( Commit_requested (Some Original_receipt)
      , [ Confirm (Original_receipt, `Replay) ]
      , false )
    ; Confirmation_finished true, [ Collect_retired; committed ], true
    ];
  check_trace
    (Canonical Original)
    [ check
    ; checked
    ; ( Rename_finished (Error Rename_failed)
      , [ Commit_result (Error Rename_failed) ]
      , false )
    ; check
    ; checked
    ; ( Rename_finished (Ok Original_receipt)
      , [ Release_lease `Best_effort; Confirm (Original_receipt, `After_rename) ]
      , false )
    ; Confirmation_finished false, [ Warn_confirmation_pending; committed ], false
    ; Cancel_requested, [ cancelled ], false
    ; ( Commit_requested (Some Observed_receipt)
      , [ Confirm (Original_receipt, `Replay) ]
      , false )
    ; Confirmation_finished true, [ Collect_retired; committed ], true
    ; Commit_requested None, [ Confirm (Original_receipt, `Replay) ], true
    ; Confirmation_finished false, [ Warn_confirmation_pending; committed ], true
    ]
;;

let check_generated_traces () =
  let inputs =
    QCheck.pair
      (QCheck.oneof_list
         [ Canonical Original
         ; Canonical Replacement
         ; Legacy_cancelled Held
         ; Legacy_cancelled Released
         ; Recovered Original_receipt
         ])
      QCheck.int
  in
  QCheck.Test.make
    ~name:"mirror deletion follows its lifecycle contract"
    ~count:1000
    inputs
    (fun (config, seed) ->
       let random = Random.State.make [| seed |] in
       let rec run state remaining =
         if remaining = 0
         then true
         else (
           let event = QCheck.Gen.generate1 ~rand:random (arb_input_event state).gen in
           let transition = step state event in
           if not (precond state event && postcond state event transition)
           then QCheck.Test.fail_reportf "%s: %s" (show state) (show_input_event event)
           else run transition.next (remaining - 1))
       in
       run (Result.get_ok (initial config)) 32)
  |> QCheck.Test.check_exn ~rand:(Random.State.make [| 0x41A |])
;;

let () =
  check_linearization ();
  check_generated_traces ()
;;
