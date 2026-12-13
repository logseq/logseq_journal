(** Register the headless callbacks in the embedded native runtime. *)
val register : unit -> unit

module Service = Logseq_db_worker_lui.Logseq_db_worker_lui_service

val unread_request
  :  Service.asset_scope
  -> today:int
  -> criteria:Journal_timeline_filter.Timeline_filter.criteria
  -> (Service.request * (Service.graph_id Rrbvec.t -> unit)) option

val set_unread_filter
  : (Service.asset_scope * int * Journal_timeline_filter.Timeline_filter.criteria) option -> unit
