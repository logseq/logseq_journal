(** {1 TLDR}

    Plan bounded graph-reference reads from observed fragments, creator IDs and
    read outcomes. [step] keeps discovery, source fences and lookup state in
    memory. The graph runtime owns request registration and worker replies.
    Use separate plans for content references and terminal creator labels. *)

module Graph = Logseq_db_types.Graph_types

type lookup = Page_lookup | Outline_lookup
type read = { block_id : string; depth : int; lookup : lookup }
type fragment
type label
type change =
  | Block_changed of { id : string; journal_block_known : bool }
  | Page_changed of { id : string; detail_page_owned : bool }
type page_result = Page_title of label | Page_recycled | Page_missing

type input_event =
  | Fragment of { source_epoch : int64; fragment : fragment }
  | Creators of { ids : Graph.Uuid.t Rrbvec.t }
  | Refresh_creators of { source_epoch : int64; ids : Graph.Uuid.t Rrbvec.t }
  | Fence of { id : string; source_epoch : int64 }
  | Changed of { source_epoch : int64; change : change }
  | Page_completed of { source_epoch : int64; read : read; result : page_result }
  | Outline_completed of { source_epoch : int64; read : read; label : label option }
  | Read_failed of { source_epoch : int64; read : read }
  | Shared_read_failed of { source_epoch : int64; block_id : string }
  | Abandoned of { source_epoch : int64; read : read }
  | Reset

type output_instruction = private
  | Track_target of string
  | Read of { source_epoch : int64 option; uuid : Graph.Uuid.t; read : read }
  | Publish of (string * string option) Rrbvec.t

type config = unit
type init_error = |

include Stm_spec.S
  with type config := config
   and type init_error := init_error
   and type input_event := input_event
   and type output_instruction := output_instruction

(** {1 Minimal usage example}

    The runtime supplies the creator ID, target index, read registrar and
    publisher. It retains each registered read and its epoch for a completion
    or abandonment in a later serialized turn.
    {[
      let start ~creator_id ~track_target ~register ~publish =
        let state = ref (Result.get_ok (initial ())) in
        let apply event =
          let transition = step !state event in
          state := transition.next;
          List.iter
            (function
              | Track_target id -> track_target id
              | Read { source_epoch; uuid; read } -> register ~source_epoch uuid read
              | Publish updates -> publish updates)
            transition.effects
        in
        apply (Creators { ids = Rrbvec.singleton creator_id });
        apply
    ]}
    A [Read] with no epoch takes the runtime epoch at registration. A page
    miss may request an outline read with the original epoch. *)

(** {1 Capability details} *)

type source =
  | Block of Graph.block
  | Missing_outline of Graph.Uuid.t
  | Page of { page : Graph.page; detail_owner : bool }
  | Missing_page of Graph.Uuid.t
type known = { id : string; text : string option; page_kind : bool }

(** Capture display text, property page kinds and available page-cache facts
    for one fragment before passing it to [step]. [known_page] reads the
    runtime cache during capture. *)
val capture_fragment
  :  localtime:(float -> Unix.tm)
  -> known_page:(string -> Graph.page option)
  -> sources:source Rrbvec.t
  -> changes:known Rrbvec.t
  -> property_blocks:Graph.block Seq.t
  -> fragment

(** Capture label text and its parsed reference IDs outside [step]. Use
    [terminal:true] for creator labels to skip reference parsing. *)
val capture_label : ?terminal:bool -> string -> label
val capture_block_label : ?terminal:bool -> localtime:(float -> Unix.tm) -> Graph.block -> label

(** {1 Lifecycle and recovery}

    Pass dedicated read outcomes only after matching the live registered
    request and lookup kind. A newer source fence suppresses an older
    completion. A dirty pending lookup restarts page-first when it settles.
    Abandonment releases pending work and makes its source retryable if
    current. An explicit outline miss can cache absence.

    Clear the runtime target index and retire registered reads on [Reset].
    The index receives one [Track_target] per newly discovered ID and supplies
    resync order. For resync, send one [Changed] per tracked ID, capturing
    the current epoch after registering the preceding turn's instructions. *)

(** {1 Observation and helpers} *)

val tracks : t -> string -> bool

module Test : Stm_spec.TEST
  with type t = t
   and type config = config
   and type init_error = init_error
   and type input_event = input_event
   and type output_instruction = output_instruction
   and type transition = transition
