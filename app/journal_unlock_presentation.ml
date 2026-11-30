module Unlock = Logseq_db_worker_lui.Logseq_db_worker_lui_service.Unlock
module Uuid = Logseq_db_types.Graph_types.Uuid

type scope =
  { account_generation : int
  ; graph_generation : int
  ; selected_graph : Uuid.t option
  }

type phase =
  | Idle
  | Waiting of Unlock.unlock_challenge
  | Queued of Unlock.unlock_challenge
  | Active of Unlock.unlock_submission
  | Downloading of Unlock.unlock_submission
  | Retry of Unlock.unlock_challenge * string
  | Preparation_error of string
  | Complete of Unlock.unlock_attached

type t =
  { scope : scope option
  ; advertised_challenge : Unlock.unlock_challenge option
  ; phase : phase
  }

type input_event =
  | Manager_updated of scope * Unlock.unlock_phase
  | Password_submitted of Unlock.unlock_challenge * string
  | Submission_rejected of scope * Unlock.unlock_challenge
  | Worker_terminated

type output_instruction = Send_password of Unlock.unlock_challenge * string
type config = unit
type init_error = |
type transition = { next : t; effects : output_instruction list }

let initial () = Ok { scope = None; advertised_challenge = None; phase = Idle }
let scope state = state.scope
let phase state = state.phase
let advertised_challenge state = state.advertised_challenge
let challenge_ready state = Option.is_some (advertised_challenge state)

let pending state =
  match state.phase with
  | Queued _ | Active _ -> true
  | Idle | Waiting _ | Downloading _ | Retry _ | Preparation_error _ | Complete _ -> false
;;

let error state =
  match state.phase with
  | Retry (_, message) | Preparation_error message -> Some message
  | Idle | Waiting _ | Queued _ | Active _ | Downloading _ | Complete _ -> None
;;

let same_scope left right =
  left.account_generation = right.account_generation
  && left.graph_generation = right.graph_generation
  && Option.equal Uuid.equal left.selected_graph right.selected_graph
;;

let owns_graph scope (graph : Unlock.graph_scope) =
  scope.account_generation = graph.account.account_generation
  && scope.graph_generation = graph.graph_generation
  && Option.exists (Uuid.equal graph.graph_id) scope.selected_graph
;;

let owns_challenge scope challenge = owns_graph scope (Unlock.unlock_challenge_scope challenge)
let submission_challenge = Unlock.unlock_submission_challenge

let pending_challenge = function
  | Queued challenge -> Some challenge
  | Active submission -> Some (submission_challenge submission)
  | Idle | Waiting _ | Downloading _ | Retry _ | Preparation_error _ | Complete _ -> None
;;

let manager_phase scope previous = function
  | Unlock.Unlock_challenge challenge when owns_challenge scope challenge ->
    if Option.exists (Unlock.equal_unlock_challenge challenge) (pending_challenge previous)
    then previous
    else Waiting challenge
  | Unlock_running submission when owns_challenge scope (submission_challenge submission) ->
    (match previous with
     | Complete receipt
       when Unlock.equal_unlock_submission submission (Unlock.unlock_attached_submission receipt) ->
       previous
     | _ -> Active submission)
  | Unlock_bootstrapping submission when owns_challenge scope (submission_challenge submission) ->
    Downloading submission
  | Unlock_presentable receipt when owns_graph scope (Unlock.unlock_attached_scope receipt) ->
    Complete receipt
  | Unlock_failed (Retry_password (challenge, message)) when owns_challenge scope challenge ->
    (* A fresh password failure advertises a new challenge, even if the
       worker coalesced away its running snapshot. *)
    if Option.exists (Unlock.equal_unlock_challenge challenge) (pending_challenge previous)
    then previous
    else Retry (challenge, message)
  | Unlock_failed (Retry_preparation message) -> Preparation_error message
  | Unlock_inactive | Unlock_cancelled _ | Unlock_challenge _ | Unlock_running _
  | Unlock_bootstrapping _ | Unlock_presentable _ | Unlock_failed (Retry_password _) -> Idle
;;

let without_effects next = { next; effects = [] }

let reject state =
  match pending_challenge state.phase with
  | Some challenge ->
    { state with phase = Retry (challenge, "Unable to unlock the graph. Try again.") }
  | None -> state
;;

let step state = function
  | Manager_updated (scope, unlock) ->
    let previous = if Option.exists (same_scope scope) state.scope then state.phase else Idle in
    let advertised_challenge =
      match Unlock.unlock_challenge unlock with
      | Some challenge when owns_challenge scope challenge -> Some challenge
      | None | Some _ -> None
    in
    without_effects
      { scope = Some scope; advertised_challenge; phase = manager_phase scope previous unlock }
  | Password_submitted (challenge, password) ->
    (match advertised_challenge state with
     | Some current
       when Unlock.equal_unlock_challenge challenge current
            && not (pending state) && String.trim password <> "" ->
       { next = { state with phase = Queued challenge }
       ; effects = [ Send_password (challenge, password) ]
       }
     | None | Some _ -> without_effects state)
  | Submission_rejected (scope, challenge) ->
    let matches =
      Option.exists (same_scope scope) state.scope
      && Option.exists (Unlock.equal_unlock_challenge challenge) (pending_challenge state.phase)
    in
    without_effects (if matches then reject state else state)
  | Worker_terminated -> without_effects (reject state)
;;

let show_input_event = function
  | Manager_updated _ -> "Manager_updated"
  | Password_submitted _ -> "Password_submitted"
  | Submission_rejected _ -> "Submission_rejected"
  | Worker_terminated -> "Worker_terminated"
;;

let show state =
  match state.phase with
  | Idle -> "Idle"
  | Waiting _ -> "Waiting"
  | Queued _ -> "Queued"
  | Active _ -> "Active"
  | Downloading _ -> "Downloading"
  | Retry _ -> "Retry"
  | Preparation_error _ -> "Preparation_error"
  | Complete _ -> "Complete"
;;


module Test (Fixture : sig
  val manager_updates : (scope * Unlock.unlock_phase) list
end) = struct
  type nonrec t = t
  type nonrec input_event = input_event
  type nonrec output_instruction = output_instruction
  type nonrec transition = transition = { next : t; effects : output_instruction list }
  type nonrec config = config
  type nonrec init_error = init_error

  let initial = initial
  let step = step
  let show_input_event = show_input_event
  let show = show

  let scope_contains (scope : scope) (graph : Unlock.graph_scope) =
    scope.account_generation = graph.account.account_generation
    && scope.graph_generation = graph.graph_generation
    && scope.selected_graph = Some graph.graph_id
  ;;

  let precond _ = function
    | Submission_rejected (scope, _) -> Option.is_some scope.selected_graph
    | Manager_updated _ | Password_submitted _ | Worker_terminated -> true
  ;;

  let unchanged state next =
    scope state = scope next
    && challenge_ready state = challenge_ready next
    && phase state = phase next
  ;;

  let pending_for state challenge =
    match phase state with
    | Queued pending -> Unlock.equal_unlock_challenge challenge pending
    | Active pending ->
      Unlock.equal_unlock_challenge challenge (Unlock.unlock_submission_challenge pending)
    | _ -> false
  ;;

  let check_rejection state next =
    if pending state then
      scope next = scope state && challenge_ready next = challenge_ready state
      && (match phase next with
          | Retry (challenge, message) ->
            pending_for state challenge && message = "Unable to unlock the graph. Try again."
          | _ -> false)
    else unchanged state next
  ;;

  let check_manager state next owner update =
    let belongs challenge = scope_contains owner (Unlock.unlock_challenge_scope challenge) in
    let advertised = Option.bind (Unlock.unlock_challenge update)
      (fun challenge -> if belongs challenge then Some challenge else None) in
    let expected_scope = scope next = Some owner in
    let expected_readiness = challenge_ready next = Option.is_some advertised in
    expected_scope && expected_readiness
    && (match update, phase next with
        | Unlock_challenge offered, _ when belongs offered ->
          if scope state = Some owner && pending_for state offered
          then phase next = phase state
          else (match phase next with
                | Waiting actual -> Unlock.equal_unlock_challenge offered actual
                | _ -> false)
        | Unlock_running running, Active actual ->
          belongs (Unlock.unlock_submission_challenge running)
          && Unlock.equal_unlock_submission running actual
          && (match phase state with
              | Complete receipt when scope state = Some owner ->
                not (Unlock.equal_unlock_submission running (Unlock.unlock_attached_submission receipt))
              | _ -> true)
        | Unlock_running running, Complete receipt ->
          phase next = phase state && scope state = Some owner
          && Unlock.equal_unlock_submission running (Unlock.unlock_attached_submission receipt)
        | Unlock_bootstrapping running, Downloading actual ->
          belongs (Unlock.unlock_submission_challenge running)
          && Unlock.equal_unlock_submission running actual
        | Unlock_presentable receipt, Complete actual ->
          scope_contains owner (Unlock.unlock_attached_scope receipt) && receipt = actual
        | Unlock_failed (Retry_password (offered, message)), _ when belongs offered ->
          if scope state = Some owner && pending_for state offered
          then phase next = phase state
          else (match phase next with
                | Retry (actual, error) -> Unlock.equal_unlock_challenge offered actual && message = error
                | _ -> false)
        | Unlock_failed (Retry_preparation message), Preparation_error error -> message = error
        | (Unlock_inactive | Unlock_cancelled _), Idle -> true
        | (Unlock_challenge offered | Unlock_failed (Retry_password (offered, _))), Idle ->
          not (belongs offered)
        | (Unlock_running running | Unlock_bootstrapping running), Idle ->
          not (belongs (Unlock.unlock_submission_challenge running))
        | Unlock_presentable receipt, Idle -> not (scope_contains owner (Unlock.unlock_attached_scope receipt))
        | _ -> false)
  ;;

  let accepts_password state challenge password =
    not (pending state) && String.trim password <> ""
    && Option.exists (Unlock.equal_unlock_challenge challenge) (advertised_challenge state)
  ;;

  let postcond state event { next; effects } =
    match event, effects with
    | Password_submitted (challenge, password), [ Send_password (sent_challenge, sent_password) ] ->
      accepts_password state challenge password
      && scope next = scope state && pending next && error next = None
      && sent_password = password
      && (match phase state, phase next with
          | (Waiting offered | Retry (offered, _)), Queued queued ->
            Unlock.equal_unlock_challenge offered queued
            && Unlock.equal_unlock_challenge offered sent_challenge
          | _ -> false)
    | Password_submitted (challenge, password), [] ->
      not (accepts_password state challenge password) && unchanged state next
    | Submission_rejected (owner, challenge), [] ->
      if scope state = Some owner && pending_for state challenge
      then check_rejection state next else unchanged state next
    | Worker_terminated, [] -> check_rejection state next
    | Manager_updated (owner, update), [] -> check_manager state next owner update
    | _ -> false
  ;;

  let password_inputs challenge =
    [ Password_submitted (challenge, " synthetic password ")
    ; Password_submitted (challenge, " \t")
    ]
  ;;

  let supplied_inputs =
    List.concat_map (fun (scope, update) ->
      let observed = Manager_updated (scope, update) in
      match Unlock.unlock_challenge update with
      | Some challenge -> observed :: Submission_rejected (scope, challenge) :: password_inputs challenge
      | None -> [ observed ]) Fixture.manager_updates
  ;;

  let follow_ups state owner =
    let advertise challenge = Manager_updated (owner, Unlock.Unlock_challenge challenge) in
    let pending_inputs challenge =
      Submission_rejected (owner, challenge) :: advertise challenge :: password_inputs challenge
    in
    match phase state with
    | Waiting challenge | Retry (challenge, _) -> advertise challenge :: password_inputs challenge
    | Queued challenge -> pending_inputs challenge
    | Active submission -> pending_inputs (Unlock.unlock_submission_challenge submission)
    | Downloading submission -> [ Manager_updated (owner, Unlock_cancelled submission) ]
    | Complete receipt ->
      [ Manager_updated (owner, Unlock_running (Unlock.unlock_attached_submission receipt)) ]
    | Preparation_error _ | Idle -> [ Manager_updated (owner, Unlock_inactive) ]
  ;;

  let arb_input_event state =
    let follow_ups = Option.fold ~none:[] ~some:(follow_ups state) (scope state) in
    let events = Worker_terminated :: (follow_ups @ supplied_inputs) |> List.filter (precond state) in
    QCheck.oneof_list ~print:show_input_event events
  ;;
end
