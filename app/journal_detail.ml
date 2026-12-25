module ID = Journal_ids
module Ui = Journal_view
module Blocks = Map.Make (String)

type mode =
  | Reading
  | Saving_child
  | Failed of string

type branch =
  { children : string list
  ; appended : string list
  ; continuation : Journal_graph_projection.block_cursor option
  ; loaded : bool
  ; pending : (int64 * Journal_graph_projection.block_cursor option) option
  ; pending_blocks : Journal_model.t Blocks.t option
  ; error : string option
  }

type bot_reply_state =
  { expanded : bool
  }

type row =
  | Block of
      { block : Journal_model.t
      ; depth : int
      ; hidden : bool
      ; bot_reply : bot_reply_state option
      }
  | More of
      { parent_id : string
      ; depth : int
      ; hidden : bool
      ; loading : bool
      ; enabled : bool
      ; error : string option
      }

type row_snapshot =
  { snapshot_blocks : Journal_model.t Blocks.t
  ; snapshot_branches : branch Blocks.t
  ; snapshot_session : int64
  ; snapshot_bot_reply_expansions : bool Blocks.t
  ; values : row list
  ; indexed : row array
  ; reading : bool
  }

type t =
  { root_id : string
  ; blocks : Journal_model.t Blocks.t
  ; branches : branch Blocks.t
  ; session_number : int64
  ; next_request : int64
  ; automatic_reads : int
  ; materialized_blocks : int
  ; visible_range : (int64 * int64) option
  ; row_snapshot : row_snapshot option ref
  ; mode : mode
  ; pending : Journal_graph_request.t option
  ; child_capture : Journal_capture.t option
  ; child_error : string option
  ; composer_revision : int64
  ; reveal_id : string option
  ; reveal_token : int64 option
  ; reveal_outcome : Ui.View.Native_list.outcome option
  ; scroll_revision : int64
  ; at_bottom : bool
  ; bottom_scroll : (int64 * string) option
  ; bot_reply_expansions : bool Blocks.t
  }

type child_admission =
  { mutation_id : string
  ; calendar_generation : int64
  ; block_id : string
  ; sibling_order : string
  ; creation_time : Journal_time.t
  }

type input_event =
  | Observe_visible_range of int64 * int64
  | Observe_bottom of bool
  | Request_bottom
  | Load_next
  | Load_initial_next
  | Load_more of string
  | Loaded of int64 * Journal_graph_projection.detail
  | Load_failed of int64 * bool * string
  | Append_failed of string * string
  | Asset_failed of { operation : string; message : string; definitive : bool }
  | Admit_child of child_admission
  | Admit_asset_child
  | Asset_committed of string
  | Retry_child
  | Reuse_child_draft
  | Edit_child_source of string
  | Edit_child of Ui.Event.Payload.text_edit
  | Set_child_task of Journal_model.task_state
  | Toggle_child_task of Journal_model.task_state
  | Toggle_bot_reply of string
  | Child_created of { child : Journal_model.t; parent : Journal_model.t }

type output_instruction = Journal_graph_request.t

type config =
  { session_number : int64
  ; projection : Journal_graph_projection.detail
  }

type init_error = |

type transition =
  { next : t
  ; effects : output_instruction list
  }

type retained_composer =
  { draft_parent : string
  ; draft_capture : Journal_capture.t
  ; draft_mode : mode
  ; draft_pending : Journal_graph_request.t option
  ; draft_projection : (Journal_model.t * Journal_model.t) option
  ; draft_error : string option
  }

let recover_composer ~parent capture =
  { draft_parent=parent;draft_capture=capture;draft_mode=Reading;draft_pending=None;
    draft_projection=None;draft_error=None }

let invalidate_rows (t : t) = { t with row_snapshot = ref None }

let equal_presentation (left : t) (right : t) =
  left == right
  || (left.root_id = right.root_id
      && left.blocks == right.blocks
      && left.branches == right.branches
      && left.session_number = right.session_number
      && left.mode = right.mode
      && left.child_error = right.child_error
      && left.composer_revision = right.composer_revision
      && left.reveal_id = right.reveal_id
      && left.reveal_token = right.reveal_token
      && left.at_bottom = right.at_bottom
      && left.bottom_scroll = right.bottom_scroll
      && left.bot_reply_expansions == right.bot_reply_expansions)
;;

let pending_child pending block_id =
  match pending with
  | Some (Journal_graph_request.Create_child command) -> command.block_id = block_id
  | _ -> false
;;

let matching_child pending ~root_id ~child ~parent =
  match pending with
  | Some (Journal_graph_request.Create_child command) ->
    command.block_id = Journal_model.id child
    && command.parent_block_id = Journal_model.id parent
    && command.parent_block_id = root_id
    && Journal_model.page_id child = Journal_model.page_id parent
    && (Journal_model.parent_id child = Some root_id
        || (Journal_model.id parent = Journal_model.page_id parent
            && Journal_model.page_id child = root_id
            && Journal_model.parent_id child = None))
  | _ -> false
;;

let matching_asset_capture capture ~root_id ~child ~parent =
  String.equal (Journal_model.id parent) root_id
  && match Journal_capture.asset_import capture with
     | Some import ->
       String.equal (Journal_model.id child)
         (Logseq_db_types.Graph_types.Uuid.to_string import.asset)
       && String.equal
            (Logseq_db_types.Graph_types.Uuid.to_string import.target)
            root_id
     | None -> false
;;

let retain_composer (t : t) =
  Option.map
    (fun capture ->
       { draft_parent = t.root_id
       ; draft_capture = capture
       ; draft_mode = t.mode
       ; draft_pending = t.pending
       ; draft_projection = None
       ; draft_error = t.child_error
       })
    t.child_capture
;;


let complete_retained_composer draft ~child ~parent =
  if matching_child draft.draft_pending ~root_id:draft.draft_parent ~child ~parent
     || matching_asset_capture draft.draft_capture ~root_id:draft.draft_parent ~child ~parent
  then Option.map(fun capture->{draft with draft_capture=capture;draft_mode=Reading;
    draft_pending=None;draft_error=None;draft_projection=None})
      (Journal_capture.finish_submission draft.draft_capture)
  else Some draft
;;

let lock_retained_attempt draft ~message =
  match draft.draft_pending with
  | Some (Journal_graph_request.Create_child _) ->
    { draft with draft_capture = (Journal_capture.step draft.draft_capture (Fail message)).next }
  | _ when Option.is_some (Journal_capture.asset_import draft.draft_capture) ->
    { draft with draft_capture = (Journal_capture.step draft.draft_capture (Fail message)).next }
  | _ -> draft
;;

let fail_retained_asset draft ~operation ~message ~definitive =
  let capture =
    (Journal_capture.step draft.draft_capture
       (Asset_failed { operation; message; definitive })).next
  in
  if capture == draft.draft_capture
  then draft
  else { draft with draft_capture = capture; draft_mode = Failed message
       ; draft_error = Some message }
;;

let complete_retained_asset draft ~asset =
  match Journal_capture.asset_import draft.draft_capture with
  | Some import
    when String.equal
           (Logseq_db_types.Graph_types.Uuid.to_string import.asset)
           asset
         && (draft.draft_mode = Saving_child
             || match draft.draft_mode with Failed _ -> true | _ -> false) ->
    Option.map
      (fun capture ->
         { draft with
           draft_capture = capture
         ; draft_mode = Reading
         ; draft_pending = None
         ; draft_error = None
         ; draft_projection = None
         })
      (Journal_capture.finish_submission draft.draft_capture)
  | _ -> Some draft
;;

let fail_retained_composer draft ~block_id ~message =
  if pending_child draft.draft_pending block_id
  then { (lock_retained_attempt draft ~message) with draft_mode = Failed message }
  else draft
;;

let interrupt_retained_composer draft =
  match draft.draft_mode with
  | Saving_child ->
    { (lock_retained_attempt draft ~message:"Save was interrupted.") with
      draft_mode = Failed "Save was interrupted."
    }
  | Reading | Failed _ -> draft
;;

let empty_branch =
  { children = []
  ; appended = []
  ; continuation = None
  ; loaded = false
  ; pending = None
  ; pending_blocks = None
  ; error = None
  }
;;

let branch (t : t) id = Option.value (Blocks.find_opt id t.branches) ~default:empty_branch

let add_blocks blocks values =
  List.fold_left
    (fun blocks value -> Blocks.add (Journal_model.id value) value blocks)
    blocks
    values
;;

let initial { session_number; projection = detail } : (t, init_error) result =
  let root_id = Journal_model.id detail.root in
  Ok
  { root_id
  ; blocks = add_blocks Blocks.empty (detail.root :: detail.children.blocks)
  ; branches =
      Blocks.singleton
        root_id
        { empty_branch with
          children = List.map Journal_model.id detail.children.blocks
        ; continuation = detail.children.continuation
        ; loaded = true
        }
  ; session_number
  ; next_request = Int64.mul session_number 1_000_000L
  ; automatic_reads = 0
  ; materialized_blocks = 1 + List.length detail.children.blocks
  ; visible_range = None
  ; row_snapshot = ref None
  ; mode = Reading
  ; pending = None
  ; child_capture = None
  ; child_error = None
  ; composer_revision = 0L
  ; reveal_id = None
  ; reveal_token = None
  ; reveal_outcome = None
  ; scroll_revision = Int64.add (Int64.mul session_number 1_000_000L) 500_000L
  ; at_bottom = false
  ; bottom_scroll = None
  ; bot_reply_expansions = Blocks.empty
  }
;;

let root (t : t) = Blocks.find t.root_id t.blocks
let find_block (t : t) ~block_id = Blocks.find_opt block_id t.blocks

let children_of (t : t) ~parent_id =
  List.filter_map (fun id -> Blocks.find_opt id t.blocks) (branch t parent_id).children
;;

let children (t : t) = children_of t ~parent_id:t.root_id
let mode (t : t) = t.mode
let session_id (t : t) = ID.Text_input.Session_id.of_int64 t.session_number
let composer_revision (t : t) = t.composer_revision
let reveal_id (t : t) = t.reveal_id
let reveal_token (t : t) = t.reveal_token
let bottom_scroll (t : t) = t.bottom_scroll
let at_bottom (t : t) = t.at_bottom
let child_capture (t : t) = t.child_capture
let child_error (t : t) = t.child_error
let can_reuse_child_draft (t : t) =
  t.mode <> Saving_child
  && t.pending = None
  && Option.exists Journal_capture.can_reuse_interrupted t.child_capture
let has_child_request (t:t) command = t.pending=Some(Journal_graph_request.Create_child command)
let retained_has_child_request draft command = draft.draft_pending=Some(Journal_graph_request.Create_child command)

let pending_with_child_status pending task_state =
  Option.map
    (function
      | Journal_graph_request.Create_child command when command.task_state <> task_state ->
        Journal_graph_request.Create_child
          { command with
            task_state
          ; status_confirmation = true
          ; status_intent_revision = Int64.succ command.status_intent_revision
          }
      | request -> request)
    pending
;;

let map_child_capture (t : t) ~f =
  match t.mode, t.child_capture with
  | Saving_child, _ | _, None -> t
  | (Reading | Failed _), Some capture ->
    let next = f capture in
    if next == capture
    then t
    else if Journal_capture.retry_identity_locked capture
    then
      { t with
        child_capture = Some next
      ; pending = pending_with_child_status t.pending (Journal_capture.task_state next)
      }
    else { t with child_capture = Some next; mode = Reading; pending = None;child_error=None }
;;

let matching_attachment_imports pending capture ~root_id ~child ~parent =
  if matching_child pending ~root_id ~child ~parent
  then
    Option.bind capture (fun capture ->
      match Journal_capture.pending_attachments capture with
      | [] -> None
      | items -> Some (Journal_model.id child, items))
  else None
;;

let child_attachment_imports (t : t) ~child ~parent =
  matching_attachment_imports t.pending t.child_capture ~root_id:t.root_id ~child ~parent
;;

let asset_import t =
  Option.bind t.child_capture Journal_capture.asset_import
;;

let retained_attachment_imports draft ~child ~parent =
  matching_attachment_imports
    draft.draft_pending
    (Some draft.draft_capture)
    ~root_id:draft.draft_parent
    ~child
    ~parent
;;

let retained_attachments draft = Journal_capture.pending_attachments draft.draft_capture
let retained_capture draft = draft.draft_capture
let retained_asset_import draft = Journal_capture.asset_import draft.draft_capture
let retained_saving draft = draft.draft_mode = Saving_child

let map_retained_capture draft ~f =
  if retained_saving draft
  then draft
  else (
    let capture = f draft.draft_capture in
    if capture == draft.draft_capture
    then draft
    else if Journal_capture.retry_identity_locked draft.draft_capture
    then
      { draft with
        draft_capture = capture
      ; draft_pending =
          pending_with_child_status draft.draft_pending (Journal_capture.task_state capture)
      }
    else
      { draft with draft_capture = capture; draft_mode = Reading; draft_pending = None;
        draft_error=None;draft_projection=None })
;;

let continuation (t : t) ~parent_id = (branch t parent_id).continuation

let maximum_depth = 9
let maximum_automatic_reads = 128
let page_limit = 128
let maximum_materialized_blocks = 384

let needs_children current = not current.loaded

let bot_reply_root (t : t) block =
  Journal_model.bot_authored block
  &&
  match Journal_model.parent_id block with
  | None -> true
  | Some parent_id ->
    (match Blocks.find_opt parent_id t.blocks with
     | Some parent -> not (Journal_model.bot_authored parent)
     | None -> true)
;;

type final_bot_reply =
  { final_root_id : string option
  ; ancestors : string list
  }

let empty_final_bot_reply = { final_root_id = None; ancestors = [] }

let final_bot_reply_context (t : t) =
  let rec visit ancestors depth id latest =
    if depth > maximum_depth || List.mem id ancestors
    then latest
    else (
      match Blocks.find_opt id t.blocks with
      | None -> latest
      | Some block ->
        let latest =
          if bot_reply_root t block then { final_root_id = Some id; ancestors } else latest
        in
        List.fold_left
          (fun latest child -> visit (id :: ancestors) (depth + 1) child latest)
          latest
          (branch t id).children)
  in
  visit [] 0 t.root_id empty_final_bot_reply
;;

let bot_reply_default_expanded ~final id =
  final.final_root_id = Some id || List.mem id final.ancestors
;;

let path_to (t : t) target =
  let rec visit ancestors depth id =
    if depth > maximum_depth || List.mem id ancestors
    then None
    else if id = target
    then Some (List.rev (id :: ancestors))
    else
      List.fold_left
        (fun found child ->
           match found with
           | Some _ -> found
           | None -> visit (id :: ancestors) (depth + 1) child)
        None
        (branch t id).children
  in
  visit [] 0 t.root_id
;;

let bot_reply_control ~final ~depth (t : t) block =
  if depth >= maximum_depth || not (bot_reply_root t block)
  then None
  else (
    let id = Journal_model.id block in
    let current = branch t id in
    let confirmed_empty =
      current.loaded && current.children = [] && current.continuation = None
    in
    if confirmed_empty
    then None
    else
      let default_expanded = bot_reply_default_expanded ~final id in
      let expanded =
        Option.value
          (Blocks.find_opt id t.bot_reply_expansions)
          ~default:default_expanded
      in
      Some { expanded })
;;

let bot_reply_override expansions id expanded default_expanded =
  if expanded = default_expanded
  then Blocks.remove id expansions
  else Blocks.add id expanded expansions
;;

let toggle_bot_reply (t : t) id =
  match Blocks.find_opt id t.blocks with
  | None -> t
  | Some block ->
    (match path_to t id with
     | None -> t
     | Some path ->
       let depth = List.length path - 1 in
       let final = final_bot_reply_context t in
       (match bot_reply_control ~final ~depth t block with
        | None -> t
        | Some { expanded } ->
          let next_expanded = not expanded in
          let default_expanded = bot_reply_default_expanded ~final id in
          let bot_reply_expansions =
            bot_reply_override t.bot_reply_expansions id next_expanded default_expanded
          in
          invalidate_rows { t with bot_reply_expansions }))
;;

let expand_collapsed_bot_replies_on_path (t : t) path =
  let final = final_bot_reply_context t in
  fst
    (List.fold_left
       (fun (expansions, depth) id ->
          let expansions =
            match Blocks.find_opt id t.blocks with
            | None -> expansions
            | Some block ->
              (match bot_reply_control ~final ~depth t block with
               | Some { expanded = false } ->
                 bot_reply_override
                   expansions
                   id
                   true
                   (bot_reply_default_expanded ~final id)
               | Some { expanded = true } | None -> expansions)
          in
          expansions, depth + 1)
       (t.bot_reply_expansions, 0)
       path)
;;

let build_snapshot (t : t) =
  let final_bot_reply = final_bot_reply_context t in
  let reading =
    Blocks.exists (fun _ (branch : branch) -> branch.pending <> None) t.branches
  in
  let rec visit ancestors depth hidden id rows =
    if depth > maximum_depth || List.mem id ancestors
    then rows
    else (
      match Blocks.find_opt id t.blocks with
      | None -> rows
      | Some block ->
        let current = branch t id in
        let bot_reply =
          match bot_reply_control ~final:final_bot_reply ~depth t block with
          | Some state -> Some state
          | None -> None
        in
        let rows = Block { block; depth; hidden; bot_reply } :: rows in
        let collapsed =
          match bot_reply with
          | Some { expanded = false } -> true
          | Some { expanded = true } | None -> false
        in
        if depth = maximum_depth
        then rows
        else (
          let descendant_hidden = hidden || collapsed in
          let rows =
            List.fold_left
              (fun rows child -> visit (id :: ancestors) (depth + 1) descendant_hidden child rows)
              rows
              current.children
          in
          if needs_children current || current.error <> None || current.continuation <> None
          then
            More
              { parent_id = id
              ; depth = depth + 1
              ; hidden = descendant_hidden
              ; loading = current.pending <> None
              ; enabled = not reading
              ; error = current.error
              }
              :: rows
          else rows))
  in
  let values = List.rev (visit [] 0 false t.root_id []) in
  { snapshot_blocks = t.blocks
  ; snapshot_branches = t.branches
  ; snapshot_session = t.session_number
  ; snapshot_bot_reply_expansions = t.bot_reply_expansions
  ; values
  ; indexed = Array.of_list values
  ; reading
  }
;;

let cached_snapshot (t : t) =
  match !(t.row_snapshot) with
  | Some cached
    when cached.snapshot_blocks == t.blocks
         && cached.snapshot_branches == t.branches
         && cached.snapshot_session = t.session_number
         && cached.snapshot_bot_reply_expansions == t.bot_reply_expansions -> Some cached
  | _ -> None
;;

let read_snapshot t =
  match cached_snapshot t with
  | Some cached -> cached
  | None -> build_snapshot t
;;

let rows (t : t) =
  match cached_snapshot t with
  | Some cached -> cached.values
  | None ->
    let snapshot = build_snapshot t in
    t.row_snapshot := Some snapshot;
    snapshot.values
;;

let automatic_budget_available (t : t) =
  t.automatic_reads < maximum_automatic_reads
  && t.materialized_blocks + page_limit <= maximum_materialized_blocks
;;

let next_unloaded_in t current_rows first last =
  let rec find index hidden_pass =
    if index >= last
    then None
    else (
      let id, depth, hidden =
        match current_rows.indexed.(index) with
        | Block { block; depth; hidden; _ } -> Journal_model.id block, depth, hidden
        | More { parent_id; depth; hidden; _ } -> parent_id, depth - 1, hidden
      in
      let current = branch t id in
      if hidden = hidden_pass
         && depth < maximum_depth
         && needs_children current
         && current.error = None
      then Some id
      else find (index + 1) hidden_pass)
  in
  match find first false with
  | Some id -> Some id
  | None -> find first true
;;

let initial_staging (t : t) =
  let current_rows = read_snapshot t in
  if current_rows.reading
  then `Waiting
  else if not (automatic_budget_available t)
  then `Ready
  else (
    match next_unloaded_in t current_rows 0 (Array.length current_rows.indexed) with
    | None -> `Ready
    | Some id -> `Load id)
;;

let next_automatic_load (t : t) =
  if not (automatic_budget_available t)
  then None
  else (
    match t.visible_range with
    | None -> None
    | Some (first, last) ->
      let current_rows = read_snapshot t in
      if current_rows.reading
      then None
      else (
        let bounded index =
          Int64.to_int
            (Int64.min (Int64.of_int (Array.length current_rows.indexed)) index)
        in
        next_unloaded_in t current_rows (bounded first) (bounded last)))
;;

let no_effect next = { next; effects = [] }

let explicit_load_available t id =
  let current_rows = read_snapshot t in
  not current_rows.reading
  && List.exists
       (function
         | More { parent_id; _ } -> parent_id = id
         | Block _ -> false)
       current_rows.values
;;

let start_load ~automatic (t : t) id =
  let current = branch t id in
  let generation = t.next_request in
  let request =
    Journal_graph_request.Load_detail
      { block_id = id
      ; after = current.continuation
      ; limit = page_limit
      ; request_generation = generation
      }
  in
  let next =
    invalidate_rows
      { t with
        next_request = Int64.succ generation
      ; automatic_reads = (if automatic then t.automatic_reads + 1 else 0)
      ; materialized_blocks = (if automatic then t.materialized_blocks else 0)
      ; branches =
          Blocks.add
            id
            { current with
              pending = Some (generation, current.continuation)
            ; pending_blocks = Some t.blocks
            ; error = None
            }
            t.branches
      }
  in
  { next; effects = [request] }
;;

let fail_child_attempt (t : t) message =
  let lock =
    match t.pending with
    | Some (Journal_graph_request.Create_child _) -> true
    | _ -> false
  in
  { t with
    mode = Failed message
  ; child_capture =
      (if lock then Option.map(fun capture->(Journal_capture.step capture (Fail message)).next)t.child_capture
       else t.child_capture)
  }
;;

let start_asset_child (t : t) =
  match t.mode, t.child_capture with
  | Reading, Some capture when Journal_capture.can_save capture && Journal_capture.asset_only capture ->
    (match Logseq_db_types.Graph_types.Uuid.of_string t.root_id with
     | Error _ -> no_effect t
     | Ok target ->
       let capture, import = Journal_capture.admit_asset capture ~target in
       (match import with
        | None -> no_effect t
        | Some _ ->
          { next =
              { t with
                mode = Saving_child
              ; pending = None
              ; child_error = None
              ; child_capture = Some capture
              }
          ; effects = []
          }))
  | _ -> no_effect t
;;

let start_child
      (t : t)
      { mutation_id; calendar_generation; block_id; sibling_order; creation_time }
  =
  match t.mode, t.child_capture with
  | Reading, Some capture when Journal_capture.can_save capture && not (Journal_capture.asset_only capture) ->
    let task_state = Journal_capture.task_state capture in
    let request =
      Journal_graph_request.Create_child
        { mutation_id
        ; calendar_generation
        ; block_id
        ; sibling_order
        ; creation_time
        ; parent_block_id = t.root_id
        ; status_intent_revision = 0L
        ; expected_parent_revision = Journal_model.revision (root t)
        ; source = Journal_capture.submission_source capture
        ; status_confirmation = task_state <> Journal_model.No_status
        ; task_state
        }
    in
    { next =
        { t with
          mode = Saving_child
        ; pending = Some request
        ; child_error = None
        ; child_capture = Some (Journal_capture.step capture Begin_submission).next
        }
    ; effects = [request]
    }
  | _ -> no_effect t
;;

let child_capture_keeps_mode t =
  t.mode = Saving_child
  || Option.exists Journal_capture.retry_identity_locked t.child_capture
;;

let replace_child_source (t : t) source =
  let capture =
    match t.child_capture with
    | None ->
      Result.get_ok (Journal_capture.initial { session_number = t.session_number; source })
    | Some capture -> (Journal_capture.step capture (Replace_source source)).next
  in
  if t.pending <> None || child_capture_keeps_mode t
  then { t with child_capture = Some capture }
  else { t with child_capture = Some capture; mode = Reading; child_error = None }
;;

let accept_child_edit t edit =
  let initial =
    match t.child_capture with
    | Some capture -> capture
    | None ->
      Result.get_ok (Journal_capture.initial { session_number = t.session_number; source = "" })
  in
  let capture = (Journal_capture.step initial (Native_edit edit)).next in
  if capture == initial
  then t
  else if t.pending <> None || child_capture_keeps_mode t
  then { t with child_capture = Some capture }
  else { t with child_capture = Some capture; mode = Reading; child_error = None }
;;

let choose_child_task (t : t) task_state =
  if t.mode = Saving_child
  then t
  else (
    let t = if t.child_capture = None then replace_child_source t "" else t in
    let child_capture =
      Option.map
        (fun capture -> (Journal_capture.step capture (Set_task_state task_state)).next)
        t.child_capture
    in
    if Option.fold ~none:false ~some:Journal_capture.retry_identity_locked child_capture
    then (
      let pending = pending_with_child_status t.pending task_state in
      { t with child_capture; pending })
    else { t with child_capture; mode = Reading; pending = None; child_error = None })
;;

let toggle_task (t : t) selected =
  let current =
    Option.map Journal_capture.task_state t.child_capture
    |> Option.value ~default:Journal_model.No_status
  in
  choose_child_task
    t
    (match current with
     | Journal_model.No_status -> selected
     | Status _ | Default_status | Invalid_status _ -> No_status)
;;

let complete_child (t : t) ~child ~parent =
  if matching_child t.pending ~root_id:t.root_id ~child ~parent
     || Option.exists
          (fun capture -> matching_asset_capture capture ~root_id:t.root_id ~child ~parent)
          t.child_capture
  then (
    let current = branch t t.root_id in
    let id = Journal_model.id child in
    let next =
      { t with
        blocks = add_blocks t.blocks [ child; parent ]
      ; branches =
          Blocks.add
            t.root_id
            { appended = id :: List.filter (( <> ) id) current.appended
            ; children = List.filter (( <> ) id) current.children @ [ id ]
            ; loaded =
                current.loaded && current.continuation = None && current.pending = None
            ; continuation = None
            ; pending = None
            ; pending_blocks = None
            ; error = None
            }
            t.branches
      ; mode = Reading
      ; pending = None
      ; automatic_reads = 0
      ; materialized_blocks = 0
      ; session_number =
          Int64.succ
            (Option.fold
               ~none:t.session_number
               ~some:(fun capture ->
                 ID.Text_input.Session_id.to_int64 (Journal_capture.session_id capture))
               t.child_capture)
      ; child_capture = Option.bind t.child_capture Journal_capture.finish_submission
      ; child_error = None
      ; composer_revision = Int64.succ t.composer_revision
      ; reveal_id = Some id
      ; reveal_token = Some (Int64.succ t.scroll_revision)
      ; reveal_outcome = None
      ; scroll_revision = Int64.succ t.scroll_revision
      }
    in
    let bot_reply_expansions =
      match path_to next id with
      | None -> next.bot_reply_expansions
      | Some path -> expand_collapsed_bot_replies_on_path next path
    in
    invalidate_rows { next with bot_reply_expansions })
  else t
;;

let complete_asset_capture (t : t) =
  match t.child_capture with
  | None -> t
  | Some capture ->
    (match Journal_capture.asset_import capture with
     | None -> t
     | Some import ->
       let asset = Logseq_db_types.Graph_types.Uuid.to_string import.asset in
       (match Blocks.find_opt asset t.blocks with
        | Some child -> complete_child t ~child ~parent:(root t)
        | None -> t))
;;

let row_key = function
  | Block { block; _ } -> "block:" ^ Journal_model.id block
  | More { parent_id; _ } -> "more:" ^ parent_id
;;

let step (t : t) = function
  | Observe_visible_range (first, last) ->
    let first = Int64.max 0L first in
    let range = Some (first, Int64.max first last) in
    no_effect (if range = t.visible_range then t else { t with visible_range = range })
  | Observe_bottom value ->
    no_effect (if value = t.at_bottom then t else { t with at_bottom = value })
  | Request_bottom ->
    let visible = function
      | Block { hidden; _ } | More { hidden; _ } -> not hidden
    in
    let last_key =
      List.fold_left (fun acc row -> if visible row then Some (row_key row) else acc) None (rows t)
    in
    (match last_key with
     | None -> no_effect t
     | Some key ->
       let token = Int64.succ t.scroll_revision in
       no_effect
         { t with
           bottom_scroll = Some (token, key)
         ; scroll_revision = token
         })
  | Append_failed (block_id, message) ->
    no_effect (if pending_child t.pending block_id then fail_child_attempt t message else t)
  | Asset_failed { operation; message; definitive } ->
    (match t.child_capture with
     | Some capture ->
       let next =
         (Journal_capture.step capture
            (Asset_failed { operation; message; definitive })).next
       in
       if next == capture
       then no_effect t
       else
         no_effect
           { t with mode = Failed message; child_capture = Some next
           ; child_error = Some message
           }
     | None -> no_effect t)
  | Admit_asset_child -> start_asset_child t
  | Asset_committed asset ->
    let matched =
      Option.exists
        (fun capture ->
           match Journal_capture.asset_import capture with
           | Some import ->
             String.equal
               (Logseq_db_types.Graph_types.Uuid.to_string import.asset)
               asset
             && (t.mode = Saving_child
                 || match t.mode with Failed _ -> true | _ -> false)
           | None -> false)
        t.child_capture
    in
    no_effect (if matched then complete_asset_capture t else t)
  | Edit_child_source source -> no_effect (replace_child_source t source)
  | Edit_child edit -> no_effect (accept_child_edit t edit)
  | Set_child_task task_state -> no_effect (choose_child_task t task_state)
  | Toggle_child_task selected -> no_effect (toggle_task t selected)
  | Toggle_bot_reply id -> no_effect (toggle_bot_reply t id)
  | Child_created { child; parent } -> no_effect (complete_child t ~child ~parent)
  | Admit_child admission -> start_child t admission
  | Retry_child ->
    (match t.mode, t.pending, t.child_capture with
     | Failed _, Some request, _ ->
       { next = { t with mode = Saving_child; child_error = None }; effects = [request] }
     | Failed _, None, Some capture ->
       (match Journal_capture.retry_attempt capture with
        | next_capture, Some (Journal_capture.Retry_asset _) ->
          { next =
              { t with
                mode = Saving_child
              ; child_error = None
              ; child_capture = Some next_capture
              }
          ; effects = []
          }
        | _ -> no_effect t)
     | Failed _, None, None | Reading, _, _ | Saving_child, _, _ -> no_effect t)
  | Reuse_child_draft ->
    if not (can_reuse_child_draft t)
    then no_effect t
    else
      let child_capture =
        Option.map
          (fun capture ->
            (Journal_capture.step capture Journal_capture.Reuse_interrupted).next)
          t.child_capture
      in
      no_effect
        (invalidate_rows
           { t with
             mode = Reading
           ; child_capture
           ; child_error = None
           })
  | Load_next ->
    (match next_automatic_load t with
     | None -> no_effect t
     | Some id -> start_load ~automatic:true t id)
  | Load_initial_next ->
    (match initial_staging t with
     | `Waiting | `Ready -> no_effect t
     | `Load id -> start_load ~automatic:true t id)
  | Load_more id ->
    if explicit_load_available t id then start_load ~automatic:false t id else no_effect t
  | Loaded (generation, detail) ->
    let id = Journal_model.id detail.Journal_graph_projection.root in
    let current = branch t id in
    (match current.pending with
     | Some (expected, after) when generation = expected ->
       let removed_since_dispatch block_id =
         match current.pending_blocks with
         | Some dispatched ->
           Blocks.mem block_id dispatched && not (Blocks.mem block_id t.blocks)
         | None -> false in
       let preserve value =
         let id=Journal_model.id value in
         let before=Option.bind current.pending_blocks(Blocks.find_opt id) in
         match Blocks.find_opt id t.blocks with
         | Some now when before<>Some now->now
         | _->value in
       let page_root=preserve detail.root in
       let page_children =
         List.filter
           (fun block -> not (removed_since_dispatch (Journal_model.id block)))
           detail.children.blocks
       in
       let blocks=add_blocks t.blocks (page_root::List.map preserve page_children) in
       let previous = if after = None then current.appended else current.children in
       let children =
         List.fold_left
           (fun ids block ->
              let id = Journal_model.id block in
              if List.mem id ids then ids else id :: ids)
           previous
           page_children
         |> List.sort_uniq (fun a b ->
           match Blocks.find_opt a blocks, Blocks.find_opt b blocks with
           | Some a_block, Some b_block ->
             let order =
               String.compare
                 (Journal_model.sibling_order a_block)
                 (Journal_model.sibling_order b_block)
             in
             if order = 0 then String.compare a b else order
           | _ -> String.compare a b)
       in
       let continuation = detail.children.continuation in
       let next =
         { current with
           children
         ; continuation
         ; loaded = true
         ; pending = None
         ; pending_blocks = None
         ; error = None
         }
       in
       let root =
         Journal_model.with_child_count
           page_root
           ~child_count:
             (List.length children + if continuation <> None then 1 else 0)
         |> Result.get_ok
       in
       no_effect
         (invalidate_rows
           { t with
             materialized_blocks =
               t.materialized_blocks + List.length detail.children.blocks
           ; blocks = Blocks.add id root blocks
           ; branches = Blocks.add id next t.branches
           })
     | _ -> no_effect t)
  | Load_failed (generation, stale_cursor, message) ->
    let matches =
      Blocks.exists
        (fun _ (current : branch) ->
           match current.pending with
           | Some (expected, _) -> expected = generation
           | None -> false)
        t.branches
    in
    if not matches
    then no_effect t
    else (
      let branches =
        Blocks.map
          (fun (current : branch) ->
             match current.pending with
             | Some (expected, _) when generation = expected ->
               { current with
                 pending = None
               ; pending_blocks = None
               ; error = Some message
               ; continuation = (if stale_cursor then None else current.continuation)
               ; loaded = current.loaded && not stale_cursor
               }
             | _ -> current)
          t.branches
      in
      no_effect (invalidate_rows { t with branches }))
;;

let admit_child
      (t : t)
      ~mutation_id
      ~calendar_generation
      ~block_id
      ~sibling_order
      ~creation_time
  =
  let { next; effects } =
    step t (Admit_child { mutation_id; calendar_generation; block_id; sibling_order; creation_time })
  in
  next, List.nth_opt effects 0
;;

let await_child_confirmation (t:t) ~block_id ~message =
  if not(pending_child t.pending block_id)then t else
    {t with mode=Saving_child;child_error=Some message;
      child_capture=Option.map (fun state -> (Journal_capture.step state Await_confirmation).next) t.child_capture}
;;
let await_retained_confirmation draft ~block_id ~message =
  if not(pending_child draft.draft_pending block_id)then draft else
    {draft with draft_mode=Saving_child;draft_error=Some message;
      draft_capture=(Journal_capture.step draft.draft_capture Await_confirmation).next}
;;

type retry =
  | Retry_request of Journal_graph_request.t
  | Retry_import of Logseq_db_types.Asset_import.t

let can_retry (t : t) =
  match t.mode with
  | Failed _ ->
    Option.is_some t.pending
    || Option.exists (fun capture -> Option.is_some (Journal_capture.asset_import capture)) t.child_capture
  | Reading | Saving_child -> false
;;

let retry_attempt (t : t) =
  let { next; effects } = step t Retry_child in
  match List.nth_opt effects 0 with
  | Some request -> next, Some (Retry_request request)
  | None ->
    (match t.mode, next.mode, t.child_capture, next.child_capture with
     | Failed _, Saving_child, Some _, Some after ->
       (match Journal_capture.asset_import after with
        | Some import -> next, Some (Retry_import import)
        | None -> next, None)
     | _ -> next, None)

let admit_asset_child t =
  let { next; effects } = step t Admit_asset_child in
  next, List.nth_opt effects 0, asset_import next
;;

let apply_block (t : t) block =
  let id = Journal_model.id block in
  let t =
    if Blocks.mem id t.blocks
    then invalidate_rows { t with blocks = Blocks.add id block t.blocks }
    else t
  in
  match t.child_capture with
  | Some capture
    when matching_asset_capture capture ~root_id:t.root_id ~child:block
           ~parent:(root t) ->
    complete_child t ~child:block ~parent:(root t)
  | _ -> t
;;

let reconcile_children (t : t) (detail : Journal_graph_projection.detail) =
  let id = Journal_model.id detail.root in
  if not (Blocks.mem id t.blocks)
  then t
  else (
    let current = branch t id in
    let ids = List.map Journal_model.id detail.children.blocks in
    let last = List.rev detail.children.blocks |> fun blocks -> List.nth_opt blocks 0 in
    let children =
      if detail.children.continuation = None
      then ids
      else
        ids
        @ List.filter
            (fun id ->
               (not (List.mem id ids))
               &&
               match last, Blocks.find_opt id t.blocks with
               | Some last, Some block ->
                 let order =
                   String.compare
                     (Journal_model.sibling_order block)
                     (Journal_model.sibling_order last)
                 in
                 order > 0 || (order = 0 && String.compare id (Journal_model.id last) > 0)
               | None, _ -> true
               | _ -> false)
            current.children
    in
    invalidate_rows
      { t with
        blocks = add_blocks t.blocks (detail.root :: detail.children.blocks)
      ; branches =
          Blocks.add
            id
            { current with
              children
            ; loaded = true
            ; continuation = detail.children.continuation
            ; pending = None
            ; pending_blocks = None
            ; error = None
            }
            t.branches
      }
    |> complete_asset_capture)
;;

let cancel_initial_reads (t : t) =
  if not (Blocks.exists (fun _ (branch : branch) -> branch.pending <> None) t.branches)
  then t
  else
    invalidate_rows
      { t with
        branches =
          Blocks.map (fun (branch : branch) -> { branch with pending = None;pending_blocks=None }) t.branches
      }
;;

let account_initial_update ~(previous : t) (t : t) =
  let added =
    if previous.blocks == t.blocks
    then 0
    else
      Blocks.fold
        (fun id _ count -> if Blocks.mem id previous.blocks then count else count + 1)
        t.blocks
        0
  in
  let materialized_blocks =
    max t.materialized_blocks (previous.materialized_blocks + added)
  in
  let automatic_reads = max t.automatic_reads previous.automatic_reads in
  let t =
    if materialized_blocks = t.materialized_blocks && automatic_reads = t.automatic_reads
    then t
    else { t with materialized_blocks; automatic_reads }
  in
  if t.materialized_blocks + page_limit > maximum_materialized_blocks
  then cancel_initial_reads t
  else t
;;

let preview_child_created (t:t) ~command ~child ~parent ~error =
  if not(has_child_request t command) || not(matching_child t.pending ~root_id:t.root_id ~child ~parent)
  then t
  else
    let next = (step t (Child_created { child; parent })).next in
    {next with mode=Saving_child;pending=t.pending;child_capture=t.child_capture;
      child_error=error;session_number=t.session_number;composer_revision=t.composer_revision;
      automatic_reads=t.automatic_reads;materialized_blocks=t.materialized_blocks;
      reveal_id=t.reveal_id;reveal_outcome=t.reveal_outcome}
;;
let preview_child_failure (t:t) ~command ~message =
  if has_child_request t command then {t with mode=Saving_child;child_error=Some message} else t
;;
let preview_retained_child draft ~command ~child ~parent ~error =
  if retained_has_child_request draft command
     && matching_child draft.draft_pending ~root_id:draft.draft_parent ~child ~parent
  then {draft with draft_projection=Some(child,parent);draft_error=error;draft_mode=Saving_child}
  else draft
;;
let preview_retained_failure draft ~command ~message =
  if retained_has_child_request draft command then
    {draft with draft_error=Some message;draft_mode=Saving_child} else draft
;;
let child_projection_applied (t:t) ~command ~child ~parent ~error =
  has_child_request t command && t.child_error=error
  && Blocks.find_opt (Journal_model.id child) t.blocks=Some child
  && Blocks.find_opt (Journal_model.id parent) t.blocks=Some parent
;;
let retained_projection_applied draft ~command ~child ~parent ~error =
  retained_has_child_request draft command && draft.draft_projection=Some(child,parent) && draft.draft_error=error
;;
let child_failure_applied (t:t) ~command ~message = has_child_request t command && t.child_error=Some message
let retained_failure_applied draft ~command ~message = retained_has_child_request draft command && draft.draft_error=Some message
let release_rejected_child (t:t) ~command ~message =
  if has_child_request t command then {t with pending=None;mode=Failed message;child_error=Some message;
    child_capture=Option.map (fun state -> (Journal_capture.step state Release_rejected_attempt).next) t.child_capture} else t
;;
let release_rejected_retained draft ~command ~message =
  if retained_has_child_request draft command then {draft with draft_pending=None;draft_mode=Failed message;
    draft_error=Some message;draft_capture=(Journal_capture.step draft.draft_capture Release_rejected_attempt).next} else draft
;;

let restore_composer (t : t) draft =
  if draft.draft_parent <> t.root_id
  then t
  else (
    let capture =
      (Journal_capture.step draft.draft_capture (Rebind t.session_number)).next
    in
    let restored=invalidate_rows
      { t with
        child_capture = Some capture
      ; session_number =
          ID.Text_input.Session_id.to_int64 (Journal_capture.session_id capture)
      ; mode = draft.draft_mode
      ; pending = draft.draft_pending
      ; child_error = draft.draft_error
      } in
    let restored =
      match draft.draft_projection,draft.draft_pending with
      | Some(child,parent),Some(Journal_graph_request.Create_child command)->
        let next=preview_child_created restored ~command ~child ~parent ~error:draft.draft_error in
        {next with mode=draft.draft_mode}
      | _->restored
    in
    match restored.child_capture with
    | Some capture ->
      (match Journal_capture.asset_import capture with
       | Some import ->
         let asset_id =
           Logseq_db_types.Graph_types.Uuid.to_string import.asset
         in
         (match Blocks.find_opt asset_id restored.blocks with
          | Some child ->
            (step restored
               (Child_created { child; parent = root restored })).next
          | None -> restored)
       | None -> restored)
    | None -> restored)
;;

let remove_block (t : t) ~block_id =
  match Blocks.find_opt block_id t.blocks with
  | None -> None
  | Some block ->
    let rec descendant seen id =
      if id = block_id
      then true
      else if List.mem id seen
      then false
      else (
        match Blocks.find_opt id t.blocks with
        | Some value ->
          Option.fold
            ~none:false
            ~some:(descendant (id :: seen))
            (Journal_model.parent_id value)
        | None -> false)
    in
    let removed = Blocks.filter (fun id _ -> descendant [] id) t.blocks in
    let branches =
      Blocks.filter_map
        (fun id (branch : branch) ->
           if Blocks.mem id removed
           then None
           else
             Some
               { branch with
                 children =
                   List.filter (fun id -> not (Blocks.mem id removed)) branch.children
               ; appended =
                   List.filter (fun id -> not (Blocks.mem id removed)) branch.appended
               })
        t.branches
    in
    let blocks = Blocks.filter (fun id _ -> not (Blocks.mem id removed)) t.blocks in
    let blocks =
      match Journal_model.parent_id block with
      | Some id ->
        Blocks.update
          id
          (Option.map (fun parent ->
             Journal_model.with_child_count
               parent
               ~child_count:(max 0 (Journal_model.child_count parent - 1))
             |> Result.get_ok))
          blocks
      | None -> blocks
    in
    Some (invalidate_rows { t with blocks; branches })
;;

let reveal_outcome t = t.reveal_outcome

let complete_reveal t ~token ~outcome =
  match t.bottom_scroll with
  | Some (active, _) when active = token ->
    { t with bottom_scroll = None }
  | Some _ | None ->
    if t.reveal_id <> None && t.reveal_token = Some token
    then { t with reveal_id = None; reveal_token = None; reveal_outcome = Some outcome }
    else t
;;

let child_chain (t:t) ~command =
  if has_child_request t command then Option.bind t.child_capture Journal_capture.retained_chain else None
let retained_child_chain draft ~command =
  if retained_has_child_request draft command then Journal_capture.retained_chain draft.draft_capture else None
let retain_child_chain (t:t) ~command chain =
  if not(has_child_request t command) then t else match t.child_capture with
  | None->t
  | Some capture->let next=(Journal_capture.step capture (Retain_child_chain (command, chain))).next in
    if next==capture then t else {t with child_capture=Some next}
let retain_retained_child_chain draft ~command chain =
  if not(retained_has_child_request draft command) then draft else
  let next=(Journal_capture.step draft.draft_capture (Retain_child_chain (command, chain))).next in
  if next==draft.draft_capture then draft else {draft with draft_capture=next}
;;

let show_input_event = function
  | Observe_visible_range _ -> "Observe_visible_range"
  | Observe_bottom _ -> "Observe_bottom"
  | Request_bottom -> "Request_bottom"
  | Load_next -> "Load_next"
  | Load_initial_next -> "Load_initial_next"
  | Load_more _ -> "Load_more"
  | Loaded (generation, _) -> Printf.sprintf "Loaded(%Ld)" generation
  | Load_failed (generation, stale, _) ->
    Printf.sprintf "Load_failed(%Ld, stale_cursor=%b)" generation stale
  | Append_failed _ -> "Append_failed"
  | Asset_failed _ -> "Asset_failed"
  | Admit_child _ -> "Admit_child"
  | Admit_asset_child -> "Admit_asset_child"
  | Asset_committed _ -> "Asset_committed"
  | Retry_child -> "Retry_child"
  | Reuse_child_draft -> "Reuse_child_draft"
  | Edit_child_source _ -> "Edit_child_source"
  | Edit_child _ -> "Edit_child"
  | Set_child_task _ -> "Set_child_task"
  | Toggle_child_task _ -> "Toggle_child_task"
  | Toggle_bot_reply _ -> "Toggle_bot_reply"
  | Child_created _ -> "Child_created"
;;

let show (t : t) =
  let mode = match t.mode with Reading -> "reading" | Saving_child -> "saving" | Failed _ -> "failed" in
  Printf.sprintf
    "Detail(%s, next_read=%Ld, automatic_reads=%d, materialized=%d)"
    mode t.next_request t.automatic_reads t.materialized_blocks
;;

module Test :
  Stm_spec.TEST
    with type t = t
     and type input_event = input_event
     and type output_instruction = output_instruction
     and type config = config
     and type init_error = init_error
     and type transition = transition =
struct
  type nonrec t = t
  type nonrec input_event = input_event
  type nonrec output_instruction = output_instruction
  type nonrec config = config
  type nonrec init_error = init_error
  type nonrec transition = transition = { next : t; effects : output_instruction list }

  let initial = initial
  let step = step
  let show_input_event = show_input_event
  let show = show

  let can_admit t =
    t.mode = Reading && Option.exists Journal_capture.can_save t.child_capture

  let precond t = function
    | Load_next -> Option.is_some (next_automatic_load t)
    | Load_initial_next -> (match initial_staging t with `Load _ -> true | _ -> false)
    | Load_more id -> explicit_load_available t id
    | Loaded (_, detail) -> List.length detail.children.blocks <= page_limit
    | Admit_child _ -> can_admit t && not (Option.exists Journal_capture.asset_only t.child_capture)
    | Admit_asset_child -> can_admit t && Option.exists Journal_capture.asset_only t.child_capture
    | Retry_child -> can_retry t
    | Reuse_child_draft -> can_reuse_child_draft t
    | Observe_visible_range _ | Observe_bottom _ | Request_bottom
    | Load_failed _ | Append_failed _ | Asset_failed _ | Asset_committed _
    | Edit_child_source _ | Edit_child _ | Set_child_task _ | Toggle_child_task _
    | Toggle_bot_reply _ | Child_created _ -> true

  let pending_page t =
    Blocks.fold
      (fun id (current : branch) found ->
         match current.pending with
         | Some (generation, _) -> Some (id, generation)
         | None -> found)
      t.branches None

  let same_composer before next =
    before.mode = next.mode
    && before.pending = next.pending
    && before.child_capture == next.child_capture
    && before.child_error = next.child_error
    && before.composer_revision = next.composer_revision
    && before.reveal_id = next.reveal_id
    && before.reveal_outcome = next.reveal_outcome

  let same_outline before next =
    before.blocks == next.blocks
    && before.branches == next.branches
    && before.next_request = next.next_request
    && before.automatic_reads = next.automatic_reads
    && before.materialized_blocks = next.materialized_blocks

  let other_branches_unchanged before next id =
    Blocks.equal ( = ) (Blocks.remove id before.branches) (Blocks.remove id next.branches)

  let check_load t next effects ~automatic id =
    let prior = branch t id in
    let current = branch next id in
    (match effects with
     | [Journal_graph_request.Load_detail request] ->
       request.block_id = id
       && request.after = prior.continuation
       && request.limit = page_limit
       && request.request_generation = t.next_request
       && current.pending = Some (request.request_generation, request.after)
     | _ -> false)
    && current.children = prior.children
    && current.appended = prior.appended
    && current.loaded = prior.loaded
    && current.continuation = prior.continuation
    && current.pending_blocks = Some t.blocks
    && current.error = None
    && next.next_request = Int64.succ t.next_request
    && next.automatic_reads = (if automatic then t.automatic_reads + 1 else 0)
    && next.materialized_blocks = (if automatic then t.materialized_blocks else 0)
    && t.blocks == next.blocks
    && other_branches_unchanged t next id
    && same_composer t next

  let check_page t next id ~after (page : Journal_graph_projection.detail) =
    let prior = branch t id in
    let current = branch next id in
    let prior_members = if after = None then prior.appended else prior.children in
    let page_members = List.map Journal_model.id page.children.blocks in
    let removed_member block_id =
      match prior.pending_blocks with
      | Some dispatched ->
        Blocks.mem block_id dispatched && not (Blocks.mem block_id t.blocks)
      | None -> false
    in
    let rejected_page_members, accepted_page_members =
      List.partition removed_member page_members
    in
    let members = children_of next ~parent_id:id in
    let order = List.map (fun block -> Journal_model.sibling_order block, Journal_model.id block) members in
    let preserves_point_update value =
      let block_id = Journal_model.id value in
      let at_dispatch = Option.bind prior.pending_blocks (Blocks.find_opt block_id) in
      match find_block t ~block_id with
      | Some before when Some before <> at_dispatch ->
        (match find_block next ~block_id with
         | Some after when block_id = id ->
           Journal_model.with_child_count before ~child_count:(Journal_model.child_count after)
           = Ok after
         | after -> after = Some before)
      | _ -> true
    in
    current.loaded
    && current.pending = None
    && current.pending_blocks = None
    && current.error = None
    && current.continuation = page.children.continuation
    && List.sort String.compare current.children
       = List.sort_uniq String.compare (prior_members @ accepted_page_members)
    && List.map Journal_model.id members = current.children
    && order = List.sort compare order
    && List.for_all
         (fun block_id ->
            find_block next ~block_id = None
            && not (List.mem block_id current.children))
         rejected_page_members
    && List.for_all preserves_point_update (page.root :: page.children.blocks)
    && Option.exists
         (fun block ->
            Journal_model.child_count block
            = List.length members
              + (if page.children.continuation <> None then 1 else 0))
         (find_block next ~block_id:id)
    && next.next_request = t.next_request
    && next.automatic_reads = t.automatic_reads
    && next.materialized_blocks = t.materialized_blocks + List.length page_members
    && other_branches_unchanged t next id
    && same_composer t next

  let check_admit t next effects admission capture =
    let asset = Journal_capture.asset_import capture in
    (match effects, asset with
     | [], Some import ->
       Journal_capture.asset_only capture
       && next.pending = None
       && next.mode = Saving_child
       && next.child_error = None
       && Option.exists
            (fun frozen ->
               Journal_capture.retry_identity_locked frozen
               && Journal_capture.phase frozen = Journal_capture.Saving
               && Journal_capture.asset_import frozen = Some import
               && Journal_capture.source frozen = Journal_capture.source capture)
            next.child_capture
     | [Journal_graph_request.Create_child command as request], None ->
       command.parent_block_id = t.root_id
       && command.expected_parent_revision = Journal_model.revision (root t)
       && command.mutation_id = admission.mutation_id
       && command.block_id = admission.block_id
       && command.calendar_generation = admission.calendar_generation
       && command.sibling_order = admission.sibling_order
       && Journal_time.equal command.creation_time admission.creation_time
       && command.source = Journal_capture.submission_source capture
       && command.task_state = Journal_capture.task_state capture
       && command.status_confirmation = (command.task_state <> Journal_model.No_status)
       && command.status_intent_revision = 0L
       && next.pending = Some request
       && next.mode = Saving_child
       && next.child_error = None
       && Option.exists
            (fun frozen ->
               Journal_capture.retry_identity_locked frozen
               && Journal_capture.source frozen = Journal_capture.source capture)
            next.child_capture
     | _ -> false)
    && same_outline t next

  let draft_source t = Option.map Journal_capture.source t.child_capture

  let draft_task t =
    Option.fold ~none:Journal_model.No_status ~some:Journal_capture.task_state t.child_capture
  ;;

  let capture_edit_window t =
    Option.fold t.child_capture
      ~none:(session_id t, ID.Text_input.Local_revision.zero, ID.Text_input.Document_revision.zero)
      ~some:(fun capture ->
        ( Journal_capture.session_id capture
        , Journal_capture.accepted_local_revision capture
        , Journal_capture.document_revision capture ))
  ;;

  let check_edit t next =
    t.pending = next.pending
    && (t.pending = None || (next.mode = t.mode && next.child_error = t.child_error))
    && draft_task t = draft_task next
    && t.composer_revision = next.composer_revision
    && same_outline t next
  ;;

  let can_change_text t =
    t.pending <> None
    || Option.fold ~none:true
         ~some:(fun capture ->
           Option.is_some (Journal_capture.asset_import capture)
           || (Journal_capture.phase capture <> Saving
               && not (Journal_capture.retry_identity_locked capture)))
         t.child_capture
  ;;

  let check_native_edit t next (edit : Ui.Event.Payload.text_edit) =
    let session, last_local, document = capture_edit_window t in
    let valid =
      ID.Text_input.Session_id.equal edit.session_id session
      && ID.Text_input.Local_revision.compare edit.local_revision last_local > 0
      && ID.Text_input.Document_revision.compare edit.base_document_revision document <= 0
    in
    if not (valid && can_change_text t)
    then next == t
    else if next == t
    then edit.text = Option.value ~default:"" (draft_source t)
    else
      Option.exists
        (fun capture ->
           Journal_capture.source capture = edit.text
           && Journal_capture.accepted_local_revision capture = edit.local_revision)
        next.child_capture
      && check_edit t next
  ;;

  let check_task t next desired =
    if t.mode = Saving_child
    then next == t
    else
      draft_task next = desired
      && draft_source next = Some (Option.value ~default:"" (draft_source t))
      && (match t.pending with
          | Some (Journal_graph_request.Create_child command) when command.task_state <> desired ->
            let expected =
              { command with
                task_state = desired
              ; status_confirmation = true
              ; status_intent_revision = Int64.succ command.status_intent_revision
              }
            in
            next.pending = Some (Journal_graph_request.Create_child expected)
          | _ -> next.pending = t.pending)
      && same_outline t next
  ;;

  let check_settled_draft t next =
    let retained =
      Option.fold next.child_capture ~none:true ~some:(fun capture ->
        Some (Journal_capture.source capture) = draft_source t
        && Journal_capture.phase capture = Editing
        && not (Journal_capture.retry_identity_locked capture))
    in
    retained
    && (match t.child_capture, t.pending with
        | Some capture, Some (Journal_graph_request.Create_child command)
          when Journal_capture.pending_attachments capture = [] ->
          (next.child_capture <> None) = (Journal_capture.source capture <> command.source)
        | _ -> true)
  ;;

  let check_completion t next ~child ~parent =
    let asset =
      Option.exists
        (fun capture -> matching_asset_capture capture ~root_id:t.root_id ~child ~parent)
        t.child_capture
    in
    if not (matching_child t.pending ~root_id:t.root_id ~child ~parent || asset)
    then next == t
    else
      let child_id = Journal_model.id child in
      let current = branch next t.root_id in
      t.next_request = next.next_request
      && next.mode = Reading
      && next.pending = None
      && current.pending = None
      && current.continuation = None
      && next.child_error = None
      && next.reveal_id = Some child_id
      && next.reveal_token = Some (Int64.succ t.scroll_revision)
      && next.scroll_revision = Int64.succ t.scroll_revision
      && next.composer_revision = Int64.succ t.composer_revision
      && next.session_number =
         Int64.succ
           (Option.fold ~none:t.session_number
              ~some:(fun capture -> ID.Text_input.Session_id.to_int64 (Journal_capture.session_id capture))
              t.child_capture)
      && find_block next ~block_id:child_id = Some child
      && root next = parent
      && List.filter (( = ) child_id) current.children = [ child_id ]
      && other_branches_unchanged t next t.root_id
      && check_settled_draft t next
  ;;

  let postcond t event { next; effects } =
    let unchanged = next == t && effects = [] in
    t.root_id = next.root_id
    && (match event with
        | Child_created _ | Asset_committed _ -> true
        | _ -> t.session_number = next.session_number)
    && (match event with Observe_visible_range _ -> true | _ -> t.visible_range = next.visible_range)
    && (match event with Observe_bottom _ -> true | _ -> t.at_bottom = next.at_bottom)
    && (match event with Request_bottom -> true | _ -> t.bottom_scroll = next.bottom_scroll)
    && (match event with
        | Request_bottom | Child_created _ | Asset_committed _ -> true
        | _ -> t.scroll_revision = next.scroll_revision)
    && (match event with
        | Child_created _ | Asset_committed _ -> true
        | _ -> t.reveal_token = next.reveal_token)
    && (match event with
        | Toggle_bot_reply _ | Child_created _ | Asset_committed _ -> true
        | _ -> t.bot_reply_expansions == next.bot_reply_expansions)
    && (match event with
        | Observe_visible_range (first, last) ->
          let first = max 0L first in
          effects = []
          && next.visible_range = Some (first, max first last)
          && same_outline t next
          && same_composer t next
        | Observe_bottom value ->
          effects = [] && next.at_bottom = value && same_outline t next && same_composer t next
        | Request_bottom ->
          let last_key =
            List.fold_left
              (fun last row ->
                 match row with
                 | Block { hidden = false; _ } | More { hidden = false; _ } ->
                   Some (row_key row)
                 | Block { hidden = true; _ } | More { hidden = true; _ } -> last)
              None
              (rows t)
          in
          (match last_key with
           | None -> unchanged
           | Some key ->
             let token = Int64.succ t.scroll_revision in
             effects = []
             && next.bottom_scroll = Some (token, key)
             && next.scroll_revision = token
             && same_outline t next
             && next.mode = t.mode
             && next.pending = t.pending
             && next.child_capture == t.child_capture
             && next.child_error = t.child_error
             && next.composer_revision = t.composer_revision
             && next.reveal_id = t.reveal_id
             && next.reveal_outcome = t.reveal_outcome)
        | Load_next ->
          (match next_automatic_load t with
           | Some id -> check_load t next effects ~automatic:true id
           | None -> unchanged)
        | Load_initial_next ->
          (match initial_staging t with
           | `Load id -> check_load t next effects ~automatic:true id
           | `Waiting | `Ready -> unchanged)
        | Load_more id ->
          if explicit_load_available t id then check_load t next effects ~automatic:false id
          else unchanged
        | Loaded (generation, page) ->
          let id = Journal_model.id page.root in
          (match (branch t id).pending with
           | Some (expected, after) when generation = expected ->
             effects = [] && check_page t next id ~after page
           | _ -> unchanged)
        | Load_failed (generation, stale_cursor, message) ->
          (match pending_page t with
           | Some (id, expected) when generation = expected ->
             let prior = branch t id in
             let current = branch next id in
             effects = []
             && current.pending = None
             && current.pending_blocks = None
             && current.error = Some message
             && current.children = prior.children
             && current.continuation = (if stale_cursor then None else prior.continuation)
             && current.loaded = (prior.loaded && not stale_cursor)
             && t.blocks == next.blocks
             && next.next_request = t.next_request
             && next.automatic_reads = t.automatic_reads
             && next.materialized_blocks = t.materialized_blocks
             && other_branches_unchanged t next id
             && same_composer t next
           | _ -> unchanged)
        | Append_failed (id, message) ->
          if pending_child t.pending id
          then
            effects = []
            && next.mode = Failed message
            && next.pending = t.pending
            && Option.map Journal_capture.source next.child_capture
               = Option.map Journal_capture.source t.child_capture
            && same_outline t next
          else unchanged
        | Asset_failed { operation; message; definitive = _ } ->
          let matched =
            Option.exists
              (fun capture ->
                 match Journal_capture.asset_import capture with
                 | Some import ->
                   Logseq_db_types.Graph_types.Uuid.to_string import.operation = operation
                   && Journal_capture.phase capture <> Journal_capture.Editing
                 | None -> false)
              t.child_capture
          in
          if matched
          then
            effects = []
            && next.mode = Failed message
            && next.pending = t.pending
            && next.child_error = Some message
            && Option.exists
                 (fun frozen ->
                    Journal_capture.phase frozen = Journal_capture.Failed message
                    && not (Journal_capture.can_reuse_interrupted frozen)
                    && Option.exists
                         (fun (import : Logseq_db_types.Asset_import.t) ->
                            Logseq_db_types.Graph_types.Uuid.to_string import.operation = operation)
                         (Journal_capture.asset_import frozen))
                 next.child_capture
            && same_outline t next
          else unchanged
        | Admit_child admission ->
          (match t.child_capture with
           | Some capture when can_admit t -> check_admit t next effects admission capture
           | _ -> unchanged)
        | Admit_asset_child ->
          (match t.child_capture with
           | Some capture when can_admit t && Journal_capture.asset_only capture ->
             let import = Option.bind next.child_capture Journal_capture.asset_import in
             effects = []
             && next.mode = Saving_child
             && next.pending = None
             && next.child_error = None
             && Option.is_some import
             && Option.exists
                  (fun frozen ->
                     Journal_capture.retry_identity_locked frozen
                     && Journal_capture.phase frozen = Journal_capture.Saving
                     && Journal_capture.asset_import frozen = import)
                  next.child_capture
             && same_outline t next
           | _ -> unchanged)
        | Asset_committed asset ->
          let matched =
            Option.exists
              (fun capture ->
                 match Journal_capture.asset_import capture with
                 | Some import ->
                   String.equal (Logseq_db_types.Graph_types.Uuid.to_string import.asset) asset
                   && (t.mode = Saving_child
                       || match t.mode with Failed _ -> true | _ -> false)
                 | None -> false)
              t.child_capture
          in
          if not matched
          then unchanged
          else
            (match find_block t ~block_id:asset with
             | Some child ->
               effects = [] && check_completion t next ~child ~parent:(root t)
             | None -> unchanged)
        | Retry_child ->
          (match t.pending, t.child_capture with
           | Some request, _ when can_retry t ->
             effects = [request] && next.pending = t.pending
             && next.mode = Saving_child && next.child_error = None
             && next.child_capture == t.child_capture && same_outline t next
           | None, Some capture when can_retry t ->
             effects = []
             && next.pending = None
             && next.mode = Saving_child
             && next.child_error = None
             && Option.exists
                  (fun frozen ->
                     Journal_capture.phase frozen = Journal_capture.Saving
                     && Journal_capture.asset_import frozen
                        = Journal_capture.asset_import capture)
                  next.child_capture
             && same_outline t next
           | _ -> unchanged)
        | Reuse_child_draft ->
          if can_reuse_child_draft t
          then
            effects = []
            && next.mode = Reading
            && next.pending = None
            && next.child_error = None
            && Option.equal
                 (fun before after ->
                    Journal_capture.source before = Journal_capture.source after
                    && Journal_capture.phase after = Journal_capture.Editing
                    && not (Journal_capture.retry_identity_locked after)
                    && not (after == before))
                 t.child_capture
                 next.child_capture
            && same_outline t next
          else unchanged
        | Edit_child_source source ->
          effects = []
          && (if can_change_text t
              then draft_source next = Some source
              else draft_source next = draft_source t)
          && check_edit t next
        | Edit_child edit -> effects = [] && check_native_edit t next edit
        | Set_child_task desired -> effects = [] && check_task t next desired
        | Toggle_child_task selected ->
          let desired = if draft_task t = No_status then selected else No_status in
          effects = [] && check_task t next desired
        | Toggle_bot_reply id ->
          let expected = toggle_bot_reply t id in
          effects = []
          && next.bot_reply_expansions = expected.bot_reply_expansions
          && same_outline t next
          && same_composer t next
        | Child_created { child; parent } -> effects = [] && check_completion t next ~child ~parent)

  let generated_id serial = Printf.sprintf "65e15000-0000-4000-a000-%012d" serial

  let projected_page parent ~after serial with_continuation : Journal_graph_projection.detail =
    let parent_id = Journal_model.id parent in
    let page_id = Journal_model.page_id parent in
    let parent_id = if parent_id = page_id then None else Some parent_id in
    let id = generated_id serial in
    let sibling_order =
      let prefix =
        Option.fold ~none:"" ~some:(fun cursor -> cursor.Journal_graph_projection.after_sibling_order ^ ".")
          after
      in
      Printf.sprintf "%s%06d" prefix serial
    in
    let block =
      Journal_model.create_on_page
        ~id ~page_id ~journal_day:(Journal_model.journal_day_opt parent)
        ~parent_id ~sibling_order ~source:"Generated row" ~task_state:No_status
        ~child_count:0 ~creation_time:(Journal_model.creation_time parent)
        ~revision:"generated" ~last_mutation_id:id
    in
    let blocks = Result.to_option block |> Option.to_list in
    let continuation =
      if with_continuation && blocks <> []
      then Some { Journal_graph_projection.after_sibling_order = sibling_order
                ; after_block_id = id; protocol_cursor = None }
      else None
    in
    { root = parent; children = { blocks; continuation } }

  let generated_edit t serial =
    let session_id, last_local, base_document_revision = capture_edit_window t in
    let text = Printf.sprintf "Generated draft %d" serial in
    let length = String.length text in
    Edit_child
      { session_id
      ; local_revision = ID.Text_input.Local_revision.succ last_local
      ; base_document_revision
      ; text
      ; selection = { start_utf16 = length; end_utf16 = length }
      ; composing = None
      }
  ;;

  let generated_completion t (command : Journal_graph_projection.create_child) =
    let parent = root t in
    let page_id = Journal_model.page_id parent in
    let parent_id = if t.root_id = page_id then None else Some t.root_id in
    Journal_model.create_on_page
      ~id:command.block_id ~page_id ~journal_day:(Journal_model.journal_day_opt parent)
      ~parent_id ~sibling_order:command.sibling_order ~source:command.source
      ~task_state:command.task_state ~child_count:0 ~creation_time:command.creation_time
      ~revision:"generated" ~last_mutation_id:command.mutation_id
    |> Result.to_option
    |> Option.map (fun child -> Child_created { child; parent })
  ;;

  let arb_input_event t =
    let open QCheck.Gen in
    let fixed = List.map return in
    let window =
      map (fun first -> Observe_visible_range (Int64.of_int first, Int64.of_int (first + 10)))
        (int_bound 15)
    in
    let current_rows = read_snapshot t in
    let reads =
      if current_rows.reading then []
      else
        let explicit = List.filter_map
            (function More { parent_id; _ } -> Some (Load_more parent_id) | Block _ -> None)
            current_rows.values
        in
        List.filter (precond t) [Load_next; Load_initial_next] @ explicit
    in
    let completions =
      match pending_page t with
      | None -> []
      | Some (id, generation) ->
        let parent = Blocks.find id t.blocks in
        let after = (branch t id).continuation in
        let empty : Journal_graph_projection.detail =
          { root = parent; children = { blocks = []; continuation = None } }
        in
        [ return (Loaded (generation, empty))
        ; map2 (fun serial more -> Loaded (generation, projected_page parent ~after serial more))
            (int_bound 999_999) bool
        ; map (fun stale -> Load_failed (generation, stale, "Generated read failure")) bool
        ; return (Loaded (Int64.pred generation, empty))
        ; return (Load_failed (Int64.pred generation, false, "Generated superseded failure"))
        ]
    in
    let asset_composer =
      match t.mode, Option.bind t.child_capture Journal_capture.asset_import with
      | Saving_child, Some import ->
        let asset =
          Journal_model.create_on_page
            ~id:(Logseq_db_types.Graph_types.Uuid.to_string import.asset)
            ~page_id:(Journal_model.page_id (root t))
            ~journal_day:(Journal_model.journal_day_opt (root t))
            ~parent_id:(Some t.root_id) ~sibling_order:"a0"
            ~source:import.title ~task_state:No_status ~child_count:0
            ~creation_time:(Journal_model.creation_time (root t))
            ~revision:"generated-asset" ~last_mutation_id:(Journal_model.id (root t))
          |> Result.to_option
        in
        [ return
            (Asset_failed
               { operation = Logseq_db_types.Graph_types.Uuid.to_string import.operation
               ; message = "Generated asset failure"
               ; definitive = false
               })
        ; return
            (Asset_failed
               { operation = Logseq_db_types.Graph_types.Uuid.to_string import.operation
               ; message = "Generated asset rejection"
               ; definitive = true
               })
        ; return
            (Asset_committed
               (Logseq_db_types.Graph_types.Uuid.to_string import.asset))
        ]
        @ List.filter_map
            (fun child ->
               Option.map (fun child -> return (Child_created { child; parent = root t })) child)
            [ asset ]
      | Failed _, Some _ when can_retry t -> [ return Retry_child ]
      | _ -> []
    in
    let composer =
      match t.mode, t.pending with
      | Saving_child, Some (Journal_graph_request.Create_child command) ->
        [ return (Append_failed (command.block_id, "Generated append failure"))
        ; return (Append_failed (generated_id 1_000_000, "Generated late append failure"))
        ]
        @ fixed (Option.to_list (generated_completion t command))
      | Failed _, Some _ -> [return Retry_child]
      | _ when can_admit t ->
        if Option.exists Journal_capture.asset_only t.child_capture
        then [ return Admit_asset_child ]
        else
          [map
             (fun serial ->
                Admit_child
                  { mutation_id = generated_id (serial + 1_000_001)
                  ; calendar_generation = 1L
                  ; block_id = generated_id serial
                  ; sibling_order = "z"
                  ; creation_time = Journal_model.creation_time (root t)
                  })
             (int_bound 999_999)]
      | _ -> []
    in
    let composer = asset_composer @ composer in
    let bot_toggles =
      List.filter_map
        (function
          | Block { block; bot_reply = Some _; _ } -> Some (Toggle_bot_reply (Journal_model.id block))
          | Block { bot_reply = None; _ } | More _ -> None)
        current_rows.values
    in
    let reuse = if can_reuse_child_draft t then [ return Reuse_child_draft ] else [] in
    let inputs =
      [ window
      ; map (generated_edit t) (int_bound 999_999)
      ; return (Edit_child_source "Generated replacement")
      ; return (Set_child_task Default_status)
      ; return (Toggle_child_task Default_status)
      ]
      @ reuse
    in
    QCheck.make ~print:show_input_event (oneof (inputs @ fixed bot_toggles @ fixed reads @ completions @ composer))
end

module Pure_observation_machine = struct
  module Worker = Journal_worker_coordination.Worker_api
  module Core = Journal_worker_coordination.Worker_pure_coordinator
  module Entries = Map.Make (String)

  type context =
    { entry_id : string
    ; request_generation : int64
    ; root : Worker.Uuid.t
    ; owner : Logseq_db_worker_lui.Logseq_db_worker_lui_service.timeline_scope
    ; original : Worker.Uuid.t
    ; maximum_children : int
    }

  type ticket = Worker_pure_data.block_lookup Worker.observed Core.ticket

  type input_event =
    | Planned of context * ticket
    | Retain of (string * int64 * Worker.Uuid.t) Rrbvec.t
    | Inspect of Core.view

  type output_instruction =
    | Cancel_initial of ticket
    | Forget_initial of ticket
    | Release of Worker_pure_data.block_lookup Worker.observation
    | Initial of context * Worker_pure_data.block_lookup Worker.observed
    | Updated of context * Worker_pure_data.block_lookup Worker.observed
    | Failed of context * Worker.error
    | Rejected of context * Worker.error

  type entry =
    { context : context
    ; ticket : ticket
    ; handle : Worker_pure_data.block_lookup Worker.observation option
    ; forwarded_epoch : Worker.observation_epoch option
    ; reported : bool
    ; forgotten : bool
    ; error : Worker.error option
    }

  type t = entry Entries.t
  type config = unit
  type init_error = |

  type transition =
    { next : t
    ; effects : output_instruction list
    }

  let initial () = Ok Entries.empty
  let context_count = Entries.cardinal

  let retire entry =
    let cleanup = match entry.handle with
      | Some handle -> Release handle
      | None -> Cancel_initial entry.ticket
    in
    if entry.forgotten then [ cleanup ] else [ cleanup; Forget_initial entry.ticket ]
  ;;

  let plan t context ticket =
    let claimed =
      Entries.exists (fun _ old -> old.ticket = ticket && old.context <> context) t
    in
    if claimed then
      { next = t
      ; effects = [ Rejected (context, Worker.Invalid_input
          "This observation ticket already belongs to another Detail context.") ]
      }
    else if context.maximum_children <= 0
         || context.maximum_children > Worker_pure_data.maximum_page_size then
      { next = t
      ; effects = [ Cancel_initial ticket; Forget_initial ticket
                  ; Rejected (context, Worker.Invalid_input
                      "Detail observation has an invalid child budget.") ]
      }
    else
      match Entries.find_opt context.entry_id t with
      | Some old when old.context = context && Core.ticket_id old.ticket = Core.ticket_id ticket ->
        { next = t; effects = [] }
      | previous ->
        let entry =
          { context; ticket; handle = None; forwarded_epoch = None
          ; reported = false; forgotten = false; error = None
          }
        in
        { next = Entries.add context.entry_id entry t
        ; effects = Option.fold ~none:[] ~some:retire previous
        }
  ;;

  let retain t wanted =
    let wanted =
      Rrbvec.fold_left
        (fun routes (id, generation, root) -> Entries.add id (generation, root) routes)
        Entries.empty wanted
    in
    let next, reversed =
      Entries.fold (fun id entry (next, reversed) ->
        if Entries.find_opt id wanted = Some (entry.context.request_generation, entry.context.root)
        then next, reversed
        else Entries.remove id next, List.rev_append (retire entry) reversed)
        t (t, [])
    in
    { next; effects = List.rev reversed }
  ;;

  let admission_error = function
    | Worker.Not_admitted Worker.Full -> Some (Worker.Service_failed "Worker request queue is full.")
    | Not_admitted Not_ready -> Some (Worker.Service_failed "Worker is not ready.")
    | Not_admitted Stopping -> Some (Worker.Service_failed "Worker is stopping.")
    | Not_admitted (Unsupported_request message) -> Some (Worker.Unsupported_operation message)
    | Answered (Error error) -> Some error
    | Interrupted (Transport_lost error) -> Some error
    | Interrupted Cancelled -> Some(Worker.Service_failed "Observation request was cancelled.")
    | Interrupted Worker_stopped -> Some(Worker.Service_failed "Worker stopped during observation.")
    | Answered (Ok _) -> None
  ;;

  let inspect_entry view entry =
    let registered = Core.observation_handle view entry.ticket in
    let handle = match entry.handle with
      | Some _ as handle -> handle
      | None -> registered
    in
    let reply = Core.reply view entry.ticket in
    let forgotten,effects =
      if entry.forgotten || (handle=None && reply=None) then entry.forgotten,[]
      else true,[Forget_initial entry.ticket]
    in
    let entry = {entry with handle;forgotten} in
    let result = Option.map (fun handle ->
      let session = Worker.observation_session handle in
      let Worker.Outline_block {uuid;_}=Worker.observation_query handle in
      let query_matches=uuid=entry.context.root in
      if not query_matches then Error (Worker.Protocol_mismatch "Detail observation root changed.")
      else if registered=None
           || not(Worker.matches_scope session entry.context.owner) then Error Worker.Revoked_session
      else Ok handle) handle in
    match result with
    | Some (Error error) ->
      None, effects @ retire entry @ [Failed (entry.context, error)]
    | None | Some (Ok _) ->
      let sample = Option.bind handle (Core.observed view) in
      let error = match handle with
        | Some handle -> Core.observation_error view handle
        | None -> Option.bind reply admission_error
      in
      (match sample,error with
       | Some sample,None ->
         let newer = Option.fold ~none:true ~some:(fun previous ->
           Worker.compare_observation_epoch sample.epoch previous > 0) entry.forwarded_epoch in
         if not newer then Some entry,effects
         else
           let delivery = if entry.reported then Updated(entry.context,sample) else Initial(entry.context,sample) in
           Some {entry with forwarded_epoch=Some sample.epoch;reported=true;error=None},
             effects @ [delivery]
       | _,Some error when entry.error<>Some error ->
         Some {entry with reported=true;error=Some error}, effects @ [Failed (entry.context, error)]
       | _ -> Some entry,effects)
  ;;

  let inspect t view =
    let next, reversed =
      Entries.fold (fun id entry (next, reversed) ->
        let updated, produced = inspect_entry view entry in
        let next = match updated with
          | None -> Entries.remove id next
          | Some updated when updated = entry -> next
          | Some updated -> Entries.add id updated next
        in
        next, List.rev_append produced reversed)
        t (t, [])
    in
    { next; effects = List.rev reversed }
  ;;

  let step t = function
    | Planned (context, ticket) -> plan t context ticket
    | Retain wanted -> retain t wanted
    | Inspect view -> inspect t view
  ;;

  let show t = Printf.sprintf "Detail_observation(contexts=%d)" (context_count t)

  let show_input_event = function
    | Planned _ -> "Planned"
    | Retain _ -> "Retain"
    | Inspect _ -> "Inspect"
  ;;
  let handle t ~entry_id ~request_generation ~root =
    Option.bind(Entries.find_opt entry_id t)(fun entry->
      if entry.context.request_generation=request_generation && entry.context.root=root then entry.handle else None)

end

module Pure_observation = struct
  include Pure_observation_machine

  module Test = struct
    include Pure_observation_machine

    let precond _state = function
      | Planned _ | Inspect _ -> true
      | Retain wanted ->
        let entries = Rrbvec.fold_left
          (fun ids (id, _, _) -> Entries.add id () ids) Entries.empty wanted in
        Entries.cardinal entries = Rrbvec.length wanted
    ;;

    let take instruction = function
      | actual :: rest when actual = instruction -> Some rest
      | _ -> None
    ;;

    let take_retirement entry effects =
      let stop = match entry.handle with
        | None -> Cancel_initial entry.ticket
        | Some handle -> Release handle
      in
      Option.bind (take stop effects) (fun rest ->
        if entry.forgotten then Some rest else take (Forget_initial entry.ticket) rest)
    ;;

    let plan_postcond before context ticket { next; effects } =
      let same_state = Entries.equal ( = ) before next in
      let previous = Entries.find_opt context.entry_id before in
      let foreign = Entries.exists
        (fun _ old -> old.ticket = ticket && old.context <> context) before in
      let valid_budget = 0 < context.maximum_children
        && context.maximum_children <= Worker_pure_data.maximum_page_size in
      match foreign, valid_budget, previous, effects with
      | true, _, _, [Rejected (owner, Worker.Invalid_input _)] ->
        same_state && owner = context
      | false, false, _, [Cancel_initial cancelled; Forget_initial forgotten;
                           Rejected (owner, Worker.Invalid_input _)] ->
        same_state && cancelled = ticket && forgotten = ticket && owner = context
      | true, _, _, _ | false, false, _, _ -> false
      | false, true, Some old, _
        when old.context = context && Core.ticket_id old.ticket = Core.ticket_id ticket ->
        same_state && effects = []
      | false, true, _, _ ->
        let without_target = Entries.remove context.entry_id in
        Entries.equal ( = ) (without_target before) (without_target next)
        && (match Entries.find_opt context.entry_id next with
            | Some replacement ->
              replacement.context = context && replacement.ticket = ticket
              && replacement.handle = None && replacement.forwarded_epoch = None
              && not replacement.reported && not replacement.forgotten && replacement.error = None
            | None -> false)
        && Option.fold ~none:(effects = []) ~some:(fun old ->
             take_retirement old effects = Some []) previous
    ;;

    let check_entries before { next; effects } check =
      Entries.for_all (fun id _ -> Entries.mem id before) next
      && Entries.fold (fun id old remaining ->
           Option.bind remaining (check id old (Entries.find_opt id next))) before
           (Some effects) = Some []
    ;;

    let retain_postcond before wanted transition =
      check_entries before transition (fun id old current effects ->
        let still_wanted = Rrbvec.exists (fun (requested, generation, root) ->
          id = requested && generation = old.context.request_generation
          && root = old.context.root) wanted in
        match still_wanted, current with
        | true, Some actual when actual = old -> Some effects
        | false, None -> take_retirement old effects
        | _ -> None)
    ;;

    let check_report old current sample error effects =
      match sample, error with
      | _, Some error when old.error <> Some error ->
        if current.reported && current.error = Some error
           && current.forwarded_epoch = old.forwarded_epoch
        then take (Failed (old.context, error)) effects
        else None
      | Some sample, None when Option.fold ~none:true
          ~some:(fun epoch -> Worker.compare_observation_epoch sample.Worker.epoch epoch > 0)
          old.forwarded_epoch ->
        if current.reported && current.error = None && current.forwarded_epoch = Some sample.epoch
        then take (if old.reported then Updated (old.context, sample) else Initial (old.context, sample)) effects
        else None
      | _ ->
        if current.reported = old.reported && current.error = old.error
           && current.forwarded_epoch = old.forwarded_epoch
        then Some effects
        else None
    ;;

    let inspect_postcond before view transition =
      check_entries before transition (fun _ old current effects ->
        let registered = Core.observation_handle view old.ticket in
        let handle = match old.handle with Some _ -> old.handle | None -> registered in
        let reply = Core.reply view old.ticket in
        let forgotten = old.forgotten || Option.is_some handle || Option.is_some reply in
        let after_forget =
          if forgotten && not old.forgotten then take (Forget_initial old.ticket) effects
          else Some effects
        in
        let may_forward handle =
          let Worker.Outline_block { uuid; _ } = Worker.observation_query handle in
          uuid = old.context.root && Option.is_some registered
          && Worker.matches_scope (Worker.observation_session handle) old.context.owner
        in
        Option.bind after_forget (fun effects ->
          match current, handle with
          | None, Some handle when not (may_forward handle) ->
            (match effects with
             | Release actual :: Failed (context, error) :: rest
               when actual = handle && context = old.context ->
               let Worker.Outline_block { uuid; _ } = Worker.observation_query handle in
               (match error with
                | Worker.Revoked_session when uuid = old.context.root -> Some rest
                | Worker.Protocol_mismatch _ when uuid <> old.context.root -> Some rest
                | _ -> None)
             | _ -> None)
          | Some current, _ when current.context = old.context && current.ticket = old.ticket
                              && current.forgotten = forgotten && current.handle = handle
                              && Option.fold ~none:true ~some:may_forward handle ->
            let sample, error = match handle with
              | Some handle -> Core.observed view handle, Core.observation_error view handle
              | None -> None, Option.bind reply admission_error
            in
            check_report old current sample error effects
          | _ -> None))
    ;;

    let postcond before event transition =
      precond before event &&
      match event with
      | Planned (context, ticket) -> plan_postcond before context ticket transition
      | Retain wanted -> retain_postcond before wanted transition
      | Inspect view -> inspect_postcond before view transition
    ;;

    let arb_input_event state =
      let routes, events = Entries.fold (fun id entry (routes, events) ->
        let context = entry.context in
        let route = id, context.request_generation, context.root in
        let superseded = id, Int64.lognot context.request_generation, context.root in
        let competing = { context with entry_id = id ^ ":competing" } in
        Rrbvec.push_back routes route,
        (Planned (context, entry.ticket)
         :: Planned (competing, entry.ticket)
         :: Retain (Rrbvec.singleton superseded)
         :: events))
        state (Rrbvec.empty, [])
      in
      let events = if Entries.is_empty state then [Retain routes]
        else Retain routes :: Retain Rrbvec.empty :: events in
      QCheck.oneof_list ~print:show_input_event events
    ;;
  end
end

let failed_child_submission pending capture mode = match pending,capture,mode with
  |Some(Journal_graph_request.Create_child command),Some capture,Failed _->
    Option.map(fun chain->command,chain)(Journal_capture.retained_chain capture)
  |_->None
;;
let pending_submission (t:t)=failed_child_submission t.pending t.child_capture t.mode
let retained_pending_submission draft=
  failed_child_submission draft.draft_pending(Some draft.draft_capture)draft.draft_mode
