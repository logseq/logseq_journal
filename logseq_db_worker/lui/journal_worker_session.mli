module Service = Logseq_db_worker_lui_service

type client = (Service.request, Service.response, Service.push) Journal_worker.client
type event = (Service.response, Service.push) Journal_worker.event
type t
type owner = Foreground_ui | Headless

(** Session operations and event delivery run on the serialized host thread.
    Wakeups can run on the worker domain and must only schedule a host pump. *)
val acquire
  :  owner
  -> (Logseq_db_worker.Config.t, Service.request, Service.response, Service.push)
       Journal_worker.Service.t
  -> Logseq_db_worker.Config.t
  -> (t, string) result

val release : t -> owner -> unit
val client : t -> client
val has_headless_owner : t -> bool
val send : t -> Service.request -> Journal_worker.send_result
val foreground : t -> bool
val lifecycle_generation : t -> int64
val manager : t -> Service.state option
val restore_headlessly : t -> string -> Journal_worker.send_result

(** A UI attaching to a matching in-flight or successful restore preserves its
    account generation. A failed restore allows the UI to request a fresh one. *)
val restoring_headless_account : t -> string -> bool

(** Replays the manager snapshot to a late subscriber. The returned function
    removes the subscriber, including its wakeup. Each live subscriber sees
    each subsequent admitted worker event, whoever pumps the session. *)
val subscribe : t -> wakeup:(unit -> unit) -> (event -> unit) -> (unit -> unit)
val pump : t -> unit
