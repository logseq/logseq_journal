open Logseq_overlay_db.Types
module Transition = Logseq_overlay_db__logseq_overlay_db_impl__Transition
module Test = Transition.Test

let server_cursor value = Server_cursor.of_int64 (Int64.of_int value) |> Result.get_ok
let checksum value = Checksum.of_string ("checksum:v1:" ^ value) |> Result.get_ok

let checked state event =
  let result = Test.step state event in
  Alcotest.(check bool)
    (Test.show_input_event event)
    true
    (Test.precond state event && Test.postcond state event result);
  result
;;

let begin_request state request =
  checked state (Begin { request; database_closed = false; token_matches = true })
;;

let commit_request state =
  checked state (Commit_requested { owner_matches = true; database_closed = false })
;;

let check_generated state =
  QCheck.Test.make
    ~count:30
    ~name:(Test.show state)
    (Test.arb_input_event state)
    (fun event ->
       Test.precond state event && Test.postcond state event (Test.step state event))
  |> QCheck.Test.check_exn ~rand:(Random.State.make [| 0x4f5554 |])
;;

let outbox_transport_contract () =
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
  let submission members = Transition.Submission members in
  let batch ?(terminal = Ok None) members =
    Transition.Existing_batch { id = batch_id; members; terminal }
  in
  let checkpoint = at 6 in
  let config ?(checkpoint = checkpoint) ?(maximum_wire_bytes = 32) transition =
    ( { Transition.checkpoint
      ; checkpoint_checksum = "local"
      ; maximum_wire_bytes
      ; revision = 12
      }
    , transition )
  in
  let scenarios =
    [ config (submission [ first; second ])
    ; config (submission [ second ])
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
    (fun (config, target) ->
       let state = Result.get_ok (Test.initial config) in
       check_generated state;
       QCheck.Test.make
         ~count:200
         ~name:(Test.show state)
         (Test.arb_request config target)
         (fun request ->
            let admitted = begin_request state request in
            (match admitted.effects with
             | [ Capture_evidence ] ->
               let target =
                 match request, target with
                 | Submit_group ids, Transition.Submission members ->
                   let selected =
                     List.filter_map
                       (fun id ->
                          List.find_opt
                            (fun member ->
                               Transition.Graph.Uuid.equal id member.Transition.id)
                            members)
                       ids
                   in
                   Transition.Submission selected
                 | _ -> target
               in
               let captured = checked admitted.next (Captured target) in
               (match captured.effects with
                | [ Check_dependencies ] -> check_generated captured.next
                | [ Apply _ ] ->
                  check_generated captured.next;
                  check_generated (commit_request captured.next).next
                | _ -> ())
             | _ -> ());
            true)
       |> QCheck.Test.check_exn ~rand:(Random.State.make [| 0x4f5554 |]))
    scenarios;
  let config, durable = config (batch [ frozen ]) in
  let check_batch label config request members expected =
    let state = Result.get_ok (Test.initial config) in
    let admitted = begin_request state request in
    let event = Transition.Captured (batch members) in
    let result = Test.step admitted.next event in
    Alcotest.(check bool) (label ^ " effect") true (expected result.effects);
    Alcotest.(check bool)
      (label ^ " contract")
      true
      (Test.precond admitted.next event && Test.postcond admitted.next event result)
  in
  let denied = function
    | [ Transition.Deny (Outbox_transition_invalid _) ] -> true
    | _ -> false
  in
  let current =
    { config with checkpoint = at 3; checkpoint_checksum = "checksum:v1:current" }
  in
  let barrier = { through = at 3; checksum = checksum current.checkpoint_checksum } in
  check_batch
    "nested acceptance checksum"
    current
    (Accept_group { batch_id; barrier })
    [ { frozen with
        baseline = Some (at 1)
      ; count = Some 3
      ; observed_origin = Some (at 2)
      }
    ]
    denied;
  let partition =
    { accepted_prefix = []
    ; failed_member = Some first.id
    ; unexecuted_suffix = [ second.id ]
    ; acceptance_barrier = None
    ; missing_uuids = []
    ; diagnostics = []
    }
  in
  check_batch
    "dependent suffix with tied sequences"
    config
    (Reject_group
       { batch_id; resolution = Definitive { reason = Missing_dependencies; partition } })
    [ { (submitted ~count:2 first) with introduces = [ id 10 ] }
    ; { (submitted ~count:2 second) with sequence = first.sequence; requires = [ id 10 ] }
    ]
    (function
      | [ Apply (Reject_definitive { accepted = []; blocked; resend = []; _ }) ] ->
        blocked = [ first.id; second.id ]
      | _ -> false);
  let other = Result.get_ok (Submission_batch_id.of_string "submission-batch:v1:other") in
  check_batch
    "cross-batch retry"
    config
    (Retry_group batch_id)
    [ { frozen with transport = Submitted other } ]
    denied;
  let prepare_retry config =
    let state = Result.get_ok (Test.initial config) in
    let admitted = begin_request state (Retry_group batch_id) in
    let captured = checked admitted.next (Captured durable) in
    match captured.effects with
    | [ Apply (Retry id) ] when Submission_batch_id.equal id batch_id -> captured.next
    | _ -> Alcotest.fail "expected retry of the same frozen batch"
  in
  let revision = config.revision in
  let first_preparation = prepare_retry config in
  let validating = (commit_request first_preparation).next in
  let invalid =
    checked
      validating
      (Commit_checked
         { revision = revision + 1; validation = Error Outbox_crypto_unexpected })
  in
  let validating = (commit_request invalid.next).next in
  let stale =
    checked validating (Commit_checked { revision = revision + 1; validation = Ok () })
  in
  (match stale.effects with
   | [ Deny Outbox_commit_token_conflict ] -> ()
   | _ -> Alcotest.fail "expected a stale commit denial");
  (* A stale database revision cannot become current again. Reprepare with the
     current revision before retrying the same durable batch. *)
  let config = { config with revision = revision + 1 } in
  let start_write prepared =
    let validating = (commit_request prepared).next in
    let result =
      checked
        validating
        (Commit_checked { revision = config.revision; validation = Ok () })
    in
    (match result.effects with
     | [ Write ] -> ()
     | _ -> Alcotest.fail "expected a durable write");
    result.next
  in
  let writing = start_write (prepare_retry config) in
  check_generated writing;
  let failed = checked writing (Persistence_finished (Error "disk write failed")) in
  (match (commit_request failed.next).effects with
   | [ Deny Outbox_preparation_consumed ] -> ()
   | _ -> Alcotest.fail "failed writes consume their preparation");
  let writing = start_write (prepare_retry config) in
  let completed = checked writing (Persistence_finished (Ok ())) in
  (match completed.effects with
   | [ Publish_commit ] -> ()
   | _ -> Alcotest.fail "successful retry must publish");
  check_generated completed.next
;;

let () =
  Alcotest.run
    "outbox reducer"
    [ ( "durable transport evidence"
      , [ Alcotest.test_case
            "transport follows durable evidence through commit and retry"
            `Quick
            outbox_transport_contract
        ] )
    ]
;;
