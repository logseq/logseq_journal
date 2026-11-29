module Session = Logseq_db_storage.Storage_session
module Machine = Session.Machine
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

module Contract :
  Stm_spec.TEST
  with type t = Machine.t
   and type input_event = Machine.input_event
   and type output_instruction = Machine.output_instruction
   and type config = Machine.config
   and type init_error = Machine.init_error
   and type transition = Machine.transition = struct
  include Machine

  let precond state event =
    match state, event with
    | _, Requested _
    | Open, (Staging_failed _ | Write_completed _ | Close_completed _)
    | Fatal_state _, Close_completed _ -> true
    | _ -> false
  ;;

  let both_close_errors checkpoint release result =
    let as_close_code = Diagnostic.of_source ~operation:"closeDatabase" ~reason:"closeFailed" in
    let expected_code source = Diagnostic.code (as_close_code source) in
    match result with
    | Error (Session.Persistence_failed report) ->
      (match Diagnostic.decode report with
       | Some primary ->
         Diagnostic.code primary = expected_code checkpoint
         && Option.map Diagnostic.code (Diagnostic.related primary)
            = Some (expected_code release)
       | None -> false)
    | _ -> false
  ;;

  let postcond state event { next; effects } =
    let retains expected = next = state && effects = expected in
    let returns result = retains [ Return result ] in
    let rejects error = returns (Error error) in
    match event with
    | Requested request ->
      (match state, request with
       | Closed_state, _ -> rejects Session.Closed
       | (Open | Fatal_state _), Close -> retains [ Checkpoint_and_close ]
       | Fatal_state message, _ -> rejects (Session.Fatal message)
       | Open, Stage -> retains [ Stage_transaction ]
       | Open, Commit_staged Fresh -> retains [ Consume_stage_and_write ]
       | Open, Commit_staged Consumed -> rejects Session.Already_consumed
       | Open, Write -> retains [ Write_durably ]
       | Open, Read -> retains [ Read_session ])
    | Staging_failed (Begin_rejected message) -> rejects (Session.Stage_failed message)
    | Staging_failed (Finish_rejected message | Raised_during_stage message) ->
      retains [ Abort_staging; Return (Error (Session.Stage_failed message)) ]
    | Write_completed (Ok ()) -> returns (Ok ())
    | Write_completed (Error message) ->
      (match next with
       | Fatal_state fatal ->
         fatal = message && effects = [ Return (Error (Session.Persistence_failed message)) ]
       | Open | Closed_state -> false)
    | Close_completed { checkpoint; release } ->
      (match next, effects with
       | Closed_state, [ Return result ] ->
         (match checkpoint, release with
          | Ok (), Ok () -> result = Ok ()
          | Error message, Ok () | Ok (), Error message ->
            result = Error (Session.Persistence_failed message)
          | Error checkpoint, Error release -> both_close_errors checkpoint release result)
       | _ -> false)
  ;;

  let arb_input_event state =
    QCheck.oneof_list ~print:show_input_event (List.filter (precond state) events)
  ;;
end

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
