(** [zero] is the initial authoritative baseline. *)
include module type of Logseq_db_types.Server_cursor
  with type t = Logseq_db_types.Server_cursor.t
