(** Named Timeline filters and the transactional configuration sheet.

    {1 TLDR}

    The App owns one [t] per active graph and initializes it with validated
    preferences before the first feed request. [step] is pure. For a successful
    submission, the host installs [next] only after any required graph-local
    preference replacement succeeds. Timeline owns date resolution, query
    construction, matching, and paging. *)

module Uuid = Logseq_db_types.Graph_types.Uuid

type tag_id = Uuid.t
type status_id = Uuid.t
type t
type criteria
type preferences
type config = preferences
type init_error = |

type unit_ = Days | Weeks
type preset = Past_14_days | Past_3_months
type time_control = Preset of preset | Custom of { count_text : string; unit_ : unit_ }

type edit = Toggle_tag of tag_id | Toggle_status of status_id | Set_time of time_control | Reset
type command = Apply | Save_as of string | Select of string | Clear | Delete of string
type input_event = Open_sheet | Edit of edit | Cancel | Submit of command

type time_error = Invalid_count
type preference_error =
  | Empty_name
  | Duplicate_name
  | Name_too_long
  | Too_many_filters
  | Too_many_selections
  | Unknown_selection

type error =
  | Invalid_time of time_error
  | Invalid_preferences of preference_error
  | No_open_sheet
  | Unknown_name

type output_instruction = Submitted of (preferences option, error) result
(** [Submit] produces exactly one [Submitted] instruction. An error preserves
    the input state. [Ok None] needs no write. [Ok (Some preferences)] requests
    replacement of the graph's preference record. Other events emit no instructions. *)

include Stm_spec.S
  with type t := t
   and type input_event := input_event
   and type output_instruction := output_instruction
   and type config := config
   and type init_error := init_error

(** {1 Minimal usage example}

    The graph owner supplies validated [preferences]. [publish] installs
    state and updates the feed if effective criteria changed. The host's
    [commit] replaces the graph record and returns a result. [report] surfaces
    failures. Run each event in the graph owner's serialized turn.
    {[
      let restored =
        match initial preferences with Ok state -> state | Error _ -> .
      in
      publish restored;
      let opened = (step restored Open_sheet).next in
      publish opened;
      let submission = step opened (Submit Apply) in
      match submission.effects with
      | [Submitted (Error error)] -> report (`Filter error)
      | [Submitted (Ok None)] -> publish submission.next
      | [Submitted (Ok (Some preferences))] ->
        (match commit preferences with
         | Ok () -> publish submission.next
         | Error error -> report (`Storage error))
      | _ -> assert false
    ]}

    {1 Criteria and relative time} *)

type relative_time

val preset : preset -> relative_time

(** The custom count is a positive integer. Reject arithmetic overflow rather
    than wrapping or silently changing the number or unit. *)
val custom : count:int -> unit_:unit_ -> (relative_time, time_error) result

(** Preserve the user's choice: custom 2 weeks and the 14-day preset match the
    same date range but reopen in different controls. *)
val time_choice
  :  relative_time
  -> [ `Preset of preset | `Custom of int * unit_ ]

(** The default Timeline criteria: no tags or statuses, and [Past_3_months]. *)
val all : criteria

(** Construct settings from validated values, e.g. after decoding local
    preferences. Duplicate selections are removed. *)
val criteria
  :  tags:tag_id list
  -> statuses:status_id list
  -> time:relative_time
  -> criteria

val tags : criteria -> tag_id list
val statuses : criteria -> status_id list
val time : criteria -> relative_time

(** Count groups that differ from the default (0..3), not selections or named definitions. *)
val active_count : criteria -> int

(** {1 Graph preferences and restoration}

    The host stores the definitions and optional selected name in one record
    per graph in UserDefaults. Missing or legacy anonymous records start
    empty. Only definitions and the selected name are persisted. Surface
    invalid records and start unfiltered without rewriting them on read.

    [initial] restores the selected named criteria, or [all], with a closed
    sheet. Initialize on startup and graph switch before requesting the feed.
    Resolve relative time against the current local day. Favorites and Capture
    do not consume filter state. *)

val empty_preferences : preferences

(** Validate a decoded graph record. Proposed policy: trim surrounding
    whitespace, reject empty names and exact case-sensitive duplicates after
    trimming, and never overwrite a definition. Allow at most five saved
    definitions per graph. Each name is at most 128 UTF-8 bytes after trimming;
    each criteria group allows up to 100 unique IDs. A selected name must refer
    to a definition in the same record.
    Reject payloads exceeding 512 KiB before decoding; enforce collection
    limits during decoding as well as on the validated record. Validate UUIDs,
    UTF-8 and relative time. Retain definition order. *)
val preferences
  :  definitions:(string * criteria) list
  -> selected_name:string option
  -> (preferences, preference_error) result

val definitions : preferences -> (string * criteria) list
val selected_name : preferences -> string option

val applied : t -> criteria

(** {1 Toolbar and draft} *)

type entry =
  | Configure_directly
  | Native_menu of
      { names : string list
      ; active_name : string option
      }

(** With no saved definitions, the icon opens configuration directly.
    Otherwise show all names in stored order in a native menu, mark the active
    name (never mark one for an anonymous filter), then show Clear filter and
    Configure filters, with Configure filters last. An empty feed still offers
    access to Filters. *)
val entry : t -> entry

type sheet

val sheet : t -> sheet option
val draft_tags : sheet -> tag_id list
val draft_statuses : sheet -> status_id list

val draft_time : sheet -> time_control

(** Show 14 days, 3 months, and Custom. The 3-month preset starts on
    the same day of the month three Gregorian calendar months before today,
    clamped to that month's last day if necessary. Both endpoints are inclusive.
    Only Custom exposes the numeric input and Days/Weeks selector. Raw text can be partial or invalid; show the
    error near the field and do not apply a previous valid value in its place.
    The returned value is a relative setting, not an absolute date range. *)
val validate_draft_time : sheet -> (relative_time, time_error) result

(** {2 Draft events}

    [Open_sheet] copies applied criteria into a draft. Opening an already-open
    sheet keeps the current draft. [Edit] changes the open draft and ignores
    edits while closed. Toggles are independent and maintain unique IDs.
    The active graph supplies labels and available options. Selections are
    independent of the current search results. [Reset] clears all draft
    groups, including time. Submit [Apply] to apply the reset.

    [Cancel] dismisses the sheet without changing applied criteria or
    preferences. Save and Apply are text-only buttons in the same row, with
    equal width and height and centered labels. Apply retains primary styling
    and Save uses secondary styling.

    Save opens naming over the same draft. Canceling naming returns to that
    draft unchanged. The host owns the naming prompt and its input. Do not use
    an existing name as an implicit overwrite. *)

(** {1 Apply, save, select, clear, and delete}

    [Apply] and [Save_as] validate the open draft and close it on success.
    Apply activates anonymous criteria in memory and clears any persisted
    selected name, so reopening the graph starts at [all]. Save_as appends
    a definition and selects it in the same replacement, then applies it.
    At five saved definitions, Save_as rejects an additional definition with
    [Invalid_preferences Too_many_filters]. Show the limit without discarding
    the draft or changing the current selection. Apply remains available at
    capacity; it does not add a definition.
    Select activates an existing name and persists the selection. Clear
    applies [all] and clears the selected name without deleting definitions.
    Select and Clear do not modify a draft. Delete requires an open sheet and
    an exact existing name. Offer it only in the configuration sheet, with
    confirmation naming the definition. Canceling confirmation has no effect.
    Delete removes only that definition and keeps the sheet open. Deleting the
    selected definition clears the selection and applies [all]; rebase an
    unchanged draft to [all] but keep edits. Other deletions leave applied
    criteria, selection and draft unchanged. Validation errors preserve the
    draft, active criteria and preferences. Keep naming open with feedback
    for a rejected name; surface draft errors in the sheet.

    {2 Persistence and graph ownership}

    The App host serializes read/modify/replace through one owner per graph
    and derives each command from the latest committed graph record. Replace
    the whole record in one UserDefaults operation. Install [next] and expose
    the change to the feed after the host accepts and applies the replacement
    to UserDefaults. The acknowledgment does not guarantee synchronous disk
    flush. On rejection retain the previous state and surface the error.
    Only publish to the original graph session. A selection-only change with
    identical effective criteria need not reload the feed. *)

(** {1 Test contract}

    The generator chooses sheet commands only while the sheet is open.
    Generated inputs include user errors such as invalid raw time or names.
    The postcondition also checks defensive handling of stale sheet events. *)

module Test : Stm_spec.TEST
  with type t = t
   and type input_event = input_event
   and type output_instruction = output_instruction
   and type transition = transition
   and type config = config
   and type init_error = init_error
