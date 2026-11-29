module Machine = Journal_unlock_presentation
module Core = Logseq_sync_pure_reducer.Core

let graph_id =
  Logseq_db_types.Graph_types.Uuid.of_string "11111111-1111-4111-8111-111111111111"
  |> Result.get_ok
;;

let other_graph =
  Logseq_db_types.Graph_types.Uuid.of_string "22222222-2222-4222-8222-222222222222"
  |> Result.get_ok
;;

let wrong_password = "Wrong fixture password."

let fail_password (running : Core.transition) =
  List.find_map (function
    | Core.Run (Core.Request (ticket, Core.Unlock_private_key _)) ->
      Some (Core.step running.next
        (Core.Runner_completed (Core.Completion (ticket, Error (Core.Effect_failed wrong_password)))))
    | _ -> None) running.effects |> Option.get
;;

let fixture () =
  let prompt = Unlock_test_fixture.synthetic_unlock_prompt graph_id in
  let challenge = Core.unlock_challenge (Core.state prompt.next).snapshot.unlock |> Option.get in
  let graph = Core.unlock_challenge_scope challenge in
  let scope : Machine.scope =
    { account_generation = graph.account.account_generation
    ; graph_generation = graph.graph_generation
    ; selected_graph = Some graph.graph_id
    }
  in
  let running = Core.step prompt.next (Core.E2ee_password_submitted (challenge, "synthetic")) in
  let failed = fail_password running in
  let failure = (Core.state failed.next).snapshot.unlock in
  let retry = Core.unlock_challenge failure |> Option.get in
  let retried = Core.step failed.next (Core.E2ee_password_submitted (retry, "synthetic")) in
  let failed_again = fail_password retried in
  let second_failure = (Core.state failed_again.next).snapshot.unlock in
  let submission =
    match (Core.state running.next).snapshot.unlock with
    | Unlock_running submission -> submission
    | _ -> failwith "Expected an active fixture submission"
  in
  let private_key = List.find_map (function
    | Core.Run (Core.Request (ticket, Core.Unlock_private_key _)) ->
      Some (Core.step running.next (Core.Runner_completed (Core.Completion (ticket, Ok ()))))
    | _ -> None) running.effects |> Option.get in
  let replacement = Unlock_test_fixture.replace_prompt_after_graph_key_failure private_key in
  if Core.equal_unlock_challenge challenge replacement
     || Core.unlock_challenge_scope challenge <> Core.unlock_challenge_scope replacement
  then failwith "Expected a replacement challenge in the same graph scope";
  let graph_key = List.find_map (function
    | Core.Run (Core.Request (ticket, Core.Fetch_and_unlock_graph_key request)) ->
      let handle = Core.graph_key_handle ~id:"synthetic-key" ~scope:request.scope in
      Some (Core.step private_key.next (Core.Runner_completed (Core.Completion (ticket, Ok handle))))
    | _ -> None) private_key.effects |> Option.get in
  let attach = List.find_map (function
    | Core.Delegate (Core.Attach_graph request) -> Some request
    | _ -> None) graph_key.effects |> Option.get in
  let token = Logseq_overlay_db.Types.sync_token_of_string "sync-token:v1:synthetic-unlock"
    |> Result.get_ok in
  let cursor = Logseq_db_types.Server_cursor.of_int64 51L |> Result.get_ok in
  let sync = Logseq_overlay_db.Types.sync_view ~token ~checkpoint:cursor ~submissions:[] in
  let attached = Core.step graph_key.next (Core.Graph_attached { scope = attach.scope; sync }) in
  let presentable = (Core.state attached.next).snapshot.unlock in
  (match presentable with Unlock_presentable _ -> () | _ -> failwith "Expected an attachment receipt");
  scope, challenge, replacement, submission, presentable, (retry, failure, second_failure)
;;

let owner, challenge, replacement, submission, presentable, (retry, failure, second_failure) = fixture ()
let changed_account = { owner with account_generation = owner.account_generation + 1 }
let changed_generation = { owner with graph_generation = owner.graph_generation + 1 }
let different_graph = { owner with selected_graph = Some other_graph }
let preparation_failed = "Fixture preparation failed."

module Contract = Machine.Test (struct
  let manager_updates =
    List.map (fun update -> owner, update)
      [ Core.Unlock_challenge challenge
      ; Unlock_challenge replacement
      ; Unlock_running submission
      ; Unlock_bootstrapping submission
      ; presentable
      ; failure
      ; second_failure
      ; Unlock_failed (Retry_preparation preparation_failed)
      ; Unlock_cancelled submission
      ; Unlock_inactive
      ]
    @ List.map
        (fun scope -> scope, Core.Unlock_challenge challenge)
        [ changed_account; changed_generation; different_graph ]
  ;;
end)

let check_step state event =
  let transition = Contract.step state event in
  if not (Contract.precond state event && Contract.postcond state event transition)
  then failwith (Printf.sprintf "%s + %s -> %s"
    (Machine.show state) (Machine.show_input_event event) (Machine.show transition.next));
  transition.next
;;

let () =
  let initial = Result.get_ok (Contract.initial ()) in
  let prompt = Machine.Manager_updated (owner, Unlock_challenge challenge) in
  let submit = Machine.Password_submitted (challenge, " synthetic password ") in
  let running = Machine.Manager_updated (owner, Unlock_running submission) in
  let attached = Machine.Manager_updated (owner, presentable) in
  let replacement_prompt = Machine.Manager_updated (owner, Unlock_challenge replacement) in
  let submit_replacement = Machine.Password_submitted (replacement, " synthetic password ") in
  let previous_failure = Machine.Manager_updated (owner, failure) in
  let retried = List.fold_left check_step initial
    [ prompt; submit; running; previous_failure; Password_submitted (retry, "synthetic") ] in
  let after_replay = check_step retried previous_failure in
  if not (Machine.pending after_replay)
  then failwith "The previous password failure released its queued retry";
  let after_failure = check_step after_replay (Manager_updated (owner, second_failure)) in
  if Machine.pending after_failure || Machine.error after_failure <> Some wrong_password
  then failwith "A new password failure must release a queued retry without a running snapshot";
  let obsolete_submit = check_step after_failure (Password_submitted (retry, "synthetic")) in
  if Machine.pending obsolete_submit
  then failwith "The failed attempt's submit action survived its replacement challenge";
  let before_rejection = List.fold_left check_step initial
    [ prompt; submit; replacement_prompt; submit; submit_replacement ] in
  let after_rejection = check_step before_rejection (Submission_rejected (owner, challenge)) in
  if not (Machine.pending after_rejection)
  then failwith "A rejected submission from the previous challenge released the replacement";
  ignore (check_step after_rejection (Submission_rejected (owner, replacement)));
  ignore (List.fold_left check_step initial
    [ prompt; submit; prompt; submit; Submission_rejected (different_graph, challenge); running; prompt
    ; Worker_terminated; prompt; submit; Submission_rejected (owner, challenge); submit
    ; running; attached; running; Manager_updated (changed_account, Unlock_challenge challenge)
    ; submit; Manager_updated (owner, Unlock_cancelled submission)
    ]);
  let test = QCheck.Test.make ~name:"scoped unlock event traces" ~count:200 QCheck.int (fun seed ->
    let rand = Random.State.make [|seed|] in
    let rec run state remaining =
      if remaining = 0 then true
      else
        let arbitrary = Contract.arb_input_event state in
        let event = QCheck.Gen.generate1 ~rand arbitrary.gen in
        run (check_step state event) (remaining - 1)
    in
    run initial 40) in
  QCheck.Test.check_exn ~rand:(Random.State.make [| 0xE2EE |]) test
;;
