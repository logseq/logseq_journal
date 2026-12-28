(** Coordinate the editor, attachments and mutation ownership for one draft.

    [initial] mounts the editor from a caller-supplied session and source.
    [step] consumes editor, picker and submission events without doing I/O.
    The caller installs [next] before interpreting [effects] in order and
    delivers async results on a later turn. A pending save owns its original
    mutation identity and submitted text while newer editor text stays editable. *)

module ID = Journal_ids
module Ui = Journal_view

type config = { session_number : int64; source : string }
type init_error = |

type save =
  { mutation_id : string
  ; block_id : string
  ; sibling_order : string
  ; calendar_generation : int64
  ; creation_time : Journal_time.t
  }

type capture_request =
  { calendar_generation : int64
  ; command : Journal_graph_projection.capture
  }

type input_event =
  | Rebind of int64
      (** Remount with a fresh editor session, retaining the draft value. *)
  | Replace_source of string
  | Native_edit of Ui.Event.Payload.text_edit
      (** Ignore obsolete sessions, non-increasing local revisions, future
          document revisions and exact mount echoes. *)
  | Set_task_state of Journal_model.task_state
  | Add_attachment of Journal_asset_import.staged
  | Remove_attachment of string
  | Replace_attachment of { token : string; staged : Journal_asset_import.staged }
      (** Atomically replace the pending item with [token] in its ordered slot.
          The replacement must carry a fresh token and path, keep the original
          source identity, and not duplicate another pending item. Rejected
          while Saving, retry-locked or after submission was admitted. *)
  | Save_requested of save
  | Retry_requested
  | Reuse_interrupted
  | Lock_for_retry
  | Release_rejected_attempt
      (** Only after a known-not-applied outcome was consumed and acknowledged. *)
  | Begin_submission
  | Await_confirmation
  | Finish_submission
  | Fail of string
  | Fail_attempt of { mutation_id : string; block_id : string; message : string }
  | Asset_failed of { operation : string; message : string; definitive : bool }
  | Retain_capture_chain of Journal_graph_mutation_confirmation.Pure_insertion.t
  | Retain_child_chain of
      Journal_graph_projection.create_child * Journal_graph_mutation_confirmation.Pure_insertion.t

(** [Submit_capture] requests graph admission of the given identity.
    [Discard_draft] tells the caller to remove the draft after transferring the
    original attachments. In that case [next] is the draft being discarded. *)
type output_instruction =
  | Submit_capture of capture_request
  | Discard_draft

include Stm_spec.S
  with type config := config
   and type init_error := init_error
   and type input_event := input_event
   and type output_instruction := output_instruction

val attachment_limit : int

(** Assets picked for this draft, awaiting attach-on-save. *)
val pending_attachments : t -> Journal_asset_import.staged list

val bot_page : t -> Logseq_db_types.Graph_types.bot_page option

(** Set the bot for this draft while the capture identity is editable. *)
val select_bot : t -> Logseq_db_types.Graph_types.bot_page option -> t

(** Exact draft text, or the first attachment's friendly title for a blank draft. *)
val submission_source : t -> string

(** Blank Unicode text with exactly one pending attachment, no task status and
    no Bot page: save must persist only that asset block, never a title parent. *)
val asset_only : t -> bool

(** Complete asset import intent frozen for an asset-only submission. It uses
    the host pick's asset/local/metadata IDs as the block identity. *)
val asset_import : t -> Logseq_db_types.Asset_import.t option

(** Admit an asset-only Detail submission under [target]. No candidate block or
    capture mutation identity is allocated. *)
val admit_asset
  :  t
  -> target:Logseq_db_types.Graph_types.Uuid.t
  -> t * Logseq_db_types.Asset_import.t option

(** Whether a failed draft has an attempt that can be retried under its frozen
    identity: either the original capture request or the complete asset import. *)
val can_retry : t -> bool

(** Whether the frozen asset attempt was definitively rejected by the Worker.
    Live asset failures never expose release because the Worker may own the
    prepared operation; only restart-recovered drafts without a pending
    attempt may reuse. *)
val asset_rejected : t -> bool

(** Freeze a Timeline asset-only save at its creation day without allocating a
    wrapper block, mutation or sibling order. *)
val admit_asset_save : t -> creation_time:Journal_time.t -> t

type retry =
  | Retry_capture of Journal_graph_request.t
  | Retry_asset of Logseq_db_types.Asset_import.t

val retry_attempt : t -> t * retry option

(** Whether the draft can accept another attachment. A submission may lock
    attachment ownership even after the attempt reports a failure. *)
val can_attach : t -> bool

(** For an admitted save, the captured block id and the attachments to import
    into it; [None] without a pending capture or attachments. *)
val attachment_imports : t -> (string * Journal_asset_import.staged list) option

(**
    A direct save freezes the original insertion and calendar generation.
    For an asset-only draft it instead freezes the single complete asset import
    at the original creation day and emits no capture request. [Begin_submission]
    freezes the editor source for an append whose typed request is owned by its
    parent. Attempt-bound failures match both mutation and block identifiers.
    [Asset_failed] matches the original asset import operation and keeps the
    draft retryable under the same IDs. A retry resubmits the same insertion or
    asset import. Changing task intent after an uncertain result advances only
    the status intent revision. Draft values and retained chain state are
    process-local. *)

val admit_save
  :  t
  -> mutation_id:string
  -> block_id:string
  -> sibling_order:string
  -> calendar_generation:int64
  -> creation_time:Journal_time.t
  -> t * Journal_graph_request.t option

(** Consume only a settled submission. Retain newer text as an editable draft;
    the caller transfers the original attachments before consuming this value. *)
val finish_submission : t -> t option

type phase =
  | Editing
  | Saving
  | Failed of string

val phase : t -> phase
val session_id : t -> ID.Text_input.session_id
val document_revision : t -> ID.Text_input.document_revision
val accepted_local_revision : t -> ID.Text_input.local_revision
val update_mode : t -> Ui.Text_editing.update_mode
val value : t -> Ui.Text_editing.Value.t
val source : t -> string
val shared_draft : t -> (string * Journal_time.t) option
val with_shared_draft : t -> id:string -> time:Journal_time.t -> t
val task_state : t -> Journal_model.task_state
val can_save : t -> bool

(** Whether this is a locked draft recovered without its original mutation
    request or any pending asset operation. Its text and attachments are
    preserved, but only an explicit [Reuse_interrupted] may start a new attempt;
    it cannot be retried or edited in place before that choice. *)
val can_reuse_interrupted : t -> bool

val completed_by : t -> Journal_model.t -> bool
val retry_identity_locked : t -> bool
val pending_command : t -> Journal_graph_projection.capture option
val retained_chain : t -> Journal_graph_mutation_confirmation.Pure_insertion.t option

module Test : Stm_spec.TEST
  with type t = t
   and type config = config
   and type init_error = init_error
   and type input_event = input_event
   and type output_instruction = output_instruction
   and type transition = transition
