(**
    Collect the complete outline rooted at a selected block or page for copying.
    This pure reducer owns one copy at a time. The caller runs typed Worker reads
    and writes to the clipboard only on [Copied]. *)

module Worker = Journal_worker_coordination.Worker_api

type t
type config = unit
type init_error = |

type read_result

type input_event =
  | Start of Logseq_db_types.Graph_types.block_uuid
  | Completed of int64 * read_result
  | Read_failed of int64 * string
  | Cancel

type output_instruction =
  | Read : int64 * 'a Worker.query * ('a -> read_result) -> output_instruction
  | Copied of string
  | Failed of string

include Stm_spec.S
  with type t := t
   and type input_event := input_event
   and type output_instruction := output_instruction
   and type config := config
   and type init_error := init_error

(** Keep the state until no issued read can reply. Install [next] before
    interpreting effects. For [Read (ticket, query, convert)], run [query] and
    queue [Completed (ticket, convert value)] or [Read_failed (ticket,
    message)] for a later serialized turn. *)

(**
    Copy first samples the graph version, then reads the selected outline block.
    If that block is absent, it looks up a live page with the same UUID. It
    fetches all pages of each direct child list before visiting the children in
    depth-first order. It expands UUID references using titles from the same
    graph, preserving outline indentation. A matching final graph version and
    a valid bounded clipboard payload are required for [Copied]. Failures
    discard partial text. *)

(** Encode a UTF-8 clipboard payload for the native envelope writer, including
    its JSON escaping. The encoded payload must fit within 256 KiB. *)
val clipboard_payload : text:string -> (bytes, string) result

(**
    Read tickets belong to this process-local state sequence. [Cancel] drops the
    active request and [Start] supersedes it. Late or duplicate completions and
    failures leave state unchanged. The caller can independently cancel the
    outstanding Worker read. *)

module Test : Stm_spec.TEST
  with type t = t
   and type input_event = input_event
   and type output_instruction = output_instruction
   and type transition = transition
   and type config = config
   and type init_error = init_error
