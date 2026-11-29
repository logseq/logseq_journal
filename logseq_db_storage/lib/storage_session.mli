(** {1 TLDR}

    Manage staged authoritative writes and the lifetime of an attached SQLite
    storage adapter. The caller serializes use and supplies the authoritative
    Datascript database. Stage a transaction, commit it once, then install the
    staged database only after the durable commit succeeds. Close the session
    when the caller is done, including after a durable write failure. *)

type t
type staged

type error =
  | Closed
  | Fatal of string
  | Stage_failed of string
  | Persistence_failed of string
  | Already_consumed

val create
  :  tail:Datascript.datom list list
  -> callbacks:Logseq_sqlite_storage.callbacks
  -> t

val stage_transact
  :  ?tx_meta:Datascript.tx_meta
  -> t
  -> authoritative_before:Datascript.db
  -> Datascript.tx_op list
  -> (staged, error) result

val staged_db_after : staged -> Datascript.db
val commit_staged : t -> staged -> (unit, error) result
val close : t -> (unit, error) result

(** {1 Minimal usage example}

    The caller supplies the SQLite adapter's [callbacks], its restored [tail],
    the current [authoritative] database and a list of [tx_ops].
    {[
      let session = create ~tail ~callbacks in
      let update =
        Result.bind
          (stage_transact session ~authoritative_before:authoritative tx_ops)
          (fun staged ->
            Result.map (fun () -> staged_db_after staged) (commit_staged session staged))
      in
      let released = close session in
      update, released
    ]}
    The two results let the caller handle closure and the durable write
    independently. *)

(** {1 Capability details} *)

(** Stage multiple transactions in sequence from [authoritative_before] as one
    pending durable write. A staged value belongs to the staging caller, which
    passes it back to the originating session. Keep it in memory and discard it
    after any admitted commit attempt, even if the persistence operation fails. *)
val stage_transact_batch
  :  ?tx_meta:Datascript.tx_meta
  -> t
  -> authoritative_before:Datascript.db
  -> Datascript.tx_op list list
  -> (staged, error) result

val commit_staged_with_sync_metadata
  :  t
  -> staged
  -> Sync_checkpoint.t
  -> (unit, error) result

val commit_staged_with_sync_metadata_and_outbox
  :  t
  -> staged
  -> Sync_checkpoint.t
  -> string list
  -> (unit, error) result

val commit_staged_with_sync_metadata_outbox_and_receipts
  :  ?outbox_delta:Sync_outbox_store.delta
  -> t
  -> staged
  -> Sync_checkpoint.t
  -> string list
  -> (string * string) list
  -> (string * string) list
  -> (unit, error) result

val persist_sync_metadata : t -> Sync_checkpoint.t -> (unit, error) result
val load_sync_outbox : t -> (string list, error) result
val commit_sync_outbox_insert : t -> string list -> (unit, error) result

val garbage_collection_needed : t -> (bool, error) result
val collect_garbage : t -> (unit, error) result

(** {1 Lifecycle and recovery}

    A durable write failure makes the session fatal. Further operations return
    [Fatal] with that failure before checking whether a staged value is consumed.
    A staging failure or outbox read failure leaves the session usable. A
    rejected staging begin leaves any existing capture alone. A rejected
    staging finish or staging exception aborts the capture.

    Closing an open or fatal session attempts the checkpoint and then release
    even if the checkpoint fails. If both fail, the reported error retains the
    checkpoint as primary and the release as related. The session becomes
    closed when those attempts return. A subsequent operation, including a
    repeated close, returns [Closed]. *)

(** {1 Observation and helpers} *)

val is_fatal : t -> bool
val current_tail : t -> Datascript.datom list list
val staged_tx_data : staged -> Datascript.datom list
val garbage_collection_unreachable_address_threshold : int
val garbage_collection_file_growth_threshold_bytes : int64

module Machine : sig
  (** {1 TLDR}

      The session runner's pure lifecycle decisions. Each staged value has
      its own {!Preparation} state. Effects request work from the runner
      and grant no access to storage. *)

  type t = private Open | Fatal_state of string | Closed_state

  type request =
    | Stage
    | Write
    | Read
    | Close

  type staging_failure =
    | Begin_rejected of string
    | Finish_rejected of string
    | Raised_during_stage of string

  type storage_result = (unit, string) result

  type input_event =
    | Requested of request
    | Staging_failed of staging_failure
    | Write_completed of storage_result
    | Close_completed of { checkpoint : storage_result; release : storage_result }

  type output_instruction =
    | Stage_transaction
    | Write_durably
    | Read_session
    | Checkpoint_and_close
    | Abort_staging
    | Return of (unit, error) result

  type config = unit
  type init_error = |

  include Stm_spec.S
    with type t := t
     and type input_event := input_event
     and type output_instruction := output_instruction
     and type config := config
     and type init_error := init_error

  (** {1 Minimal usage example}

      The serialized runner supplies its [lifecycle] reference and instruction
      interpreter [interpret].
      {[
        let transition = step !lifecycle (Requested Write) in
        lifecycle := transition.next;
        List.iter interpret transition.effects
      ]}
      The interpreter sends [Write_completed] synchronously after the admitted
      durable write returns. *)

  (** {1 Lifecycle and recovery}

      The runner reports completions only for the operation it admitted.
      [Checkpoint_and_close] requires the release attempt after the checkpoint
      attempt regardless of the checkpoint outcome. *)

  module Preparation : sig
    (** {1 TLDR}

        The pure claim state for one staged value. The runner creates it after
        staging succeeds and stores it with that value for its in-memory
        lifetime. A commit uses the originating session's current lifecycle.
        [Closed] and [Fatal] take precedence over [Already_consumed]. *)

    type session = t
    type t = private Prepared | Consumed
    type input_event = Commit_requested of session
    type output_instruction = Write_staged | Reject of error
    type config = unit
    type init_error = |

    include Stm_spec.S
      with type t := t
       and type input_event := input_event
       and type output_instruction := output_instruction
       and type config := config
       and type init_error := init_error

    (** {1 Minimal usage example}

        The runner supplies its staged value's state reference [preparation],
        the session lifecycle [session], and [interpret]:
        {[
          let transition = step !preparation (Commit_requested session) in
          preparation := transition.next;
          List.iter interpret transition.effects
        ]}
        The installed state remains consumed even if the durable write fails. *)

    module Test :
      Stm_spec.TEST
      with type t = t
       and type input_event = input_event
       and type output_instruction = output_instruction
       and type config = config
       and type init_error = init_error
       and type transition = transition
  end

  module Test : sig
    (** {1 TLDR}

        Pure checks for lifecycle transitions. The contract admits requests in
        every phase so tests can check rejection precedence. It admits
        completions in the phases where their operations can run. *)

    include Stm_spec.TEST
      with type t = t
       and type input_event = input_event
       and type output_instruction = output_instruction
       and type config = config
       and type init_error = init_error
       and type transition = transition

    (** {1 Minimal usage example}

        Given a machine [state], generate an event and check its transition:
        {[
          let event = QCheck.Gen.generate1 (arb_input_event state).gen in
          assert (precond state event);
          assert (postcond state event (step state event))
        ]} *)
  end
end
