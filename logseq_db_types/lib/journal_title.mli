val default_format : string

val format
  :  pattern:string
  -> year:int
  -> month:int
  -> day:int
  -> string option

(** Render a journal date with the configured pattern, falling back to the
    upstream default when absent or unsupported. Invalid dates remain None. *)
val for_journal_day : pattern:string option -> int -> string option


(** Gregorian journal day validation shared by import, upload and append. *)
val valid_journal_day : int -> bool

(** Canonical fallback page UUID for a journal day. Actual placement always
    resolves an existing day page first and only uses this UUID when absent. *)
val journal_page_anchor : day:int -> Graph_types.Uuid.t option
