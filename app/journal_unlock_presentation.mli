(** {1 TLDR}

    Reduce the Journal encryption-password prompt, submission, and recovery
    for the selected account and graph. State is process-local. The application
    owns the editable password field, worker requests and their completions. *)

module Unlock = Logseq_db_worker_lui.Logseq_db_worker_lui_service.Unlock

type scope =
  { account_generation : int
  ; graph_generation : int
  ; selected_graph : Logseq_db_types.Graph_types.Uuid.t option
  }

type t

type input_event =
  | Manager_updated of scope * Unlock.unlock_phase
  | Password_submitted of Unlock.unlock_challenge * string
  | Submission_rejected of scope * Unlock.unlock_challenge
  | Worker_terminated

type output_instruction = private
  | Send_password of Unlock.unlock_challenge * string

type config = unit
type init_error = |

include Stm_spec.S
  with type t := t
   and type input_event := input_event
   and type output_instruction := output_instruction
   and type config := config
   and type init_error := init_error

(** {1 Minimal usage example}

    After stepping the initial manager update, the caller can step a password
    submission. Install the next state and clear the editable field before
    sending the request. The caller supplies [clear_password] and [send] and
    reports rejection as a later serialized event.
    {[
      let state = ref (Result.get_ok (initial ())) in
      let update = step !state (Manager_updated (manager_scope, manager_phase)) in
      state := update.next;
      Option.iter (fun challenge ->
        let submission = step !state (Password_submitted (challenge, password)) in
        state := submission.next;
        if submission.effects <> [] then clear_password ();
        List.iter (function Send_password (challenge, password) ->
          send challenge password) submission.effects) (advertised_challenge !state)
    ]} *)

(** {1 Lifecycle and recovery}

    A manager update replaces previous presentation state when the account or
    graph scope changes. Challenges, submissions and receipts are accepted
    only for the updated scope. A repeated challenge preserves a queued or
    active submission for that challenge. A running update for a completed
    submission preserves its receipt.

    Capture the challenge when the user submits. A submission must match the
    challenge still advertised at step time and have a nonblank password.
    Pending submissions suppress duplicates. An admitted submission sends the
    original password. No password is retained in the state or in diagnostics.

    A rejection releases the pending submission to retry only when both its
    scope and challenge match. A worker termination also releases pending.
    The manager advertises a fresh challenge after a password failure. A
    repeated failure for the pending challenge leaves that attempt pending.
    Manager cancellation or an inactive phase clears the prompt. *)

(** {1 Observation and helpers} *)

type phase = private
  | Idle
  | Waiting of Unlock.unlock_challenge
  | Queued of Unlock.unlock_challenge
  | Active of Unlock.unlock_submission
  | Downloading of Unlock.unlock_submission
  | Retry of Unlock.unlock_challenge * string
  | Preparation_error of string
  | Complete of Unlock.unlock_attached

val scope : t -> scope option
val phase : t -> phase
val pending : t -> bool
val advertised_challenge : t -> Unlock.unlock_challenge option
val challenge_ready : t -> bool
val error : t -> string option

(** Supply representative manager updates using opaque evidence from the sync
    reducer. The generator also uses the current phase to exercise repeated
    challenges, duplicate submissions, rejection and late running updates.
    The contract checks observable state and requested effects without
    interpreting the effects. *)
module Test (_ : sig
  val manager_updates : (scope * Unlock.unlock_phase) list
end) :
  Stm_spec.TEST
    with type t = t
     and type input_event = input_event
     and type output_instruction = output_instruction
     and type transition = transition
     and type config = config
     and type init_error = init_error
