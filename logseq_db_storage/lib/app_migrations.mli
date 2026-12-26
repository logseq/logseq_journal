(** Ordered installation-wide Journal migrations. One persistent
    [migration.sqlite] ledger in the application support directory records
    completed steps. Run [run] during writable app initialization before logic
    that depends on migrated installation data. *)

type env =
  { application_support_directory : string
  ; asset_upload_database_path : string
  }
(** Paths and dependencies shared by installation migration callbacks. *)

val registry : env Named_migrations.migration list
(** Registered installation migrations in execution order. Add a future step by
    registering its callback here; earlier recorded names are skipped. *)

val run : application_support_directory:string -> (unit, string) result
(** Create or open [migration.sqlite] with 0600 permissions and run missing
    [registry] steps in order. The ledger file is created before callbacks run.
    Failures stop execution, leave the failed step unrecorded for the next
    startup retry, and return a diagnostic string. *)

val run_steps :
  application_support_directory:string ->
  env Named_migrations.migration list ->
  (unit, string) result
(** Run missing supplied steps using the same ledger. Used by tests to cover
    ordering, failure and future registration without changing [run]. *)

(**
    The registered upload step treats only [ENOENT] as absence and leaves a
    missing checkpoint store missing, so read-only recovery still observes
    absence. Writable upload initialization marks a newly created store as
    current before schema work; later ledger loss or retry cannot purge it.
    Existing legacy upload stores are purged once with the historical
    [PRAGMA user_version] guard. *)
