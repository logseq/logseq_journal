type write =
  { address : string
  ; payload : string
  ; addresses : string list
  }

type batch =
  { writes : write list
  ; sync_metadata : Sync_checkpoint.t option
  ; sync_outbox : string list option
  ; mutation_receipts : (string * string) list option
  ; terminal_batch_receipts : (string * string) list option
  }

type garbage_stats =
  { total_address_count : int
  ; reachable_address_count : int
  ; unreachable_address_count : int
  ; database_size_bytes : int64
  }

type error =
  | Pragma_mismatch of string
  | Corrupt_storage of string
  | Begin_failed of string
  | Write_failed of
      { address : string
      ; message : string
      }
  | Commit_failed of string
  | Checkpoint_failed of string
  | Close_failed of string

type callbacks =
  { storage : Datascript.storage
  ; initial_root_metadata : Logseq_sqlite_codec.root_index_metadata option
  ; begin_staging : unit -> (unit, string) result
  ; finish_staging :
      Logseq_sqlite_codec.root_index_metadata option
      -> (string * Datascript.storage_payload) list
      -> (batch, string) result
  ; abort_staging : unit -> unit
  ; begin_immediate : unit -> (unit, string) result
  ; upsert : write -> (unit, string) result
  ; upsert_sync_metadata : Sync_checkpoint.t -> (unit, string) result
  ; load_sync_outbox : unit -> (string list, string) result
  ; replace_sync_outbox : string list -> (unit, string) result
  ; apply_sync_outbox_delta : Sync_outbox_store.delta -> (unit, string) result
  ; upsert_mutation_receipts : (string * string) list -> (unit, string) result
  ; upsert_terminal_batch_receipts : (string * string) list -> (unit, string) result
  ; commit : unit -> (unit, string) result
  ; rollback : unit -> unit
  ; unreachable_address_count : unit -> int
  ; database_size_bytes : unit -> int64
  ; checkpoint : unit -> (unit, string) result
  ; close : unit -> (unit, string) result
  }

type connection

type startup_metadata =
  { schema : Datascript.schema
  ; basis : int64
  }

val open_database : string -> (connection, error) result
val datascript_storage : connection -> Datascript.storage
val connection_callbacks : connection -> callbacks
val startup_metadata : connection -> (startup_metadata, error) result
val sync_metadata : connection -> (Sync_checkpoint.t, string) result

(** Read the complete checkpoint, ledger revision and ordered outbox encodings
    in one SQLite snapshot. A missing revision denotes a legacy ledger. *)
val read_sync_state
  : connection -> (Sync_checkpoint.t * int option * string list, string) result

val initialize_sync_outbox : connection -> (unit, string) result
val sync_outbox : connection -> (string list, string) result
val verify_connection_pragmas : connection -> (unit, error) result
val validate_storage_header : connection -> (unit, error) result
val restore_database : connection -> (Datascript.db, error) result
val verify_writable_pragmas : Sqlite3.db -> (unit, error) result
val commit_batch
  :  ?outbox_delta:Sync_outbox_store.delta
  -> callbacks
  -> batch
  -> (unit, error) result

type commit_failure = Before_commit_rolled_back | No_rollback_proof

(** Recovery proof is issued only if a transaction failed before COMMIT was
    attempted and its explicit ROLLBACK succeeded. *)
val commit_batch_with_outcome
  :  ?outbox_delta:Sync_outbox_store.delta
  -> callbacks
  -> batch
  -> (unit, error * commit_failure) result
val commit_sync_metadata : callbacks -> Sync_checkpoint.t -> (unit, error) result
val garbage_stats : callbacks -> (garbage_stats, error) result
val collect_garbage : callbacks -> (unit, error) result
val checkpoint : callbacks -> (unit, error) result
val close : callbacks -> (unit, error) result

(** A bounded stage/source diagnostic; omits storage addresses and raw text. *)
val diagnostic_error : operation:string -> error -> string
