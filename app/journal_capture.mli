(** Coordinate the editor, attachments and mutation ownership for one draft.

    {1 TLDR}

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
  | Replace_source of string
  | Native_edit of Ui.Event.Payload.text_edit
  | Set_task_state of Journal_model.task_state
  | Toggle_task_intent
  | Add_attachment of Journal_asset_import.staged
  | Remove_attachment of string
  | Clear_attachments
  | Save_requested of save
  | Retry_requested
  | Lock_for_retry
  | Release_rejected_attempt
  | Begin_submission
  | Await_confirmation
  | Finish_submission
  | Fail of string
  | Fail_attempt of { mutation_id : string; block_id : string; message : string }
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

(** {1 Minimal usage example}

    The caller supplies [config], [save] and [interpret]. [interpret] queues
    graph callbacks for a later serialized turn.
    {[
      let mount config save interpret =
        match initial config with
        | Error _ -> .
        | Ok draft ->
          let state = ref draft in
          let transition = step !state (Save_requested save) in
          state := transition.next;
          List.iter interpret transition.effects;
          state
    ]} *)

(** {1 Construction and validation} *)

val create : session_number:int64 -> source:string -> t

(** Remount the same owned draft with a fresh editor session and unchanged value. *)
val rebind : t -> session_number:int64 -> t

(** {1 Capability details} *)

module Editor : sig
  type t

  val create : session_number:int64 -> source:string -> t
  val session_id : t -> ID.Text_input.session_id
  val document_revision : t -> ID.Text_input.document_revision
  val accepted_local_revision : t -> ID.Text_input.local_revision
  val update_mode : t -> Ui.Text_editing.update_mode
  val value : t -> Ui.Text_editing.Value.t
  val source : t -> string
  val replace : t -> source:string -> t
  val apply_text_edit : t -> Ui.Event.Payload.text_edit -> t option
end

val update_source : t -> source:string -> t
val with_task_state : t -> Journal_model.task_state -> t
val toggle_task_intent : t -> t

(** Obsolete sessions, non-increasing local revisions, future document revisions
    and exact mount echoes leave the current draft unchanged. *)
val apply_text_edit : t -> Ui.Event.Payload.text_edit -> t

(** Upper bound on attachments a draft capture may hold. *)
val attachment_limit : int

(** Assets picked for this draft, awaiting attach-on-save. *)
val pending_attachments : t -> Journal_asset_import.staged list

(** Exact draft text, or the first attachment's friendly title for a blank draft. *)
val submission_source : t -> string

(** Whether the draft can accept another attachment. A submission may lock
    attachment ownership even after the attempt reports a failure. *)
val can_attach : t -> bool

val add_attachment : t -> Journal_asset_import.staged -> t
val remove_attachment : t -> token:string -> t
val clear_attachments : t -> t

(** For an admitted save, the captured block id and the attachments to import
    into it; [None] without a pending capture or attachments. *)
val attachment_imports : t -> (string * Journal_asset_import.staged list) option

(** {1 Lifecycle and recovery}

    A direct save freezes the original insertion and calendar generation.
    [Begin_submission] freezes the editor source for an append whose typed
    request is owned by its parent. Attempt-bound failures match both mutation
    and block identifiers. A retry resubmits the same insertion. Changing task
    intent after an uncertain result advances only the status intent revision.
    Draft values and retained chain state are process-local. *)

val admit_save
  :  t
  -> mutation_id:string
  -> block_id:string
  -> sibling_order:string
  -> calendar_generation:int64
  -> creation_time:Journal_time.t
  -> t * Journal_graph_request.t option

val fail : t -> message:string -> t
val fail_attempt : t -> mutation_id:string -> block_id:string -> message:string -> t
val retry : t -> t * Journal_graph_request.t option
val lock_for_retry : t -> t

(** Only after a known-not-applied outcome was consumed and acknowledged. *)
val release_rejected_attempt : t -> t

val retain_chain : t -> Journal_graph_mutation_confirmation.Pure_insertion.t -> t

val retain_child_chain : t -> command:Journal_graph_projection.create_child ->
  Journal_graph_mutation_confirmation.Pure_insertion.t -> t

(** Freeze submission ownership independently of subsequent editor changes. *)
val begin_submission : t -> t
val await_confirmation : t -> t

(** Consume only a settled submission. Retain newer text as an editable draft;
    the caller transfers the original attachments before consuming this value. *)
val finish_submission : t -> t option

(** {1 Observation and helpers} *)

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
val task_state : t -> Journal_model.task_state
val can_save : t -> bool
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
