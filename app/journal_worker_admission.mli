type t

val create
  :  runtime_epoch:Journal_worker_ids.Runtime.epoch
  -> worker_generation:Journal_worker_ids.Worker.generation
  -> send:
       (Logseq_db_worker_lui.Logseq_db_worker_lui_service.request
        -> Logseq_db_worker_lui.Journal_worker.send_result)
  -> refused:
       (Logseq_db_worker_lui.Logseq_db_worker_lui_service.request
        -> Logseq_db_worker_lui.Journal_worker.send_result
        -> unit)
  -> t

val dispatch
  :  t
  -> Logseq_db_worker_lui.Logseq_db_worker_lui_service.request
  -> Logseq_db_worker_lui.Journal_worker.send_result

type delivery = Registered_response | Unowned_response | Broadcast | Dropped_envelope

(** Release response ownership when the caller discards a pending request.
    The Worker can still deliver a terminal through the shared channel. *)
val retire : t -> Journal_worker_ids.Worker.request_id -> unit

(** Classify the real channel before business dispatch. Each registered ID has
    at most one terminal delivery, including failures and cancellations.
    Unowned responses never enter a generic failure handler. Broadcasts do not
    retire requests. Call once at the shared host entry, before scoped fanout. *)
val receive
  : t
  -> (Logseq_db_worker_lui.Logseq_db_worker_lui_service.response,
      Logseq_db_worker_lui.Logseq_db_worker_lui_service.push)
       Logseq_db_worker_lui.Journal_worker.event
  -> delivery
