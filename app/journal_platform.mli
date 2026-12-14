(** Validate platform replies before use. Restart drafts never restore
    execution sessions or mutation authority. Use the configured application
    support directory for [Draft_store]. *)

type network_lifecycle =
  | Backgrounded of { generation : int64 }
  | Foreground_resumed of { generation : int64 }

type local_account_binding =
  { user_id : string
  ; managed_sync_origin : string
  }

(** Decode one coalesced Apple-platform background epoch transition. *)
val decode_network_lifecycle : bytes -> (network_lifecycle, string) result

val authenticated_user_request : bytes
val decode_authenticated_user : bytes -> (string option, string) result
val local_account_binding_request : bytes
val decode_local_account_binding : bytes -> (local_account_binding option, string) result
val timeline_presented_request : bytes
val decode_timeline_presented : bytes -> (unit, string) result

val id_token_request
  :  Logseq_db_worker_lui.Logseq_db_worker_lui_service.token_request
  -> bytes

val decode_id_token_response : challenge_id:string -> bytes -> (string, string) result
val sign_out_request : bytes
val decode_sign_out_response : bytes -> (unit, string) result

(** Recognize the bounded host event requesting cooperative graph cleanup. *)
val is_prepare_to_terminate_event : bytes -> bool

(** Notify the host that graph ownership and network activity are closed. *)
val termination_ready_request : bytes

val decode_termination_ready_response : bytes -> (unit, string) result

(** Host -> OCaml environment snapshot push (tag 24). *)
val decode_environment_event : bytes -> (Journal_environment.snapshot, string) result

val is_environment_event : bytes -> bool

val copy_text_request : text:string -> (bytes, string) result
val decode_copy_text_response : bytes -> (unit, string) result

val scoped_online_requested_request : Logseq_db_worker_lui.Logseq_db_worker_lui_service.startup_scope -> bytes
val scoped_online_cancelled_request : Logseq_db_worker_lui.Logseq_db_worker_lui_service.startup_scope -> bytes
val scoped_timeline_presented_request : Logseq_db_worker_lui.Logseq_db_worker_lui_service.startup_scope -> bytes
val decode_online_event : bytes -> (bool * Logseq_db_worker_lui.Logseq_db_worker_lui_service.startup_scope, string) result
val decode_authenticated_scope : bytes -> (Logseq_db_worker_lui.Logseq_db_worker_lui_service.startup_scope, string) result

(**
    At most 128 drafts, 256 attachments, 256 KiB per text, 2 MiB metadata and 128 MiB media
    per account. Media is copied into private owned storage (32 MiB per file).
    Before manifest rename, failed saves preserve the last complete snapshot.
    Rename publishes the replacement; directory synchronization confirms its
    restart durability. A synchronization error after publication is explicitly
    reported as an unknown durable outcome, not a rollback, and must prevent
    mutation dispatch. Old media is retained in that case. After confirmed
    publication, orphan cleanup is best-effort and cannot turn success into an
    error; a later save retries cleanup. Save/discard replace the snapshot;
    [clear] removes only this account's owned files. Caller serializes operations
    and reports errors. Recovered interrupted saves remain locked. *)
module Draft_store : sig
  type t
  type draft = { graph : string; parent : string option; capture : Journal_capture.t }
  val create : directory:string -> binding:local_account_binding -> t
  (** A successful manifest commit remains [Ok ()] if orphan cleanup fails.
      [on_cleanup_warning] receives the cleanup cause, independently of commit
      success; by default it is written to stderr. The writer retries outstanding
      cleanup once per later snapshot, including unchanged snapshots. *)
  val save : ?on_cleanup_warning:(string -> unit) -> t -> draft list -> (unit, string) result
  val load : t -> (draft list, string) result
  val clear : t -> (unit, string) result

  (** Fault injection at the manifest directory-sync syscall boundary; all
      publication, media ownership and error handling remain production code. *)
  module For_testing : sig
    val with_directory_sync : t -> (string -> unit) -> t
  end

  (** {2 Serial asynchronous snapshots}
      A single application-thread producer owns each writer. It retains at most
      one running snapshot, one latest pending snapshot and one last-successful
      snapshot for unchanged-owner comparison; replacing pending work never
      loses the latest revision. Snapshot thunks run on the writer
      thread and must only read immutable retained state. They must not touch UI
      signals. Keep attachment sources alive until [flush] or [close] completes.
      Never call [save], [load], or [clear] concurrently with a writer for the
      same store. [on_complete] runs on the writer thread.

      [flush] waits for all snapshots enqueued before the call and reports the
      latest saved revision's result. A submission must enqueue its locked
      snapshot and successfully flush before dispatching any mutation. [close]
      flushes and joins the thread even on failure; only then may account cleanup
      run or staging sources be released. Closing is idempotent. *)
  module Writer : sig
    type store = t
    type t
    val create : ?on_complete:((unit, string) result -> unit) -> ?on_cleanup_warning:(string -> unit) -> store -> t
    val enqueue : t -> (unit -> draft list) -> (unit, string) result
    val flush : t -> (unit, string) result
    val close : t -> (unit, string) result
  end
end

(** Local handoff from the iOS share extension. Acknowledge only after the
    account's Capture snapshot has been flushed successfully. *)
module Share_inbox : sig
  type destination
  type item
  val unwrap_startup : string -> string option * string
  val destination : binding:local_account_binding -> graph:string -> destination
  val publish : string -> destination option -> (unit, string) result
  val id : item -> string
  val for_destination : destination -> item -> bool
  val pending : string -> (item list * bool, string) result
  val stage : string -> item -> session_number:int64 -> (Journal_capture.t, string) result
  val acknowledge : string -> item -> (unit, string) result
end

module Diagnostic_log : sig
  type event =
    | Started
    | Backgrounded
    | Resumed
    | Startup of Journal_startup.startup_phase
    | Graph of Logseq_db_worker.graph_phase
    | Sync of Logseq_db_worker_lui.Logseq_db_worker_lui_service.sync_phase
    | Worker_error of Logseq_db_worker.Error.component * Logseq_db_worker.Error.code

  type entry =
    { timestamp : string
    ; level : string
    ; source : string
    ; message : string
    }

  type query = Latest | Day of string | Older of string * int

  type page =
    { days : string list
    ; day : string
    ; entries : entry list
    ; older : query option
    ; skipped : bool
    ; incomplete : bool
    }

  type result = Empty | Unavailable | Page of page

  type t

  val create : directory:string -> clock:(unit -> float) -> t
  val record : t -> event -> unit

  (** The callback runs on the log writer thread after pending writes. *)
  val load : t -> query -> (result -> unit) -> unit
  val close : t -> unit
  val sync_phase_name : Logseq_db_worker_lui.Logseq_db_worker_lui_service.sync_phase -> string
  val graph_phase_name : Logseq_db_worker.graph_phase -> string
  val startup_phase_name : Journal_startup.startup_phase -> string
end
