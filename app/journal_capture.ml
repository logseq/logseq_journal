module ID = Journal_ids
module Ui = Journal_view

type phase =
  | Editing
  | Saving
  | Failed of string

module Editor = struct
  type t =
    { session_id : ID.Text_input.session_id
    ; document_revision : ID.Text_input.document_revision
    ; accepted_local_revision : ID.Text_input.local_revision
    ; update_mode : Ui.Text_editing.update_mode
    ; value : Ui.Text_editing.Value.t
    }

  let value_for_source source =
    let offset = Ui.Text_editing.Utf16.length source in
    let selection =
      Ui.Text_editing.Range.create ~text:source ~start_utf16:offset ~end_utf16:offset
    in
    Ui.Text_editing.Value.create ~text:source ~selection ()
  ;;

  let create ~session_number ~source =
    { session_id = ID.Text_input.Session_id.of_int64 session_number
    ; document_revision = ID.Text_input.Document_revision.zero
    ; accepted_local_revision = ID.Text_input.Local_revision.zero
    ; update_mode = Ui.Text_editing.Force_replace
    ; value = value_for_source source
    }
  ;;

  let session_id t = t.session_id
  let document_revision t = t.document_revision
  let accepted_local_revision t = t.accepted_local_revision
  let update_mode t = t.update_mode
  let value t = t.value
  let source t = Ui.Text_editing.Value.text t.value

  let replace t ~source =
    create
      ~session_number:
        (ID.Text_input.Session_id.to_int64 (ID.Text_input.Session_id.succ t.session_id))
      ~source
  ;;

  let value_of_edit (edit : Ui.Event.Payload.text_edit) =
    let selection =
      Ui.Text_editing.Range.create
        ~text:edit.text
        ~start_utf16:edit.selection.start_utf16
        ~end_utf16:edit.selection.end_utf16
    in
    let composing =
      Option.map
        (fun (range : Ui.Event.Payload.text_selection) ->
           Ui.Text_editing.Range.create
             ~text:edit.text
             ~start_utf16:range.start_utf16
             ~end_utf16:range.end_utf16)
        edit.composing
    in
    Ui.Text_editing.Value.create ~text:edit.text ~selection ?composing ()
  ;;

  let apply_text_edit editor (edit : Ui.Event.Payload.text_edit) =
    if
      (not (ID.Text_input.Session_id.equal editor.session_id edit.session_id))
      || ID.Text_input.Local_revision.compare
           edit.local_revision
           editor.accepted_local_revision
         <= 0
      || ID.Text_input.Document_revision.compare
           edit.base_document_revision
           editor.document_revision
         > 0
    then None
    else (
      let value = value_of_edit edit in
      if Ui.Text_editing.Value.equal value editor.value
      then None
      else
        Some
          { editor with
            document_revision =
              ID.Text_input.Document_revision.succ editor.document_revision
          ; accepted_local_revision = edit.local_revision
          ; update_mode = Ui.Text_editing.Ack
          ; value
          })
  ;;
end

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

type attempt =
  | Capture of capture_request
  | Asset of { import : Logseq_db_types.Asset_import.t; rejected : bool }

type input_event =
  | Rebind of int64
  | Replace_source of string
  | Native_edit of Ui.Event.Payload.text_edit
  | Set_task_state of Journal_model.task_state
  | Add_attachment of Journal_asset_import.staged
  | Remove_attachment of string
  | Replace_attachment of { token : string; staged : Journal_asset_import.staged }
  | Save_requested of save
  | Retry_requested
  | Reuse_interrupted
  | Lock_for_retry
  | Release_rejected_attempt
  | Begin_submission
  | Await_confirmation
  | Finish_submission
  | Fail of string
  | Fail_attempt of { mutation_id : string; block_id : string; message : string }
  | Asset_failed of { operation : string; message : string; definitive : bool }
  | Retain_capture_chain of Journal_graph_mutation_confirmation.Pure_insertion.t
  | Retain_child_chain of
      Journal_graph_projection.create_child * Journal_graph_mutation_confirmation.Pure_insertion.t

type output_instruction =
  | Submit_capture of capture_request
  | Discard_draft

type t =
  { editor : Editor.t
  ; task_state : Journal_model.task_state
  ; bot_page : Logseq_db_types.Graph_types.bot_page option
  ; phase : phase
  ; pending : attempt option
  ; submitted_source : string option
  ; retry_identity_locked : bool
  ; retained_chain : Journal_graph_mutation_confirmation.Pure_insertion.t option
  ; pending_attachments : Journal_asset_import.staged list
  ; shared_draft : (string * Journal_time.t) option
  }

type transition = { next : t; effects : output_instruction list }

let initial ({ session_number; source } : config) : (t, init_error) result =
  Ok
    { editor = Editor.create ~session_number ~source
    ; task_state = Journal_model.No_status
    ; bot_page = None
    ; phase = Editing
    ; pending = None
    ; submitted_source = None
    ; retry_identity_locked = false
    ; retained_chain = None
    ; pending_attachments = []
    ; shared_draft = None
    }
;;

let session_id t = Editor.session_id t.editor
let document_revision t = Editor.document_revision t.editor
let accepted_local_revision t = Editor.accepted_local_revision t.editor
let update_mode t = Editor.update_mode t.editor
let value t = Editor.value t.editor
let source t = Editor.source t.editor
let shared_draft t = t.shared_draft
let with_shared_draft t ~id ~time = { t with shared_draft = Some (id, time) }
let task_state t = t.task_state
let bot_page t = t.bot_page
let bot_page_uuid t =
  Option.map (fun (page : Logseq_db_types.Graph_types.bot_page) -> page.uuid) t.bot_page
;;
let phase t = t.phase
let retry_identity_locked t = t.retry_identity_locked
let retained_chain t = t.retained_chain
let pending_command t =
  match t.pending with Some (Capture request) -> Some request.command | _ -> None

let asset_import t =
  match t.pending with Some (Asset { import; _ }) -> Some import | _ -> None

let asset_rejected t =
  match t.pending with Some (Asset { rejected; _ }) -> rejected | _ -> false

let remount_editor t session_number =
  let session_number =
    Int64.max
      session_number
      (Int64.succ (ID.Text_input.Session_id.to_int64 (session_id t)))
  in
  { t with
    editor = { (Editor.create ~session_number ~source:(source t)) with value = value t }
  }
;;

(* Unicode White_Space, shared by button admission and attachment-only naming.
   Do not trim meaningful drafts or treat format characters as whitespace. *)
let source_is_blank source =
  let whitespace code =
    (code >= 0x0009 && code <= 0x000d)
    || (code >= 0x2000 && code <= 0x200a)
    || match code with
       | 0x0020 | 0x0085 | 0x00a0 | 0x1680
       | 0x2028 | 0x2029 | 0x202f | 0x205f | 0x3000 -> true
       | _ -> false
  in
  let rec loop offset =
    if offset = String.length source then true
    else (
      let decoded = String.get_utf_8_uchar source offset in
      Uchar.utf_decode_is_valid decoded
      && whitespace (Uchar.to_int (Uchar.utf_decode_uchar decoded))
      && loop (offset + Uchar.utf_decode_length decoded))
  in
  loop 0
;;

let clear_empty_share t =
  if Option.is_some t.shared_draft
     && t.phase = Editing && not t.retry_identity_locked
     && t.pending_attachments = [] && source_is_blank (source t)
  then { t with shared_draft = None }
  else t
;;

let can_save t =
  t.phase = Editing && t.submitted_source=None && ((not (source_is_blank (source t))) || t.pending_attachments <> [])

let asset_only t =
  source_is_blank (source t)
  && match t.pending_attachments with
     | [ _ ] -> t.task_state = Journal_model.No_status && Option.is_none t.bot_page
     | [] | _ :: _ :: _ -> false
;;

let can_retry t =
  match t.phase, t.pending with
  | Failed _, Some _ -> true
  | _ -> false

let can_reuse_interrupted t =
  t.retry_identity_locked
  && match t.phase, t.pending with
     | Failed _, None -> Option.is_none t.submitted_source
     | Failed _, Some (Asset _) -> false
     | Failed _, Some (Capture _) | Editing, _ | Saving, _ -> false
;;

let replace_attempt t =
  match t.phase with
  | Failed _ -> { t with phase = Editing; pending = None }
  | Editing | Saving -> t
;;


let select_bot t bot_page =
  if t.phase = Saving || t.retry_identity_locked || t.bot_page = bot_page
  then t
  else { (replace_attempt t) with bot_page }
;;

let attachment_limit = 9
let pending_attachments t = t.pending_attachments

let can_attach t =
  (not t.retry_identity_locked)
  && t.phase <> Saving
  && List.length t.pending_attachments < attachment_limit
;;

let submission_source t =
  match source_is_blank (source t), t.pending_attachments with
  | true, first :: _ -> Journal_asset_import.staged_title first
  | _ -> source t
;;

let admitted_source t = match t.submitted_source,t.pending_attachments with
  |Some source,first::_ when source_is_blank source->Journal_asset_import.staged_title first
  |Some source,_->source
  |None,_->submission_source t
;;

let duplicate_attachment t staged =
  List.exists
    (fun owned ->
       String.equal
         (Journal_asset_import.staged_token owned)
         (Journal_asset_import.staged_token staged)
       ||
       match
         ( Journal_asset_import.staged_source_identity owned
         , Journal_asset_import.staged_source_identity staged )
       with
       | Some left, Some right -> String.equal left right
       | _ -> false)
    t.pending_attachments
;;

let replace_attachment t ~token staged =
  match
    List.find_opt
      (fun owned -> String.equal (Journal_asset_import.staged_token owned) token)
      t.pending_attachments
  with
  | None -> None
  | Some previous ->
    let fresh_token =
      not
        (List.exists
           (fun owned ->
              String.equal
                (Journal_asset_import.staged_token owned)
                (Journal_asset_import.staged_token staged))
           t.pending_attachments)
    in
    let fresh_path =
      not
        (List.exists
           (fun owned ->
              String.equal
                (Journal_asset_import.staged_path owned)
                (Journal_asset_import.staged_path staged))
           t.pending_attachments)
    in
    let same_source_identity =
      Option.equal String.equal
        (Journal_asset_import.staged_source_identity previous)
        (Journal_asset_import.staged_source_identity staged)
    in
    let unique_source_identity =
      match Journal_asset_import.staged_source_identity staged with
      | None -> true
      | Some identity ->
        not
          (List.exists
             (fun owned ->
                not
                  (String.equal (Journal_asset_import.staged_token owned) token)
                &&
                match Journal_asset_import.staged_source_identity owned with
                | Some other -> String.equal identity other
                | None -> false)
             t.pending_attachments)
    in
    if fresh_token && fresh_path && same_source_identity && unique_source_identity
    then
      Some
        (List.map
           (fun owned ->
              if String.equal (Journal_asset_import.staged_token owned) token
              then staged
              else owned)
           t.pending_attachments)
    else None
;;

let set_task_state t task_state =
  if t.phase = Saving || t.task_state = task_state
  then t
  else if t.retry_identity_locked
  then (
    match t.pending with
    | Some (Capture request) ->
      let pending =
        Some
          (Capture
             { request with
               command =
                 { request.command with
                   task_state
                 ; status_intent_revision = Int64.succ request.command.status_intent_revision
                 }
             })
      in
      { t with task_state; pending }
    | Some (Asset _) -> t
    | None -> { t with task_state })
  else (
    let t = replace_attempt t in
    { t with task_state })
;;

let change_editor t edit =
  if Option.is_none t.submitted_source && (t.phase = Saving || t.retry_identity_locked)
  then t
  else
    match edit t.editor with
    | None -> t
    | Some editor when Option.is_some t.submitted_source -> { t with editor }
    | Some editor -> clear_empty_share { (replace_attempt t) with editor }
;;

let completed_by t block =
  match pending_command t with
  | Some command -> command.block_id = Journal_model.id block
  | None -> false
;;

let attachment_imports t =
  match pending_command t, t.pending_attachments with
  | Some command, _ :: _ ->
    Some (command.block_id, t.pending_attachments)
  | _ -> None
;;


let begin_attempt t =
  { t with submitted_source = Some (source t); phase = Saving; retry_identity_locked = true }
;;

let release_attempt t =
  { t with
    retry_identity_locked = false
  ; pending = None
  ; submitted_source = None
  ; retained_chain = None
  ; phase = Editing
  }
;;

let make_request t (save : save) =
  { calendar_generation = save.calendar_generation
  ; command =
      { mutation_id = save.mutation_id
      ; block_id = save.block_id
      ; sibling_order = save.sibling_order
      ; source = submission_source t
      ; task_state = t.task_state
      ; bot_page = bot_page_uuid t
      ; status_confirmation = t.task_state <> Journal_model.No_status
      ; status_intent_revision = 0L
      ; creation_time = save.creation_time
      ; children = []
      }
  }
;;

let admit_asset_with t ~convert =
  if can_save t && asset_only t
  then
    match t.pending_attachments with
    | [ staged ] ->
      (match convert staged with
       | None -> t, None
       | Some import ->
         ( { (begin_attempt t) with pending = Some (Asset { import; rejected = false }) }
         , Some import ))
    | [] | _ :: _ :: _ -> t, None
  else t, None
;;

let admit_asset t ~target =
  admit_asset_with t ~convert:(fun staged ->
    Some (Journal_asset_import.to_import staged ~target))
;;

let admit_asset_save t ~creation_time =
  fst
    (admit_asset_with t ~convert:(fun staged ->
       Journal_asset_import.to_journal_import staged
         ~day:(Journal_time.local_day creation_time)))
;;

let keep_chain t chain matches =
  match t.retained_chain with
  | Some previous when previous == chain -> t
  | _ when matches () -> { t with retained_chain = Some chain; retry_identity_locked = true }
  | _ -> t
;;

let step t event =
  let state next = { next; effects = [] } in
  match event with
  | Rebind session_number -> state (remount_editor t session_number)
  | Replace_source new_source ->
    state
      (change_editor t (fun editor ->
         if String.equal (source t) new_source
         then None
         else Some (Editor.replace editor ~source:new_source)))
  | Native_edit edit -> state (change_editor t (fun editor -> Editor.apply_text_edit editor edit))
  | Set_task_state task_state -> state (set_task_state t task_state)
  | Add_attachment staged when can_attach t && not (duplicate_attachment t staged) ->
    state { (replace_attempt t) with pending_attachments = t.pending_attachments @ [ staged ] }
  | Remove_attachment token when Option.is_none t.submitted_source ->
    let pending_attachments =
      List.filter
        (fun staged -> not (String.equal (Journal_asset_import.staged_token staged) token))
        t.pending_attachments
    in
    state (clear_empty_share { t with pending_attachments })
  | Replace_attachment { token; staged }
    when Option.is_none t.submitted_source
         && t.phase <> Saving
         && not t.retry_identity_locked ->
    (match replace_attachment t ~token staged with
     | None -> state t
     | Some pending_attachments ->
       state { (replace_attempt t) with pending_attachments })
  | Save_requested save when can_save t ->
    if asset_only t then
      state (admit_asset_save t ~creation_time:save.creation_time)
    else
      let request = make_request t save in
      { next = { (begin_attempt t) with pending = Some (Capture request) }
      ; effects = [ Submit_capture request ]
      }
  | Retry_requested ->
    (match t.phase, t.pending with
     | Failed _, Some (Capture request) ->
       { next = { t with phase = Saving }; effects = [ Submit_capture request ] }
     | Failed _, Some (Asset { import; _ }) ->
       { next = { t with phase = Saving; pending = Some (Asset { import; rejected = false }) }; effects = [] }
     | _ -> state t)
  | Reuse_interrupted when can_reuse_interrupted t ->
    state
      { t with
        phase = Editing
      ; pending = None
      ; submitted_source = None
      ; retry_identity_locked = false
      ; retained_chain = None
      }
  | Reuse_interrupted -> state t
  | Lock_for_retry -> state { t with retry_identity_locked = true }
  | Release_rejected_attempt -> state (release_attempt t)
  | Begin_submission -> state (begin_attempt t)
  | Await_confirmation when Option.is_some t.submitted_source ->
    state { t with phase = Saving; retry_identity_locked = true }
  | Finish_submission ->
    (match t.submitted_source with
     | Some submitted when not (String.equal submitted (source t)) ->
       state { (release_attempt t) with
         pending_attachments = []; bot_page = None; shared_draft = None }
     | _ -> { next = t; effects = [ Discard_draft ] })
  | Fail message
    when Option.is_some t.pending || Option.is_some t.submitted_source || t.retry_identity_locked ->
    state { t with phase = Failed message; retry_identity_locked = true }
  | Asset_failed { operation; message; definitive } ->
    (match t.pending with
     | Some (Asset { import; _ })
       when String.equal
              (Logseq_db_types.Graph_types.Uuid.to_string import.operation)
              operation
            && t.phase <> Editing ->
       state
         { t with
           phase = Failed message
         ; retry_identity_locked = true
         ; pending = Some (Asset { import; rejected = definitive })
         }
     | _ -> state t)
  | Fail_attempt { mutation_id; block_id; message } ->
    (match pending_command t with
     | Some command when command.mutation_id = mutation_id && command.block_id = block_id ->
       state { t with phase = Failed message; retry_identity_locked = true }
     | _ -> state t)
  | Retain_capture_chain chain ->
    state
      (keep_chain t chain (fun () ->
         Option.exists
           (Journal_graph_mutation_confirmation.Pure_insertion.matches_capture chain)
           (pending_command t)))
  | Retain_child_chain (command, chain) ->
    state
      (keep_chain t chain (fun () ->
         Journal_graph_mutation_confirmation.Pure_insertion.matches_child chain command
         && admitted_source t = command.source))
  | Add_attachment _ | Remove_attachment _ | Replace_attachment _
  | Save_requested _ | Await_confirmation | Fail _ -> state t
;;


let show_input_event = function
  | Rebind _ -> "Rebind"
  | Replace_source _ -> "Replace_source"
  | Native_edit _ -> "Native_edit"
  | Set_task_state _ -> "Set_task_state"
  | Add_attachment _ -> "Add_attachment"
  | Remove_attachment _ -> "Remove_attachment"
  | Replace_attachment _ -> "Replace_attachment"
  | Save_requested _ -> "Save_requested"
  | Retry_requested -> "Retry_requested"
  | Reuse_interrupted -> "Reuse_interrupted"
  | Lock_for_retry -> "Lock_for_retry"
  | Release_rejected_attempt -> "Release_rejected_attempt"
  | Begin_submission -> "Begin_submission"
  | Await_confirmation -> "Await_confirmation"
  | Finish_submission -> "Finish_submission"
  | Fail _ -> "Fail"
  | Fail_attempt _ -> "Fail_attempt"
  | Asset_failed _ -> "Asset_failed"
  | Retain_capture_chain _ -> "Retain_capture_chain"
  | Retain_child_chain _ -> "Retain_child_chain"
;;

let show t =
  let phase = match t.phase with Editing -> "Editing" | Saving -> "Saving" | Failed _ -> "Failed" in
  Printf.sprintf "%s (submitted=%b, pending=%b, locked=%b, attachments=%d)"
    phase (Option.is_some t.submitted_source) (Option.is_some t.pending)
    t.retry_identity_locked (List.length t.pending_attachments)
;;

let finish_submission t =
  match step t Finish_submission with
  | { next; effects = [] } -> Some next
  | { effects = [ Discard_draft ]; _ } -> None
  | _ -> assert false
;;

let graph_save_result = function
  | { next; effects = [] } -> next, None
  | { next; effects = [ Submit_capture { calendar_generation; command } ] } ->
    next, Some (Journal_graph_request.Capture { calendar_generation; command })
  | _ -> assert false
;;

let admit_save t ~mutation_id ~block_id ~sibling_order ~calendar_generation ~creation_time =
  step t (Save_requested { mutation_id; block_id; sibling_order; calendar_generation; creation_time })
  |> graph_save_result

type retry =
  | Retry_capture of Journal_graph_request.t
  | Retry_asset of Logseq_db_types.Asset_import.t

let retry_attempt t =
  match step t Retry_requested with
  | { next; effects = [] } ->
    (match t.pending with
     | Some (Asset { import; _ }) when next.phase = Saving ->
       next, Some (Retry_asset import)
     | _ -> next, None)
  | { next; effects = [ Submit_capture { calendar_generation; command } ] } ->
    next, Some (Retry_capture (Journal_graph_request.Capture { calendar_generation; command }))
  | _ -> assert false

module Test : Stm_spec.TEST
  with type t = t
   and type config = config
   and type init_error = init_error
   and type input_event = input_event
   and type output_instruction = output_instruction
   and type transition = transition = struct
  type nonrec t = t
  type nonrec config = config
  type nonrec init_error = init_error
  type nonrec input_event = input_event
  type nonrec output_instruction = output_instruction
  type nonrec transition = transition = { next : t; effects : output_instruction list }

  let initial = initial
  let step = step
  let show = show
  let show_input_event = show_input_event

  let precond t = function
    | Begin_submission -> can_save t
    | Await_confirmation | Finish_submission -> Option.is_some t.submitted_source
    | Lock_for_retry -> t.phase = Editing && not t.retry_identity_locked
    | Reuse_interrupted -> can_reuse_interrupted t
    | Release_rejected_attempt -> t.retry_identity_locked
    | _ -> true
  ;;

  let same_state expected actual =
    expected.editor = actual.editor
    && expected.task_state = actual.task_state
    && expected.bot_page = actual.bot_page
    && expected.phase = actual.phase
    && expected.pending = actual.pending
    && expected.submitted_source = actual.submitted_source
    && expected.retry_identity_locked = actual.retry_identity_locked
    && Option.equal ( == ) expected.retained_chain actual.retained_chain
    && expected.pending_attachments = actual.pending_attachments
    && expected.shared_draft = actual.shared_draft
  ;;

  let normalized_edit t (edit : Ui.Event.Payload.text_edit) =
    let edited_value = Editor.value_of_edit edit in
    if edit.session_id = session_id t
       && edit.local_revision > accepted_local_revision t
       && edit.base_document_revision <= document_revision t
       && not (Ui.Text_editing.Value.equal edited_value (value t))
    then Some edited_value
    else None
  ;;

  let postcond before event { next; effects } =
    let unchanged = next == before && effects = [] in
    let only expected = effects = [] && same_state expected next in
    let only_editor valid =
      let phase, pending =
        match before.phase, before.submitted_source with
        | Failed _, None -> Editing, None
        | _ -> before.phase, before.pending
      in
      valid && only (clear_empty_share { before with editor = next.editor; phase; pending })
    in
    let blocked_editor =
      before.submitted_source = None && (before.phase = Saving || before.retry_identity_locked)
    in
    let submitted pending =
      same_state
        { before with phase = Saving; pending; submitted_source = Some (source before)
        ; retry_identity_locked = true }
        next
    in
    let released ?(shared_draft = before.shared_draft) attachments bot_page =
      only
        { before with phase = Editing; pending = None
        ; retained_chain = None
        ; submitted_source = None; retry_identity_locked = false
        ; pending_attachments = attachments; bot_page; shared_draft }
    in
    let failed message =
      only { before with phase = Failed message; retry_identity_locked = true }
    in
    let retained chain matches =
      if Option.exists (fun previous -> previous == chain) before.retained_chain || not matches
      then unchanged
      else only { before with retained_chain = Some chain; retry_identity_locked = true }
    in
    match event with
    | Rebind session ->
      let old = ID.Text_input.Session_id.to_int64 (session_id before) in
      ID.Text_input.Session_id.to_int64 (session_id next) = max session (Int64.succ old)
      && Ui.Text_editing.Value.equal (value before) (value next)
      && document_revision next = ID.Text_input.Document_revision.zero
      && accepted_local_revision next = ID.Text_input.Local_revision.zero
      && update_mode next = Force_replace
      && only { before with editor = next.editor }
    | Replace_source text ->
      if blocked_editor || text = source before
      then unchanged
      else
        let caret = Ui.Text_editing.Value.selection (value next) in
        let offset = Ui.Text_editing.Utf16.length text in
        only_editor
          (source next = text
           && update_mode next = Force_replace
           && accepted_local_revision next = ID.Text_input.Local_revision.zero
           && document_revision next = ID.Text_input.Document_revision.zero
           && session_id next = ID.Text_input.Session_id.succ (session_id before)
           && Ui.Text_editing.Range.start_utf16 caret = offset
           && Ui.Text_editing.Range.end_utf16 caret = offset
           && Ui.Text_editing.Value.composing (value next) = None)
    | Native_edit edit ->
      (match normalized_edit before edit with
       | Some edited_value when not blocked_editor ->
         only_editor
           (Ui.Text_editing.Value.equal (value next) edited_value
            && session_id next = session_id before
            && update_mode next = Ack
            && accepted_local_revision next = edit.local_revision
            && document_revision next = ID.Text_input.Document_revision.succ (document_revision before))
       | _ -> unchanged)
    | Set_task_state task_state ->
      if before.phase = Saving || task_state = before.task_state
      then unchanged
      else (
        match before.pending with
        | Some (Asset _) when before.retry_identity_locked -> unchanged
        | _ ->
          let phase, pending =
            match before.pending with
            | Some (Capture original) ->
              before.phase,
              Some (Capture { original with command =
                { original.command with task_state
                ; status_intent_revision = Int64.succ original.command.status_intent_revision } })
            | Some (Asset _) | None ->
              (if before.retry_identity_locked then before.phase else Editing), None
          in
          only { before with task_state; phase; pending })

    | Add_attachment staged ->
      let module Asset = Journal_asset_import in
      let duplicates other =
        Asset.staged_token other = Asset.staged_token staged
        || Option.equal String.equal
             (Asset.staged_source_identity other) (Asset.staged_source_identity staged)
           && Option.is_some (Asset.staged_source_identity staged)
      in
      if before.retry_identity_locked || before.phase = Saving
         || List.length before.pending_attachments >= attachment_limit
         || List.exists duplicates before.pending_attachments
      then unchanged
      else only { before with phase = Editing; pending_attachments = before.pending_attachments @ [ staged ] }
    | Remove_attachment token ->
      if Option.is_some before.submitted_source
      then unchanged
      else only (clear_empty_share { before with pending_attachments =
        List.filter (fun staged -> Journal_asset_import.staged_token staged <> token)
          before.pending_attachments })
    | Replace_attachment { token; staged } ->
      if Option.is_some before.submitted_source
         || before.phase = Saving
         || before.retry_identity_locked
      then unchanged
      else
        (match replace_attachment before ~token staged with
         | None -> unchanged
         | Some pending_attachments ->
           only { before with phase = Editing; pending = None; pending_attachments })
    | Save_requested save ->
      if before.phase <> Editing || Option.is_some before.submitted_source
         || (source_is_blank (source before) && before.pending_attachments = [])
      then unchanged
      else if asset_only before then
        let expected =
          match before.pending_attachments with
          | [ staged ] ->
            Journal_asset_import.to_journal_import staged
              ~day:(Journal_time.local_day save.creation_time)
          | [] | _ :: _ :: _ -> None
        in
        (match expected with
         | None -> unchanged
         | Some import ->
           effects = []
           && same_state
                { before with
                  phase = Saving
                ; pending = Some (Asset { import; rejected = false })
                ; submitted_source = Some (source before)
                ; retry_identity_locked = true
                }
                next)
      else
        (match effects with
         | [ Submit_capture ({ command; calendar_generation } as request) ] ->
           submitted (Some (Capture request))
           && calendar_generation = save.calendar_generation
           && command.mutation_id = save.mutation_id
           && command.block_id = save.block_id
           && command.sibling_order = save.sibling_order
           && Journal_time.equal command.creation_time save.creation_time
           && command.source =
              (match before.pending_attachments with
               | staged :: _ when source_is_blank (source before) ->
                 Journal_asset_import.staged_title staged
               | _ -> source before)
           && command.task_state = before.task_state
           && command.bot_page = bot_page_uuid before
           && command.status_confirmation = (before.task_state <> Journal_model.No_status)
           && command.status_intent_revision = 0L
           && command.children = []
         | _ -> false)
    | Retry_requested ->
      (match before.phase, before.pending with
       | Failed _, Some (Capture request) ->
         effects = [ Submit_capture request ] && same_state { before with phase = Saving } next
       | Failed _, Some (Asset { import; _ }) ->
         effects = []
         && same_state
              { before with phase = Saving; pending = Some (Asset { import; rejected = false }) }
              next
       | _ -> unchanged)
    | Reuse_interrupted ->
      if can_reuse_interrupted before
      then
        effects = []
        && only
             { before with
               phase = Editing
             ; pending = None
             ; submitted_source = None
             ; retry_identity_locked = false
             ; retained_chain = None
             }
      else unchanged
    | Lock_for_retry -> only { before with retry_identity_locked = true }
    | Release_rejected_attempt -> released before.pending_attachments before.bot_page
    | Begin_submission -> effects = [] && submitted before.pending
    | Await_confirmation ->
      if before.submitted_source = None
      then unchanged
      else only { before with phase = Saving; retry_identity_locked = true }
    | Finish_submission ->
      if Option.exists (fun submitted -> submitted <> source before) before.submitted_source
      then released ~shared_draft:None [] None
      else next == before && effects = [ Discard_draft ]
    | Fail message ->
      if before.retry_identity_locked || Option.is_some before.submitted_source || Option.is_some before.pending
      then failed message
      else unchanged
    | Fail_attempt { mutation_id; block_id; message } ->
      if Option.exists
           (fun (command : Journal_graph_projection.capture) ->
              (command.mutation_id, command.block_id) = (mutation_id, block_id))
           (pending_command before)
      then failed message
      else unchanged
    | Asset_failed { operation; message; definitive } ->
      (match before.pending with
       | Some (Asset { import; _ })
         when Logseq_db_types.Graph_types.Uuid.to_string import.operation = operation
              && before.phase <> Editing ->
         only
           { before with
             phase = Failed message
           ; retry_identity_locked = true
           ; pending = Some (Asset { import; rejected = definitive })
           }
       | _ -> unchanged)
    | Retain_capture_chain chain ->
      retained chain
        (Option.exists
           (Journal_graph_mutation_confirmation.Pure_insertion.matches_capture chain)
           (pending_command before))
    | Retain_child_chain (command, chain) ->
      let owned_source = Option.value before.submitted_source ~default:(source before) in
      let insertion_source =
        match before.pending_attachments with
        | first :: _ when source_is_blank owned_source -> Journal_asset_import.staged_title first
        | _ -> owned_source
      in
      retained chain
        (command.source = insertion_source
         && Journal_graph_mutation_confirmation.Pure_insertion.matches_child chain command)
  ;;

  let test_edit t salt =
    let text = Printf.sprintf "New draft 中文 %d" salt in
    let offset = Ui.Text_editing.Utf16.length text in
    let selection : Ui.Event.Payload.text_selection = { start_utf16 = offset; end_utf16 = offset } in
    let edit : Ui.Event.Payload.text_edit =
      { session_id = session_id t
      ; local_revision = ID.Text_input.Local_revision.succ (accepted_local_revision t)
      ; base_document_revision = document_revision t
      ; text
      ; selection
      ; composing = Some { start_utf16 = offset - 1; end_utf16 = offset }
      }
    in
    match salt mod 4 with
    | 0 -> { edit with session_id = ID.Text_input.Session_id.succ edit.session_id }
    | 1 -> { edit with local_revision = accepted_local_revision t }
    | 2 -> { edit with base_document_revision = ID.Text_input.Document_revision.succ (document_revision t) }
    | _ -> edit
  ;;

  let test_picks = lazy (
    List.init (attachment_limit + 2) (fun index ->
      let wire = Printf.sprintf
        {|{"action":"picked","selection":{"operation":"70000000-0000-4000-a000-%012x","asset":"70000000-0000-4000-a000-00000000a001","localMutation":"70000000-0000-4000-a000-00000000a002","metadataMutation":"70000000-0000-4000-a000-00000000a003","path":"/tmp/fake.png","title":"Pick %d.png","type":"png","sourceIdentity":"pick-%d"}}|}
        index index (max 1 index)
      in
      match Journal_asset_import.decode_event wire with
      | Ok (Picked (staged, _)) -> staged
      | _ -> failwith "Capture TEST could not decode its staged fixture"))
  ;;

  let arb_input_event t =
    let open QCheck.Gen in
    let gen =
      int_range 0 1_000_000 >>= fun salt ->
      let save =
        { mutation_id = Printf.sprintf "70000000-0000-4000-9000-%012x" salt
        ; block_id = Printf.sprintf "70000000-0000-4000-a000-%012x" salt
        ; sibling_order = "a0"
        ; calendar_generation = 1L
        ; creation_time = Journal_time.create ~instant_unix_ms:1_735_689_600_000L
            ~local_day:20250101 ~local_minute_of_day:0 |> Result.get_ok
        }
      in
      let candidates =
        [ Rebind (ID.Text_input.Session_id.to_int64 (session_id t))
        ; Replace_source (Printf.sprintf "Draft %d" salt)
        ; Replace_source " \t"
        ; Replace_source (Option.value t.submitted_source ~default:(source t))
        ; Native_edit (test_edit t salt)
        ; Set_task_state Journal_model.No_status
        ; Set_task_state Journal_model.Default_status
        ; Add_attachment (List.nth (Lazy.force test_picks) (salt mod (attachment_limit + 2)))
        ; Save_requested save
        ; Begin_submission
        ; Lock_for_retry
        ; Reuse_interrupted
        ; Release_rejected_attempt
        ; Await_confirmation
        ; Finish_submission
        ]
      in
      let candidates =
        match t.pending_attachments with
        | staged :: _ ->
          let replacement () =
            let identity =
              Printf.sprintf
                {|{"action":"picked","selection":{"operation":"71000000-0000-4000-a000-%012x","asset":"71000000-0000-4000-a000-%012x","localMutation":"71000000-0000-4000-a000-%012x","metadataMutation":"71000000-0000-4000-a000-%012x","path":"/pure-fixture/replacement-%d.png","title":"Replacement.png","type":"png"%s}}|}
                salt (salt + 1) (salt + 2) (salt + 3) salt
                (match Journal_asset_import.staged_source_identity staged with
                 | Some value -> Printf.sprintf ",\"sourceIdentity\":%S" value
                 | None -> "")
            in
            match Journal_asset_import.decode_event identity with
            | Ok (Picked (fresh, _)) ->
              Some
                (Replace_attachment
                   { token = Journal_asset_import.staged_token staged; staged = fresh })
            | _ -> None
          in
          Remove_attachment (Journal_asset_import.staged_token staged)
          :: (match replacement () with Some event -> [ event ] | None -> [])
          @ candidates
        | [] -> candidates
      in
      let candidates =
        match pending_command t, t.phase with
        | Some _, Failed _ -> Retry_requested :: candidates
        | Some command, _ ->
          Fail_attempt { mutation_id = command.mutation_id; block_id = command.block_id; message = "Failed" }
          :: Fail_attempt { mutation_id = "stale"; block_id = command.block_id; message = "Stale" }
          :: candidates
        | None, _ -> (
          match t.pending with
          | Some (Asset { import; _ }) ->
            Asset_failed
              { operation = Logseq_db_types.Graph_types.Uuid.to_string import.operation
              ; message = "Asset failed"
              ; definitive = false
              }
            :: Asset_failed
                 { operation = Logseq_db_types.Graph_types.Uuid.to_string import.operation
                 ; message = "Asset rejected"
                 ; definitive = true
                 }
            :: Asset_failed { operation = "stale"; message = "Stale asset"; definitive = false }
            :: (match t.phase with
                | Failed _ -> Retry_requested
                | Editing | Saving -> Await_confirmation)
            :: candidates
          | Some (Capture _) -> candidates
          | None when t.retry_identity_locked -> Fail "Interrupted" :: candidates
          | None -> candidates)
      in
      oneof_list (List.filter (precond t) candidates)
    in
    QCheck.make ~print:show_input_event gen
  ;;
end
