(** The database owns physical leases and filesystem operations. Namespace
    commit can succeed before durable confirmation. Install [next] before
    interpreting effects and drain queued completions in order before reusing
    the handle. *)

module type Mirror = sig
  type generation
  type receipt
  type error

  val equal_generation : generation -> generation -> bool
  val stale : error
end

module Make (Mirror : Mirror) : sig
  open Mirror

  type lease =
    | Held
    | Released

  type config =
    | Canonical of generation
    | Legacy_cancelled of lease
    | Recovered of receipt

  type input_event =
    | Commit_requested of receipt option
    | Canonical_checked of generation option
    | Rename_finished of (receipt, error) result
    | Confirmation_finished of bool
    | Cancel_requested
    | Release_finished of (unit, string) result

  type output_instruction =
    | Check_canonical
    | Rename_canonical
    | Confirm of receipt * [ `After_rename | `Replay ]
    | Collect_retired
    | Warn_confirmation_pending
    | Release_lease of [ `Checked | `Best_effort ]
    | Commit_result of (receipt, error) result
    | Cancel_result of (unit, string) result

  type phase =
    | Idle
    | Checking_canonical
    | Renaming
    | Confirming
    | Releasing

  type t
  type init_error = |

  include
    Stm_spec.S
    with type t := t
     and type config := config
     and type init_error := init_error
     and type input_event := input_event
     and type output_instruction := output_instruction

  (**
    Each state belongs to one prepared retirement. [Canonical] requires the
    live lease and a written pending receipt. [Legacy_cancelled] grants no rename
    authority, even if it owns a lease that still needs release. [Recovered]
    requires a durably confirmed receipt and owns no lease.

    A [Commit_requested] may carry a verified committed receipt for this exact
    retirement. With no previous commit evidence, a live lease and a matching
    [Canonical_checked] generation are both required to authorize a rename.
    An unsuccessful rename keeps the preparation available. A successful rename
    spends the authority and requests best-effort release before confirmation.
    A checked release failure preserves the existing lease and authority.
    Durable confirmation is sticky and only successful confirmation requests
    collection. The interpreter completes one operation synchronously before
    dispatching another, with completions in instruction order. Completions
    outside their expected phase leave the state and instructions unchanged. *)

  val is_durable : t -> bool
  val phase : t -> phase

  (**
      The generator uses the supplied fixtures and current phase. The
      postcondition checks instruction authority, the returned receipt, and
      the next state's lease and durability without running [step]. Supply
      [different_generation] for mismatching the given live generation. *)
  module Test (_ : sig
      val different_generation : generation -> generation
      val renamed_receipt : receipt
      val observed_receipt : receipt
      val rename_error : error
      val equal_receipt : receipt -> receipt -> bool
      val equal_error : error -> error -> bool
    end) :
    Stm_spec.TEST
    with type t = t
     and type config = config
     and type init_error = init_error
     and type input_event = input_event
     and type output_instruction = output_instruction
     and type transition = transition
end
