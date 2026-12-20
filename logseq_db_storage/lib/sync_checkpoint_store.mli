val initialize_database
  :  Sqlite3.db
  -> Logseq_db_types.Sync_checkpoint.t
  -> (unit, string) result

val update_database
  :  Sqlite3.db
  -> Logseq_db_types.Sync_checkpoint.t
  -> (unit, string) result

val read_database : Sqlite3.db -> (Logseq_db_types.Sync_checkpoint.t, string) result
(** Read sync checkpoint metadata from an existing database without creating
    it. The connection opens without create and enables [PRAGMA query_only],
    allowing SQLite to coordinate and recover WAL sidecars normally for an
    owned writable graph while preventing logical writes. Missing paths remain
    errors. Read-only media requires a separate read-only inspection API. *)
val read_path : string -> (Logseq_db_types.Sync_checkpoint.t, string) result
