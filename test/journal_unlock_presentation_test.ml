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
  let submission =
    match (Core.state running.next).snapshot.unlock with
    | Unlock_running submission -> submission
    | _ -> failwith "Expected an active fixture submission"
  in
  let private_key = List.find_map (function
    | Core.Run (Core.Request (ticket, Core.Unlock_private_key _)) ->
      Some (Core.step running.next (Core.Runner_completed (Core.Completion (ticket, Ok ()))))
    | _ -> None) running.effects |> Option.get in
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
  scope, challenge, submission, presentable
;;

let owner, challenge, submission, presentable = fixture ()
let changed_account = { owner with account_generation = owner.account_generation + 1 }
let changed_generation = { owner with graph_generation = owner.graph_generation + 1 }
let different_graph = { owner with selected_graph = Some other_graph }
let wrong_password = "Wrong fixture password."
let preparation_failed = "Fixture preparation failed."
let rejected = "Unable to unlock the graph. Try again."

let scope_contains (scope : Machine.scope) (graph : Core.graph_scope) =
  scope.account_generation = graph.account.account_generation
  && scope.graph_generation = graph.graph_generation
  && scope.selected_graph = Some graph.graph_id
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

  let precond _ = function
    | Submission_rejected scope -> Option.is_some scope.selected_graph
    | Manager_updated _ | Password_submitted _ | Worker_terminated -> true
  ;;

  let unchanged state next =
    scope state = scope next
    && challenge_ready state = challenge_ready next
    && phase state = phase next
  ;;

  let check_rejection state next =
    if pending state
    then scope next = scope state && challenge_ready next = challenge_ready state
         && not (pending next) && error next = Some rejected
    else unchanged state next
  ;;

  let pending_for state challenge =
    match phase state with
    | Queued pending -> Core.equal_unlock_challenge challenge pending
    | Active pending ->
      Core.equal_unlock_challenge challenge (Core.unlock_submission_challenge pending)
    | _ -> false
  ;;

  let check_manager state next owner update =
    let belongs challenge = scope_contains owner (Core.unlock_challenge_scope challenge) in
    let advertised = Option.bind (Core.unlock_challenge update)
      (fun challenge -> if belongs challenge then Some challenge else None) in
    let expected_scope = scope next = Some owner in
    let expected_readiness = challenge_ready next = Option.is_some advertised in
    expected_scope && expected_readiness
    && (match update, phase next with
        | Unlock_challenge offered, _ when belongs offered ->
          if scope state = Some owner && pending_for state offered
          then phase next = phase state
          else (match phase next with
                | Waiting actual -> Core.equal_unlock_challenge offered actual
                | _ -> false)
        | Unlock_running running, Active actual ->
          belongs (Core.unlock_submission_challenge running)
          && Core.equal_unlock_submission running actual
          && (match phase state with
              | Complete receipt when scope state = Some owner ->
                not (Core.equal_unlock_submission running (Core.unlock_attached_submission receipt))
              | _ -> true)
        | Unlock_running running, Complete receipt ->
          phase next = phase state && scope state = Some owner
          && Core.equal_unlock_submission running (Core.unlock_attached_submission receipt)
        | Unlock_bootstrapping running, Downloading actual ->
          belongs (Core.unlock_submission_challenge running)
          && Core.equal_unlock_submission running actual
        | Unlock_presentable receipt, Complete actual ->
          scope_contains owner (Core.unlock_attached_scope receipt) && receipt = actual
        | Unlock_failed (Retry_password (offered, message)), Retry (actual, error) ->
          belongs offered && Core.equal_unlock_challenge offered actual && message = error
        | Unlock_failed (Retry_preparation message), Preparation_error error -> message = error
        | (Unlock_inactive | Unlock_cancelled _), Idle -> true
        | (Unlock_challenge offered | Unlock_failed (Retry_password (offered, _))), Idle ->
          not (belongs offered)
        | (Unlock_running running | Unlock_bootstrapping running), Idle ->
          not (belongs (Core.unlock_submission_challenge running))
        | Unlock_presentable receipt, Idle -> not (scope_contains owner (Core.unlock_attached_scope receipt))
        | _ -> false)
  ;;

  let postcond state event { next; effects } =
    match event, effects with
    | Password_submitted password, [ Send_password (sent_challenge, sent_password) ] ->
      challenge_ready state && not (pending state) && String.trim password <> ""
      && scope next = scope state && pending next && error next = None
      && sent_password = password
      && (match phase state, phase next with
          | (Waiting offered | Retry (offered, _)), Queued queued ->
            Core.equal_unlock_challenge offered queued
            && Core.equal_unlock_challenge offered sent_challenge
          | _ -> false)
    | Password_submitted password, [] ->
      (not (challenge_ready state) || pending state || String.trim password = "")
      && unchanged state next
    | Submission_rejected owner, [] ->
      if scope state = Some owner then check_rejection state next else unchanged state next
    | Worker_terminated, [] -> check_rejection state next
    | Manager_updated (owner, update), [] -> check_manager state next owner update
    | _ -> false
  ;;

  let arb_input_event state =
    let updates =
      [ Core.Unlock_challenge challenge
      ; Unlock_running submission
      ; Unlock_bootstrapping submission
      ; presentable
      ; Unlock_failed (Retry_password (challenge, wrong_password))
      ; Unlock_failed (Retry_preparation preparation_failed)
      ; Unlock_cancelled submission
      ; Unlock_inactive
      ]
      |> List.map (fun update -> Manager_updated (owner, update))
    in
    let stale_updates = [ changed_account; changed_generation; different_graph ]
      |> List.map (fun scope -> Manager_updated (scope, Unlock_challenge challenge)) in
    let rejection = Option.map (fun scope -> Submission_rejected scope) (scope state) in
    QCheck.oneof_list ~print:show_input_event
      (Option.to_list rejection @ updates @ stale_updates
       @ [ Password_submitted " synthetic password "
         ; Password_submitted " \t"
         ; Submission_rejected different_graph
         ; Worker_terminated
         ])
  ;;
end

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
  let submit = Machine.Password_submitted " synthetic password " in
  let running = Machine.Manager_updated (owner, Unlock_running submission) in
  let attached = Machine.Manager_updated (owner, presentable) in
  ignore (List.fold_left check_step initial
    [ prompt; submit; prompt; submit; Submission_rejected different_graph; running; prompt
    ; Worker_terminated; prompt; submit; Submission_rejected owner; submit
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
