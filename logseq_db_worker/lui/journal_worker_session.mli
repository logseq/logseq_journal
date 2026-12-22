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

type local_account_reuse =
  | Needs_restore
  | Reuse_headless_restore
  | Reuse_admitted_resident of Service.Unlock.graph_scope

(** Decides whether the first foreground local-account binding can reuse the
    session's existing local-account work instead of issuing a fresh
    [Restore_local_account].

    A matching background-initiated restore in flight or already accepted keeps
    its existing reuse behavior. Otherwise the manager snapshot must already
    admit the exact configured origin and user as the selected local graph,
    with [Local_available], matching account and graph generations, and no
    restore, bootstrap, selection, password, deletion, or local-restore failure
    pending. That admitted-resident decision carries the matching admitted
    scope so the caller can preserve its exact generations and active
    coordinator. A nonfatal catalog/sync network failure with [Local_available]
    remains reusable. A snapshot for another account or origin, an in-flight
    restore for another user, unavailable access, an absent graph, or a restore
    in progress returns [Needs_restore] or [Reuse_headless_restore] so the caller
    keeps the ordinary path. *)
val local_account_reuse
  :  t
  -> user_id:string
  -> managed_sync_origin:string
  -> local_account_reuse

(** Replays the manager snapshot to a late subscriber. The returned function
    removes the subscriber, including its wakeup. Each live subscriber sees
    each subsequent admitted worker event, whoever pumps the session. *)
val subscribe : t -> wakeup:(unit -> unit) -> (event -> unit) -> (unit -> unit)
val pump : t -> unit
