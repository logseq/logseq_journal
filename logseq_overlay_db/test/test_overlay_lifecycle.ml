module Types = Logseq_overlay_db.Types
module Lifecycle = Logseq_overlay_db.Database.Test

module Trace (Machine : Stm_spec.TEST) = struct
  let initial config =
    match Machine.initial config with
    | Ok state -> state
    | Error _ -> Alcotest.fail "machine initialization failed"
  ;;

  let check_instructions config events =
    List.fold_left
      (fun state (event, expected) ->
         let transition = Machine.step state event in
         if transition.effects <> expected
         then
           Alcotest.failf
             "unexpected instructions for %s in %s"
             (Machine.show_input_event event)
             (Machine.show state);
         transition.next)
      (initial config)
      events
    |> ignore
  ;;

  let check_contract ~name config =
    let property =
      QCheck.Test.make ~name ~count:200 QCheck.int (fun seed ->
        let rand = Random.State.make [| seed |] in
        let rec walk remaining state =
          if remaining = 0
          then true
          else (
            let event = QCheck.Gen.generate1 ~rand (Machine.arb_input_event state).gen in
            if not (Machine.precond state event)
            then
              QCheck.Test.fail_reportf
                "inadmissible generated event %s in %s"
                (Machine.show_input_event event)
                (Machine.show state);
            let transition = Machine.step state event in
            if not (Machine.postcond state event transition)
            then
              QCheck.Test.fail_reportf
                "failed postcondition for %s in %s (next %s)"
                (Machine.show_input_event event)
                (Machine.show state)
                (Machine.show transition.next);
            walk (remaining - 1) transition.next)
        in
        walk 32 (initial config))
    in
    QCheck.Test.check_exn ~rand:(Random.State.make [| 2026; 11; 29 |]) property
  ;;
end

let snapshot_drains_before_releasing_roots () =
  let module M = Lifecycle.Snapshot_lease in
  let module Test = Trace (M) in
  let open M in
  let read = Begin_read { owner_closed = false } in
  let closed_read = Begin_read { owner_closed = true } in
  Test.check_instructions
    ()
    [ read, [ Capture_roots ]
    ; read, [ Capture_roots ]
    ; Release, [ Unregister; Register_drain ]
    ; Release, []
    ; read, [ Reject_read Types.Snapshot_released ]
    ; closed_read, [ Reject_read Types.Database_closed ]
    ; Finish_read, []
    ; Finish_read, [ Clear_roots; Resolve_drains ]
    ];
  Test.check_instructions
    ()
    [ read, [ Capture_roots ]
    ; Close_owner, [ Register_drain ]
    ; closed_read, [ Reject_read Types.Database_closed ]
    ; Release, []
    ; Finish_read, [ Clear_roots; Resolve_drains ]
    ];
  Test.check_instructions () [ Release, [ Unregister; Clear_roots ]; Release, [] ];
  Test.check_contract ~name:"snapshot read leases" ()
;;

let subscription_stop_preserves_callback_drain () =
  let module M = Lifecycle.Live_subscription in
  let module Test = Trace (M) in
  let open M in
  let activate = Activate { owner_closed = false } in
  let unlisten = Unlisten { from_callback = false } in
  let close = Close_owner { from_callback = false } in
  Test.check_instructions
    ()
    [ activate, [ Start_delivery ]
    ; activate, [ Reject_activation Types.Subscription_already_active ]
    ; Admit_callback, [ Invoke_callback ]
    ; unlisten, [ Clear_notify; Register_callback_drain; Stop_delivery ]
    ; unlisten, [ Clear_notify; Register_callback_drain ]
    ; close, [ Clear_notify; Register_callback_drain; Stop_delivery ]
    ; Finish_callback, [ Resolve_callback_drains ]
    ; Admit_callback, []
    ; activate, [ Reject_activation Types.Subscription_inactive ]
    ; Activate { owner_closed = true }, [ Reject_activation Types.Listen_database_closed ]
    ];
  Test.check_instructions
    ()
    [ activate, [ Start_delivery ]
    ; Admit_callback, [ Invoke_callback ]
    ; Unlisten { from_callback = true }, [ Clear_notify; Stop_delivery ]
    ; Close_owner { from_callback = true }, [ Clear_notify; Stop_delivery ]
    ; unlisten, [ Clear_notify; Register_callback_drain ]
    ; Finish_callback, [ Resolve_callback_drains ]
    ; unlisten, [ Clear_notify ]
    ];
  Test.check_instructions
    ()
    [ unlisten, [ Clear_notify; Stop_delivery ]
    ; activate, [ Reject_activation Types.Subscription_inactive ]
    ];
  Test.check_contract ~name:"live subscription stop" ()
;;

let () =
  Alcotest.run
    "logseq_overlay_db lifecycle reducers"
    [ ( "pure transitions"
      , [ Alcotest.test_case
            "snapshot drains before releasing roots"
            `Quick
            snapshot_drains_before_releasing_roots
        ; Alcotest.test_case
            "subscription stop preserves callback drain"
            `Quick
            subscription_stop_preserves_callback_drain
        ] )
    ]
;;
