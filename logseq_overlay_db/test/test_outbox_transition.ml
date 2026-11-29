open Logseq_overlay_db.Types

let server_cursor value = Server_cursor.of_int64 (Int64.of_int value) |> Result.get_ok
let checksum value = Checksum.of_string ("checksum:v1:" ^ value) |> Result.get_ok

let outbox_transport_plan_contract () =
  let module Transition = Logseq_overlay_db__logseq_overlay_db_impl__Transition in
  let module Test = Transition.Test in
  let id n =
    Printf.sprintf "90000000-0000-4000-8000-%012d" n
    |> Transition.Graph.Uuid.of_string
    |> Result.get_ok
  in
  let at = server_cursor in
  let batch_id =
    Result.get_ok (Submission_batch_id.of_string "submission-batch:v1:example")
  in
  let member sequence : Transition.member =
    { id = id sequence
    ; sequence
    ; transport = Queued
    ; operation = Save_block_operation
    ; plaintext_bytes = 8
    ; has_protected_wire = false
    ; baseline = None
    ; ordinal = None
    ; count = None
    ; observed_origin = None
    ; requires = []
    ; introduces = []
    }
  in
  let submitted ~count (row : Transition.member) : Transition.member =
    { row with
      transport = Submitted batch_id
    ; has_protected_wire = true
    ; baseline = Some (at 4)
    ; ordinal = Some (row.sequence - 1)
    ; count = Some count
    ; observed_origin = Some (at (4 + row.sequence))
    }
  in
  let first = member 1 in
  let second = member 2 in
  let frozen = submitted ~count:1 first in
  let definitive_members =
    [ { first with introduces = [ id 10 ] }
    ; { second with requires = [ id 10 ]; introduces = [ id 11 ] }
    ; member 3
    ; { (member 4) with requires = [ id 11 ] }
    ]
    |> List.map (submitted ~count:4)
  in
  let submission ?(queued_dependency_owners = []) members =
    Transition.Submission { members; queued_dependency_owners }
  in
  let batch ?(terminal = Ok None) members =
    Transition.Existing_batch { id = batch_id; members; terminal }
  in
  let checkpoint = at 6 in
  let config ?(checkpoint = checkpoint) ?(maximum_wire_bytes = 32) target
    : Transition.config
    =
    { checkpoint; checkpoint_checksum = "local"; maximum_wire_bytes; target }
  in
  let states =
    [ config (submission [ first; second ])
    ; config
        (submission
           ~queued_dependency_owners:[ second.id, [ first.id ] ]
           [ first; second ])
    ; config (submission ~queued_dependency_owners:[ second.id, [ first.id ] ] [ second ])
    ; config (submission [ first; { second with operation = Delete_blocks_operation } ])
    ; config ~maximum_wire_bytes:12 (submission [ first; second ])
    ; config
        ~checkpoint:(Result.get_ok (Server_cursor.of_int64 Int64.max_int))
        (submission [ first ])
    ; config (submission [ first; submitted ~count:2 second ])
    ; config (batch [ frozen ])
    ; config ~checkpoint:(at 5) (batch [ frozen ])
    ; config
        (batch [ { frozen with observed_origin = None; has_protected_wire = false } ])
    ; config
        (batch [ { frozen with transport = Accepted_pending_authoritative batch_id } ])
    ; config
        (batch
           [ { frozen with
               transport =
                 Stale_rejected_pending_authoritative { batch_id; through = at 7 }
             }
           ])
    ; config (batch definitive_members)
    ; config (batch [])
    ; config (batch ~terminal:(Error "receipt read failed") [ frozen ])
    ; config
        (batch
           ~terminal:
             (Ok
                (Some (Terminal_accepted { through = at 5; checksum = checksum "remote" })))
           [])
    ; config
        (batch
           ~terminal:
             (Ok
                (Some (Terminal_stale { through = at 7; executed_through = Some (at 5) })))
           [])
    ; config
        (batch
           ~terminal:
             (Ok (Some (Terminal_stale { through = at 7; executed_through = None })))
           [])
    ; config (batch ~terminal:(Ok (Some Terminal_proven_unexecuted)) [])
    ]
  in
  List.iter
    (fun config ->
       let state = Result.get_ok (Test.initial config) in
       QCheck.Test.make
         ~count:200
         ~name:(Test.show state)
         (Test.arb_input_event state)
         (fun event ->
            Test.precond state event && Test.postcond state event (Test.step state event))
       |> QCheck.Test.check_exn ~rand:(Random.State.make [| 0x4f5554 |]))
    states
;;

let () =
  Alcotest.run
    "outbox reducer"
    [ ( "durable transport evidence"
      , [ Alcotest.test_case
            "plans follow durable transport evidence"
            `Quick
            outbox_transport_plan_contract
        ] )
    ]
;;
