(** {1 TLDR}

    Admissible events and transition checks for the production mirror deletion
    reducer instantiated with synthetic generations, receipts and errors. *)

type generation =
  | Original
  | Replacement

type receipt =
  | Original_receipt
  | Observed_receipt

type error =
  | Stale
  | Rename_failed

module Machine : module type of Logseq_overlay_db_mirror_deletion.Mirror_deletion.Make (struct
    type nonrec generation = generation
    type nonrec receipt = receipt
    type nonrec error = error

    let equal_generation = ( = )
    let stale = Stale
  end)

include
  Stm_spec.TEST
  with type t = Machine.t
   and type config = Machine.config
   and type init_error = Machine.init_error
   and type input_event = Machine.input_event
   and type output_instruction = Machine.output_instruction
   and type transition = Machine.transition

(** {1 Minimal usage example}

    {[
      let state = Result.get_ok (initial (Machine.Canonical Original)) in
      let event = QCheck.Gen.generate1 (arb_input_event state).gen in
      let transition = step state event in
      assert (precond state event && postcond state event transition)
    ]} *)
