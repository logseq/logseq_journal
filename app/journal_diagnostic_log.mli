type background_event =
  | Triggered
  | Revoked
  | Expired
  | Busy
  | Overloaded
  | Unavailable_executor
  | Invalid_configuration
  | Startup_unavailable
  | Delivery_rejected
  | Submitted
  | Submission_failed of int
  | Registration_failed
  | No_wake
  | Outcome of Logseq_db_worker_lui.Journal_background.reason * int

type event =
  | Started
  | Backgrounded
  | Resumed
  | Background_sync of int64 * background_event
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

(** Create and close on the serialized host thread. Foreground and headless
    owners of the same directory share a writer until the last close. *)
val create : directory:string -> clock:(unit -> float) -> t
(** Only the last four hex digits of [graph_id] appear in the message.
    [over] runs once after the write attempt or rejection, on either thread. *)
val record
  :  ?over:(unit -> unit)
  -> ?graph_id:Logseq_db_types.Graph_types.Uuid.t
  -> t
  -> event
  -> unit

(** The callback runs on the log writer thread after pending writes. *)
val load : t -> query -> (result -> unit) -> unit
val close : t -> unit
val sync_phase_name : Logseq_db_worker_lui.Logseq_db_worker_lui_service.sync_phase -> string
val graph_phase_name : Logseq_db_worker.graph_phase -> string
val startup_phase_name : Journal_startup.startup_phase -> string
