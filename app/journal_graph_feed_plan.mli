(** Plan bounded Timeline reads and retain freshness receipts. Capture host
    facts, install [next] before interpreting effects, and validate every scope
    of a combined projection against the same snapshot, including empty [End]
    packets. *)

module Graph = Logseq_db_types.Graph_types
module Projection = Journal_graph_projection
module Worker = Journal_worker_coordination.Worker_api

type t
type input_event
type config = unit
type init_error = |

(** Return Worker results with the original operation handle on a later
    serialized turn. *)

type operation
(** A process-local request handle emitted by [Read]. A completion must come
    from the runtime request that issued it, together with that request's
    typed query and result. A consumed or revoked handle cannot complete again. *)

type completion =
  | Query_result : Worker.session option * 'a Worker.query * 'a -> completion
  | Read_failed of Logseq_db_worker.Error.code

type command =
  | Load_feed of { cursor : Projection.feed_cursor option; root_limit : int; day_limit : int; request_generation : int64 }
  | Load_day of { page : Projection.page; after : Projection.block_cursor option; limit : int; request_generation : int64 }
  | Refresh_initial of int64
  | Reconcile_page of { page : Projection.page; limit : int }
  | Set_filter of { tags : Graph.Uuid.t list; statuses : Graph.Uuid.t list; days : (int * int) option }
  | Validate_retained of { request_generation : int64; refresh : bool }
  | Complete of operation * completion
  | Superseded of operation
  | Abandon of operation
  | Retire of { pages : string Rrbvec.t; entries : (Projection.timeline_entry * Projection.timeline_entry option) Rrbvec.t }
  | Reset

type context = { today : int option; time_context : (Projection.time_context, string) result }
type host_facts =
  { validate_session : Worker.session -> (unit, Worker.error) result
  ; context : unit -> context
  ; tag_titles : Graph.Uuid.t -> string list
  ; retained_anchor : page_id:string -> (string * string) option
  }

val capture : t -> ?host:host_facts -> command -> input_event
(** Sample the host facts needed for this command before stepping the same
    state. The default host provides no calendar, session or retained data
    and suffices for control commands such as [Reset] and [Abandon]. *)

type failure_scope = Feed of int64 | Day of { day : int; request_generation : int64 } | Reconciliation

type publication =
  | Refresh_started of int64
  | Loaded of { request_generation : int64; feed : Projection.feed; complete : bool }
  | Reconciled of { page : Projection.page; value : Projection.timeline_entry_page }
  | Failed of { scope : failure_scope; stale_cursor : bool; message : string; cause : Worker.error option }

type packet =
  | Dates of Worker_pure_data.journal_item Seq.t
  | Roots of Worker_pure_data.tree_member Seq.t
  | Preview of Worker_pure_data.child_member Seq.t

type fragment =
  { page : Projection.page
  ; members : Projection.tree_member Rrbvec.t
  ; entries : Projection.timeline_entry Rrbvec.t
  }

type output_instruction =
  | Read : { maximum_items : int; operation : operation; query : 'a Worker.query } -> output_instruction
  | Observe_packet of packet
  | Remember_fragment of fragment
  | Retain_root_interest of Projection.page * int
  | Report of operation option * string * (string * Yojson.Safe.t) list
  | Publish of publication
  | Unhandled
(** [Unhandled] delegates failure reporting to the runtime's original Worker
    error path, which retains the runtime request identity and concrete error. *)

include Stm_spec.S
  with type t := t
   and type input_event := input_event
   and type output_instruction := output_instruction
   and type config := config
   and type init_error := init_error

(**
    Reset and changed filters revoke pending operations and discard retained
    scopes. Feed sessions, page epochs and retained-window epochs fence
    refreshes. [Superseded] consumes a fenced read and can restart its active
    demand. [Abandon] consumes a request the runtime no longer owns.

    [Reconcile_page] ignores nonpositive limits and caps each root read at
    [Worker_pure_data.maximum_page_size] while preserving the reconciliation target.

    Scope changes discard the affected prefix and can restart at most twice.
    A stale day continuation reports a scoped stale-cursor failure so the
    caller can replace its published prefix. A changed accumulated sibling
    restarts the bounded assembly; other retained pages recover independently.
    Retirement prunes absent pages and roots from retained and in-flight
    prefixes. Preview-only replacement preserves the parent's root receipt.

    A coalesced changefeed or resync schedules [Validate_retained]. A
    date-only refresh reuses validated prefixes by page identity and unchanged
    day and preserves unchanged root and preview receipts. *)

val failure_scope : operation -> failure_scope
val operation_name : operation -> string
val is_current : t -> operation -> bool
val has_initial_feed : t -> bool
val has_retained : t -> bool
val retained_page : t -> string -> bool

module Test : Stm_spec.TEST
  with type t = t
   and type input_event = input_event
   and type output_instruction = output_instruction
   and type transition = transition
   and type config = config
   and type init_error = init_error
