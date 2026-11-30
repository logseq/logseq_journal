module Uuid = Logseq_db_types.Graph_types.Uuid

type tag_id = Uuid.t
type status_id = Uuid.t
type t
type criteria
type preferences
type config = preferences
type init_error = |

type unit_ = Days | Weeks

(** Date ranges include both endpoints. [Past_3_months] goes back three
    Gregorian calendar months from the current local day, clamping to the
    last day of the target month if needed. *)
type preset = Past_14_days | Past_3_months
type time_control = Preset of preset | Custom of { count_text : string; unit_ : unit_ }

type edit = Toggle_tag of tag_id | Toggle_status of status_id | Set_time of time_control | Reset

(** [Apply] and [Save_as] validate and close the draft on success. [Apply]
    activates it in memory and clears the persisted selection. [Save_as]
    creates and selects a definition in one submission. [Select] and [Clear]
    leave the draft alone. Deleting the selected definition resets the applied
    criteria and rebases only an unedited draft. *)
type command = Apply | Save_as of string | Select of string | Clear | Delete of string

(** Opening copies the applied criteria into a new draft or preserves an open
    draft. Edits while closed are ignored. [Cancel] discards only the draft. *)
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
(** [Submit] emits exactly one instruction. An error preserves state.
    For [Ok (Some preferences)], persist the graph's replacement record before
    installing [next] in the same graph session. The storage acknowledgement
    covers replacement in UserDefaults, with disk flush left to the platform.
    A failed write preserves state. Reload the feed only when effective
    criteria change. Other events emit no instructions. *)

(** Initialize from graph-local preferences before querying the feed.
    With no selected name, the initial criteria are [all]. *)
include Stm_spec.S
  with type t := t
   and type input_event := input_event
   and type output_instruction := output_instruction
   and type config := config
   and type init_error := init_error

type relative_time = private Preset_time of preset | Custom_time of int * unit_

val preset : preset -> relative_time

(** The count must be positive and fit in an [int] when converted to days. *)
val custom : count:int -> unit_:unit_ -> (relative_time, time_error) result

(** No tags or statuses, with [Past_3_months]. *)
val all : criteria

(** Sort and deduplicate selected IDs. *)
val criteria
  :  tags:tag_id list
  -> statuses:status_id list
  -> time:relative_time
  -> criteria

val tags : criteria -> tag_id list
val statuses : criteria -> status_id list
val time : criteria -> relative_time

(** Count groups that differ from the default (0 to 3). *)
val active_count : criteria -> int

val empty_preferences : preferences

(** Preserve definition order. Trim names before checking exact duplicates.
    Accept at most five definitions, 128 UTF-8 bytes per name, and 100 IDs per
    selection group. The selected name must refer to a definition. *)
val preferences
  :  definitions:(string * criteria) list
  -> selected_name:string option
  -> (preferences, preference_error) result

val definitions : preferences -> (string * criteria) list
val selected_name : preferences -> string option

val applied : t -> criteria

type entry = private
  { names : string list
  ; active_name : string option
  }

val entry : t -> entry

type sheet

val sheet : t -> sheet option
val draft_tags : sheet -> tag_id list
val draft_statuses : sheet -> status_id list

val draft_time : sheet -> time_control

val validate_draft_time : time_control -> (relative_time, time_error) result

module Test : Stm_spec.TEST
  with type t = t
   and type input_event = input_event
   and type output_instruction = output_instruction
   and type transition = transition
   and type config = config
   and type init_error = init_error
