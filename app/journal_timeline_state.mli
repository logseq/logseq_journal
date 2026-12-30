(**
    The timeline reducer owns retained rows, pagination demand and native scroll
    correlation. Supply immutable feed values and host events to {!step}, then
    install [transition.next]. The host observes request demand and scroll targets
    from the installed state. The reducer performs no I/O. *)

type t

type request =
  | Feed of { cursor : Journal_graph_projection.feed_cursor option }
  | Day of
      { day : int
      ; page_id : string
      ; after : Journal_graph_projection.block_cursor option
      }

type input_event =
  | Reset of { today : int }
  | Set_today of { today : int }
  | Begin_request of { generation : int64; request : request }
  | Apply_feed of { generation : int64; feed : Journal_graph_projection.feed }
  | Refresh_feed of
      { generation : int64; complete : bool; feed : Journal_graph_projection.feed }
  | Fail_feed_request of { generation : int64 }
  | Fail_day_request of
      { generation : int64; day : int; stale_cursor : bool; message : string }
  | Retry_day of { day : int }
  | Replace_block of Journal_model.t
  | Remove_block of { block_id : string }
  | Replace_timeline_entry of Journal_graph_projection.timeline_entry
  | Replace_timeline_entry_page of
      { page : Journal_graph_projection.page; value : Journal_graph_projection.timeline_entry_page }
  | Prepend_timeline_entry of Journal_graph_projection.timeline_entry
  | Observe_visible_range of { first_index : int; last_exclusive : int }
  | Request_jump_down
  | Request_top
  | Cancel_scroll
  | Complete_scroll of { token : int64; outcome : Journal_view.View.Native_list.outcome }

type config = { today : int }
type init_error = |
type output_instruction = |

include
  Stm_spec.S
  with type t := t
   and type config := config
   and type init_error := init_error
   and type input_event := input_event
   and type output_instruction := output_instruction

(** Install [next] before starting the feed request. Queue [Apply_feed] on a
    later serialized turn with the original generation. *)

(**
    Once a native range has been observed, {!next_request} selects any paging
    demand at that range. Record the allocated generation with [Begin_request]
    before fetching. A newer first-feed request can supersede the pending request.
    Completions and failures correlate against that pending generation.

    A stale day cursor can start bounded recovery from the beginning of that day.
    A terminal failure exposes {!day_error}. [Retry_day] resumes recovery when
    there is no outstanding request. [Reset] drops retained feed and pagination
    state while retaining scroll correlation. *)

val next_request : t -> request option
val pending_request : t -> (int64 * request) option

(** Whether a downward jump currently has a pagination or native-scroll action. *)
val jump_down_available : t -> bool
val day_error : t -> day:int -> string option

(**
    [Request_top] requests the first date and coalesces with an outstanding scroll.
    A capture replaces the target and advances the correlation token. A native
    completion applies only to the active token. [Cancel_scroll] clears the
    target and records cancellation while leaving the generation unchanged.
    [Request_jump_down] centers the last block of the primary visible journal
    day when that block is outside the reported visible range, loading that day
    first when incomplete. When the last block is already visible, it chooses
    the first block of the next older day instead, keeping downward jumps
    monotonic. Scroll targets are a correlation token, native section key, row
    key, anchor and whether native scrolling may animate. *)

val scroll_generation : t -> int64
val scroll_target : t -> (int64 * string * string * Journal_view.View.Native_list.anchor * bool) option
val scroll_outcome : t -> Journal_view.View.Native_list.outcome option

type slot =
  | Day_heading of Journal_graph_projection.page
  | Top_level of Journal_graph_projection.timeline_entry
  | Day_continuation of
      { day : int
      ; page_id : string
      ; after : Journal_graph_projection.block_cursor option
      }
  | Feed_continuation of { cursor : Journal_graph_projection.feed_cursor }

(** Equality of rendered content. Scroll commands, demand windows and recovery
    bookkeeping do not affect this comparison. *)
val equal_presentation : t -> t -> bool

(** Read an index relative to the first retained slot. Out-of-range indices return [None]. *)
val retained_slot : t -> int -> slot option

(** Fold retained slots from first to last without materializing an intermediate collection. *)
val fold_slots : ('a -> slot -> 'a) -> 'a -> t -> 'a

(** Whether any visible or hidden day is still retained. *)
val has_retained : t -> bool

(** Removed pages and changed entries paired with their next retained value.
    Includes hidden placeholders and preview-only changes. Unchanged retention
    is O(1). Point updates index only changed entries, with a linear slot walk. *)
val retired : before:t -> after:t -> Journal_graph_projection.page Rrbvec.t * (Journal_graph_projection.timeline_entry * Journal_graph_projection.timeline_entry option) Rrbvec.t

(** Includes a hidden placeholder while its day remains known. *)
val find_block : t -> block_id:string -> Journal_model.t option

(** Number of rendered slots, including headings and continuations. *)
val retained_slot_count : t -> int

val today : t -> int
val slot_key : slot -> string
val first_visible_index : t -> int

module Test :
  sig
    include
      Stm_spec.TEST
      with type t = t
       and type config = config
       and type init_error = init_error
       and type input_event = input_event
       and type output_instruction = output_instruction
       and type transition = transition

    (** Build a single-day feed that preserves the retained feed cursor. *)
    val day_completion_feed :
      t -> Journal_graph_projection.timeline_entry_page -> Journal_graph_projection.feed
  end
