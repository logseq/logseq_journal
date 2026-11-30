(** The graph read owner supplies tag summaries for this bounded immutable
    prefix index. *)

type t
type cursor
type error = Candidate_limit_exceeded | Invalid_limit | Invalid_cursor

(** The source supplies one summary per tag UUID and must be lazy for the
    construction bound to apply upstream. Inspects at most [maximum_candidates + 1]
    sequence cells. Overflow fails rather than exposing an incomplete catalogue. *)
val create : maximum_candidates:int -> Graph_types.tag_summary Seq.t -> (t, error) result

val normalize : string -> string

(** Trims and ASCII-case-folds labels and the prefix. Results are sorted by
    normalized label, then UUID. The empty prefix matches everything. [limit]
    must be in [1, 200]. Cursors are in-process values bound to this index
    instance and normalized prefix; callers must discard them when replacing
    the index. *)
val search
  :  t
  -> prefix:string
  -> limit:int
  -> after:cursor option
  -> (Graph_types.tag_summary list * cursor option, error) result

(** Convert a cursor to a position. Carry it only with an independently validated
    owner, catalog version and normalized prefix. [resume] checks the position
    against the matching range, but cannot authenticate that external binding. *)
val cursor_offset : cursor -> int
val resume : t -> prefix:string -> int -> (cursor, error) result
