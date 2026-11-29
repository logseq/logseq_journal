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
  | Password_submitted of string
  | Submission_rejected of scope
  | Worker_terminated

type output_instruction = Send_password of Unlock.unlock_challenge * string
type config = unit
type init_error = |
type transition = { next : t; effects : output_instruction list }

let initial () = Ok { scope = None; advertised_challenge = None; phase = Idle }
let scope state = state.scope
let phase state = state.phase
let challenge_ready state = Option.is_some state.advertised_challenge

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
    Retry (challenge, message)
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
  | Password_submitted password ->
    (match state.advertised_challenge with
     | Some challenge when not (pending state) && String.trim password <> "" ->
       { next = { state with phase = Queued challenge }
       ; effects = [ Send_password (challenge, password) ]
       }
     | None | Some _ -> without_effects state)
  | Submission_rejected scope ->
    without_effects (if Option.exists (same_scope scope) state.scope then reject state else state)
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
