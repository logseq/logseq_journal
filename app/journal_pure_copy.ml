let maximum_text_bytes = 256 * 1024

module Clipboard_wire = struct
  type text = { text : string } [@@deriving yojson]
end

let clipboard_payload ~text =
  if not (Journal_validation.is_valid_utf_8 text)
  then Error "Clipboard text is invalid."
  else
    let payload = Clipboard_wire.text_to_yojson { text }
      |> Yojson.Safe.to_string |> Bytes.of_string in
    if Bytes.length payload > maximum_text_bytes
    then Error "application platform payload exceeds 256 KiB"
    else Ok payload
;;

module Graph = Logseq_db_types.Graph_types
module Worker = Journal_worker_coordination.Worker_api
module Keys = Set.Make (Graph.Uuid)
module Labels = Map.Make (String)

type graph_version =
  { graph_uuid : Graph.Uuid.t
  ; generation : string
  ; projection_revision : string
  }

type block_text =
  { uuid : Graph.block_uuid
  ; parent : Graph.Uuid.t
  ; page : Graph.page_uuid
  ; title : string
  }

type cursor = Worker_pure_data.child_member Worker.continuation

type child_page =
  { parent : Graph.Uuid.t
  ; revision_scope : Worker_pure_data.revision_scope
  ; scope_revision : string
  ; items : block_text list
  ; next : cursor option
  }

type read_result =
  | Info_result of graph_version
  | Block_result of block_text
  | Missing_block of Graph.block_uuid
  | Page_result of Graph.page_uuid * string option
  | Missing_page of Graph.page_uuid
  | Children_result of child_page

type input_event =
  | Start of Graph.block_uuid
  | Completed of int64 * read_result
  | Read_failed of int64 * string
  | Cancel

type output_instruction =
  | Read : int64 * 'a Worker.query * ('a -> read_result) -> output_instruction
  | Copied of string
  | Failed of string

type frame =
  { parent : Graph.Uuid.t
  ; depth : int
  ; cursor : cursor option
  ; revision : string option
  ; cursors : cursor Rrbvec.t
  ; gathered : block_text Rrbvec.t
  ; gathered_bytes : int
  }

type remaining_children =
  { depth : int
  ; items : block_text Rrbvec.t
  ; offset : int
  }

type fragment =
  { uuid : Graph.Uuid.t
  ; depth : int
  ; title : string
  }

type outline =
  { version : graph_version
  ; page : Graph.page_uuid
  ; visited : Keys.t
  ; fragments : fragment Rrbvec.t
  ; bytes : int
  }

type traversal =
  { outline : outline
  ; current : frame
  ; parents : remaining_children list
  }

type selected_root =
  { root : Graph.block_uuid
  ; version : graph_version
  }

type reference_target =
  { uuid : Graph.Uuid.t
  ; depth : int
  }

type references =
  { outline : outline
  ; labels : string option Labels.t
  ; queued : reference_target Rrbvec.t
  ; next_reference : int
  ; label_bytes : int
  }

type pending_read =
  | Graph_before of Graph.block_uuid
  | Outline_root of selected_root
  | Page_root of selected_root
  | Child_page of traversal
  | Reference_page of references * reference_target
  | Reference_block of references * reference_target
  | Graph_after of graph_version * string

type pending =
  { ticket : int64
  ; read : pending_read
  }

type t =
  { next_ticket : int64
  ; pending : pending option
  }

type config = unit
type init_error = |

type transition =
  { next : t
  ; effects : output_instruction list
  }

let initial () = Ok { next_ticket = 1L; pending = None }
let stop t effects = { next = { t with pending = None }; effects }
let fail t message = stop t [ Failed message ]

let block_text (block : Graph.block) =
  { uuid = block.uuid; parent = block.parent; page = block.page; title = block.title }
;;

let info_result (info : Worker.graph_info) =
  Info_result
    { graph_uuid = info.graph_uuid
    ; generation = info.generation
    ; projection_revision = info.projection_revision
    }
;;

let same_version first second =
  Graph.Uuid.equal first.graph_uuid second.graph_uuid
  && String.equal first.generation second.generation
  && String.equal first.projection_revision second.projection_revision
;;

let block_result = function
  | Worker_pure_data.V2_present_block { value; _ } -> Block_result (block_text value.block)
  | V2_missing_block { uuid; _ } -> Missing_block uuid
;;

let page_result = function
  | Worker_pure_data.V2_present_page { page; _ } ->
    Page_result (page.uuid, if page.recycled then None else Some page.title)
  | V2_missing_page { uuid; _ } -> Missing_page uuid
;;

let children_result (reply : Worker.children) =
  let items =
    List.map (fun (child : Worker_pure_data.child_member) -> block_text child.value.block)
      reply.items
  in
  Children_result
    { parent = reply.parent
    ; revision_scope = reply.revision_scope
    ; scope_revision = reply.scope_revision
    ; items
    ; next = reply.next
    }
;;

let read t pending_read =
  let ticket = t.next_ticket in
  let instruction =
    match pending_read with
    | Graph_before _ | Graph_after _ -> Read (ticket, Worker.Graph_info, info_result)
    | Outline_root { root; _ } ->
      Read (ticket, Worker.Outline_block { uuid = root; revision = None }, block_result)
    | Page_root { root; _ } ->
      Read (ticket, Worker.Page { uuid = root; revision = None }, page_result)
    | Reference_page (_, { uuid; _ }) ->
      Read (ticket, Worker.Page { uuid; revision = None }, page_result)
    | Reference_block (_, { uuid; _ }) ->
      Read (ticket, Worker.Outline_block { uuid; revision = None }, block_result)
    | Child_page { current; _ } ->
      Read
        ( ticket
        , Worker.Child_members { parent = current.parent; revision = None; after = current.cursor }
        , children_result )
  in
  { next = { next_ticket = Int64.succ ticket; pending = Some { ticket; read = pending_read } }
  ; effects = [ instruction ]
  }
;;

let frame parent depth =
  { parent
  ; depth
  ; cursor = None
  ; revision = None
  ; cursors = Rrbvec.empty
  ; gathered = Rrbvec.empty
  ; gathered_bytes = 0
  }
;;

let child_text depth source =
  let indent = String.make (2 * depth) ' ' in
  "\n"
  ^ indent
  ^ "- "
  ^ String.concat ("\n" ^ indent ^ "  ") (String.split_on_char '\n' source)
;;

let fragment_text depth title =
  if depth = 0 then title else child_text depth title
;;

let fragment_bytes depth title =
  if depth = 0
  then String.length title
  else
    String.fold_left
      (fun size char -> if char = '\n' then size + (2 * depth) + 2 else size)
      (String.length title + (2 * depth) + 3)
      title
;;

let too_large = "The selected block is too large to copy."

let add_fragment (outline : outline) (fragment : fragment) =
  let bytes = outline.bytes + fragment_bytes fragment.depth fragment.title in
  if bytes > maximum_text_bytes
  then Error too_large
  else if not (Journal_validation.is_valid_utf_8 fragment.title)
  then Error "The block text is invalid."
  else Ok { outline with bytes; fragments = Rrbvec.push_back outline.fragments fragment }
;;

let enqueue_references refs ~depth title =
  if depth > Journal_model.maximum_reference_depth
  then refs
  else
    Journal_model.fold_copy_reference_ids title ~init:refs ~f:(fun refs id ->
      if Labels.mem id refs.labels
      then refs
      else
        match Graph.Uuid.of_string id with
        | Error _ -> refs
        | Ok uuid ->
          { refs with
            labels = Labels.add id None refs.labels
          ; queued = Rrbvec.push_back refs.queued { uuid; depth }
          })
;;

let render_outline (outline : outline) labels =
  let lookup id = Option.join (Labels.find_opt id labels) in
  let buffer = Buffer.create outline.bytes in
  let rec append fragments =
    match fragments () with
    | Seq.Nil -> Ok (Buffer.contents buffer)
    | Seq.Cons ((fragment : fragment), rest) ->
      (match Journal_model.render_copy_references ~lookup ~maximum_bytes:maximum_text_bytes
               fragment.title with
       | Error () -> Error too_large
       | Ok title ->
         if Buffer.length buffer + fragment_bytes fragment.depth title > maximum_text_bytes
         then Error too_large
         else (
           Buffer.add_string buffer (fragment_text fragment.depth title);
           append rest))
  in
  append (Rrbvec.to_seq outline.fragments)
;;

let read_next_reference t refs =
  if refs.next_reference < Rrbvec.length refs.queued
  then (
    let target = Rrbvec.nth refs.queued refs.next_reference in
    read t (Reference_page ({ refs with next_reference = refs.next_reference + 1 }, target)))
  else
    match render_outline refs.outline refs.labels with
    | Error message -> fail t message
    | Ok text -> read t (Graph_after (refs.outline.version, text))
;;

let resolve_references t outline =
  let labels =
    Rrbvec.fold_left
      (fun labels (fragment : fragment) ->
         Labels.add (Graph.Uuid.to_string fragment.uuid) (Some fragment.title) labels)
      Labels.empty outline.fragments
  in
  let refs = { outline; labels; queued = Rrbvec.empty; next_reference = 0; label_bytes = 0 } in
  let refs =
    Rrbvec.fold_left
      (fun refs (fragment : fragment) -> enqueue_references refs ~depth:1 fragment.title)
      refs outline.fragments
  in
  read_next_reference t refs
;;

let settle_reference t refs (target : reference_target) title =
  match title with
  | None -> read_next_reference t refs
  | Some title ->
    let label_bytes = refs.label_bytes + String.length title in
    if label_bytes > maximum_text_bytes
    then fail t too_large
    else
      let labels = Labels.add (Graph.Uuid.to_string target.uuid) (Some title) refs.labels in
      let refs = enqueue_references { refs with labels; label_bytes } ~depth:(target.depth + 1) title in
      read_next_reference t refs
;;

let read_root_children t { root; version } ~page ~title =
  let outline =
    { version; page; visited = Keys.singleton root; fragments = Rrbvec.empty; bytes = 0 }
  in
  match add_fragment outline { uuid = root; depth = 0; title } with
  | Error message -> fail t message
  | Ok outline -> read t (Child_page { outline; current = frame root 1; parents = [] })
;;

let rec advance t outline = function
  | [] -> resolve_references t outline
  | current :: parents when current.offset >= Rrbvec.length current.items ->
    advance t outline parents
  | current :: parents ->
    let child = Rrbvec.nth current.items current.offset in
    if current.depth > maximum_text_bytes / 2
    then fail t "The selected outline is too deep to copy."
    else (
      match add_fragment outline { uuid = child.uuid; depth = current.depth; title = child.title } with
      | Error message -> fail t message
      | Ok outline ->
        read t (Child_page
          { outline
          ; current = frame child.uuid (current.depth + 1)
          ; parents = { current with offset = current.offset + 1 } :: parents
          }))
;;

let gather_children t { outline; current; parents } (reply : child_page) =
  if not (Graph.Uuid.equal current.parent reply.parent)
     || reply.revision_scope <> Worker_pure_data.V2_children_revision current.parent
     || Option.exists (( <> ) reply.scope_revision) current.revision
  then fail t "The selected outline changed while copying."
  else
    let rec validate visited = function
      | [] -> Some visited
      | (child : block_text) :: rest ->
        if Keys.mem child.uuid visited
           || not (Graph.Uuid.equal child.parent current.parent)
           || not (Graph.Uuid.equal child.page outline.page)
        then None
        else validate (Keys.add child.uuid visited) rest
    in
    match validate outline.visited reply.items with
    | None -> fail t "The selected outline changed or contains invalid children."
    | Some visited ->
      let gathered = Rrbvec.append current.gathered (Rrbvec.of_list reply.items) in
      let gathered_bytes =
        List.fold_left
          (fun n (child : block_text) ->
             n + fragment_bytes current.depth child.title)
          current.gathered_bytes
          reply.items
      in
      if outline.bytes + gathered_bytes > maximum_text_bytes
      then fail t too_large
      else (
        let outline = { outline with visited } in
        match reply.next with
        | Some cursor when Rrbvec.fold_left
                             (fun found previous -> found || previous = cursor)
                             false current.cursors ->
          fail t "The child continuation did not advance."
        | Some cursor ->
          let current =
            { current with
              cursor = Some cursor
            ; revision = Some reply.scope_revision
            ; cursors = Rrbvec.push_back current.cursors cursor
            ; gathered
            ; gathered_bytes
            }
          in
          read t (Child_page { outline; current; parents })
        | None -> advance t outline ({ depth = current.depth; items = gathered; offset = 0 } :: parents))
;;

let finish t text =
  match clipboard_payload ~text with
  | Ok _ -> stop t [ Copied text ]
  | Error _ -> fail t too_large
;;

let complete t read_stage result =
  match read_stage, result with
  | Graph_before root, Info_result version -> read t (Outline_root { root; version })
  | Outline_root selected, Block_result block when Graph.Uuid.equal block.uuid selected.root ->
    read_root_children t selected ~page:block.page ~title:block.title
  | Outline_root selected, Missing_block uuid when Graph.Uuid.equal uuid selected.root ->
    read t (Page_root selected)
  | Outline_root _, Missing_block _ -> fail t "The selected block no longer exists."
  | Page_root selected, Page_result (uuid, Some title) when Graph.Uuid.equal uuid selected.root ->
    read_root_children t selected ~page:uuid ~title
  | Page_root _, (Page_result _ | Missing_page _) -> fail t "The selected page is unavailable."
  | Child_page traversal, Children_result reply -> gather_children t traversal reply
  | Reference_page (refs, target), Page_result (uuid, title)
    when Graph.Uuid.equal target.uuid uuid ->
    settle_reference t refs target title
  | Reference_page (refs, target), Missing_page uuid when Graph.Uuid.equal target.uuid uuid ->
    read t (Reference_block (refs, target))
  | Reference_block (refs, target), Block_result block when Graph.Uuid.equal target.uuid block.uuid ->
    settle_reference t refs target (Some block.title)
  | Reference_block (refs, target), Missing_block uuid when Graph.Uuid.equal target.uuid uuid ->
    settle_reference t refs target None
  | Graph_after (before, text), Info_result after when same_version before after -> finish t text
  | _ -> fail t "The graph changed or returned an unexpected copy result. Try again."
;;

let step t = function
  | Cancel -> stop t []
  | Start root -> read t (Graph_before root)
  | Completed (ticket, result) ->
    (match t.pending with
     | Some pending when pending.ticket = ticket -> complete t pending.read result
     | _ -> { next = t; effects = [] })
  | Read_failed (ticket, message) ->
    (match t.pending with
     | Some pending when pending.ticket = ticket -> fail t ("Unable to copy block: " ^ message)
     | _ -> { next = t; effects = [] })
;;

let show_input_event = function
  | Start _ -> "Start"
  | Cancel -> "Cancel"
  | Read_failed (ticket, _) -> Printf.sprintf "Read_failed(%Ld)" ticket
  | Completed (ticket, result) ->
    let kind = match result with
      | Info_result _ -> "Graph_info"
      | Block_result _ -> "Outline_block"
      | Missing_block _ -> "Missing_block"
      | Page_result _ -> "Page"
      | Missing_page _ -> "Missing_page"
      | Children_result _ -> "Child_members"
    in
    Printf.sprintf "Completed(%Ld, %s)" ticket kind
;;

let show t =
  match t.pending with
  | None -> "Idle"
  | Some { ticket; read } ->
    let stage = match read with
      | Graph_before _ -> "Graph_before"
      | Outline_root _ -> "Outline_root"
      | Page_root _ -> "Page_root"
      | Child_page _ -> "Child_page"
      | Reference_page _ -> "Reference_page"
      | Reference_block _ -> "Reference_block"
      | Graph_after _ -> "Graph_after"
    in
    Printf.sprintf "%s(%Ld)" stage ticket
;;

module Test : Stm_spec.TEST
  with type t = t
   and type input_event = input_event
   and type output_instruction = output_instruction
   and type transition = transition
   and type config = config
   and type init_error = init_error = struct
  type nonrec t = t
  type nonrec input_event = input_event
  type nonrec output_instruction = output_instruction
  type nonrec transition = transition =
    { next : t
    ; effects : output_instruction list
    }
  type nonrec config = config
  type nonrec init_error = init_error

  let initial = initial
  let step = step
  let show_input_event = show_input_event
  let show = show

  let precond state = function
    | Cancel | Start _ -> true
    | Completed (ticket, _) | Read_failed (ticket, _) ->
      ticket >= 1L && ticket < state.next_ticket
  ;;

  let query_matches : type a. pending_read -> a Worker.query -> bool = fun stage query ->
    match stage, query with
    | (Graph_before _ | Graph_after _), Worker.Graph_info -> true
    | Outline_root { root; _ }, Worker.Outline_block { uuid; revision = None }
    | Page_root { root; _ }, Worker.Page { uuid; revision = None } -> Graph.Uuid.equal root uuid
    | Reference_page (_, target), Worker.Page { uuid; revision = None }
    | Reference_block (_, target), Worker.Outline_block { uuid; revision = None } ->
      Graph.Uuid.equal target.uuid uuid
    | Child_page { current; _ }, Worker.Child_members { parent; revision = None; after } ->
      Graph.Uuid.equal current.parent parent && current.cursor = after
    | _ -> false
  ;;

  let checked_terminal state { next; _ } =
    next.pending = None && next.next_ticket = state.next_ticket
  ;;

  let valid_text text =
    String.length text <= maximum_text_bytes && Journal_validation.is_valid_utf_8 text
  ;;

  let postcond state event ({ next; effects } as transition) =
    let fresh_read matches =
      match next.pending, effects with
      | Some { ticket; read }, [ Read (emitted, query, _) ] ->
        ticket = state.next_ticket && emitted = ticket
        && next.next_ticket = Int64.succ ticket && query_matches read query && matches read
      | _ -> false
    in
    let terminal = checked_terminal state transition in
    let failed = terminal && match effects with [ Failed message ] -> message <> "" | _ -> false in
    let unchanged = next = state && effects = [] in
    let reference_settled (refs : references) =
      failed || fresh_read (function
        | Reference_page (next, _) -> next.outline = refs.outline
        | Graph_after (version, _) -> version = refs.outline.version
        | _ -> false)
    in
    let root_children selected page title =
      if not (valid_text title) then failed
      else
        fresh_read (function
          | Child_page { outline; current; parents = [] } ->
            current.parent = selected.root && current.cursor = None
            && outline.page = page && outline.version = selected.version
            && Rrbvec.to_list outline.fragments = [ { uuid = selected.root; depth = 0; title } ]
          | _ -> false)
    in
    let child_page { outline; current; parents } (reply : child_page) =
      (* Detect invalid membership independently of the reducer's incremental walk. *)
      let ids = List.map (fun (child : block_text) -> child.uuid) reply.items in
      let unique = Keys.of_list ids in
      let valid_membership =
        Keys.cardinal unique = List.length ids && Keys.disjoint unique outline.visited
        && List.for_all (fun (child : block_text) ->
          child.parent = current.parent && child.page = outline.page) reply.items
      in
      let valid_scope =
        reply.parent = current.parent
        && reply.revision_scope = Worker_pure_data.V2_children_revision current.parent
        && Option.fold ~none:true ~some:(String.equal reply.scope_revision) current.revision
      in
      let repeated_cursor = match reply.next with
        | None -> false
        | Some cursor -> List.mem cursor (Rrbvec.to_list current.cursors)
      in
      let page_bytes =
        List.fold_left (fun n (child : block_text) ->
          n + fragment_bytes current.depth child.title)
          current.gathered_bytes reply.items
      in
      if not valid_membership || not valid_scope || repeated_cursor
         || outline.bytes + page_bytes > maximum_text_bytes
      then failed
      else
        match reply.next with
        | Some cursor ->
          fresh_read (function
            | Child_page { outline = updated; current = continued; _ } ->
              continued.parent = current.parent && continued.cursor = Some cursor
              && continued.revision = Some reply.scope_revision
              && Rrbvec.to_list continued.gathered = Rrbvec.to_list current.gathered @ reply.items
              && Rrbvec.to_list updated.fragments = Rrbvec.to_list outline.fragments
            | _ -> false)
        | None ->
          let candidate =
            match Rrbvec.to_list current.gathered @ reply.items with
            | child :: _ -> Some (current.depth, child)
            | [] -> List.find_map (fun siblings ->
                if siblings.offset < Rrbvec.length siblings.items
                then Some (siblings.depth, Rrbvec.nth siblings.items siblings.offset)
                else None) parents
          in
          let fragments = Rrbvec.to_list outline.fragments in
          match candidate with
          | None ->
            let has_references =
              List.exists
                (fun (fragment : fragment) ->
                   Journal_model.fold_copy_reference_ids fragment.title ~init:false
                     ~f:(fun _ _ -> true))
                fragments
            in
            (has_references && failed)
            || fresh_read (function
              | Reference_page (refs, _) -> has_references && refs.outline.version = outline.version
              | Graph_after (version, text) ->
                version = outline.version
                && (has_references
                    || text = String.concat "" (List.map (fun (fragment : fragment) ->
                         fragment_text fragment.depth fragment.title) fragments))
              | _ -> false)
          | Some (depth, child) ->
            if depth > maximum_text_bytes / 2 || not (valid_text child.title)
               || outline.bytes + fragment_bytes depth child.title > maximum_text_bytes
            then failed
            else
              fresh_read (function
                | Child_page { outline = updated; current = below; _ } ->
                  below.parent = child.uuid && below.depth = depth + 1 && below.cursor = None
                  && updated.version = outline.version
                  && Rrbvec.to_list updated.fragments =
                     fragments @ [ { uuid = child.uuid; depth; title = child.title } ]
                | _ -> false)
    in
    match event, state.pending with
    | Cancel, _ -> terminal && effects = []
    | Start root, _ -> fresh_read (function Graph_before target -> target = root | _ -> false)
    | Read_failed (ticket, _), Some pending when pending.ticket = ticket -> failed
    | Completed (ticket, result), Some pending when pending.ticket = ticket ->
      (match pending.read, result with
       | Graph_before root, Info_result version ->
         fresh_read (function Outline_root selected -> selected = { root; version } | _ -> false)
       | Outline_root selected, Block_result block when block.uuid = selected.root ->
         root_children selected block.page block.title
       | Outline_root selected, Missing_block uuid when uuid = selected.root ->
         fresh_read (function Page_root target -> target = selected | _ -> false)
       | Page_root selected, Page_result (uuid, Some title) when uuid = selected.root ->
         root_children selected uuid title
       | Child_page traversal, Children_result reply -> child_page traversal reply
       | Reference_page (refs, target), Missing_page uuid when uuid = target.uuid ->
         fresh_read (function Reference_block (same, block) -> same = refs && block = target | _ -> false)
       | Reference_page (refs, target), Page_result (uuid, _)
       | Reference_block (refs, target), Missing_block uuid when uuid = target.uuid ->
         reference_settled refs
       | Reference_block (refs, target), Block_result block when block.uuid = target.uuid ->
         reference_settled refs
       | Graph_after (before, text), Info_result version when version = before ->
         (match clipboard_payload ~text with
          | Ok _ -> terminal && effects = [ Copied text ]
          | Error _ -> failed)
       | _ -> failed)
    | (Completed _ | Read_failed _), _ -> unchanged
  ;;

  let uuid serial =
    Graph.Uuid.of_string (Printf.sprintf "a2000000-0000-4000-9000-%012Lx" serial)
    |> Result.get_ok
  ;;

  let graph_version =
    { graph_uuid = uuid 0L; generation = "generation"; projection_revision = "projection" }
  ;;

  let arb_input_event state =
    let root = uuid state.next_ticket in
    let other = [ 2, Start root; 1, Cancel ] in
    let stale = match state.pending with
      | None -> Int64.pred state.next_ticket
      | Some pending -> Int64.pred pending.ticket
    in
    let other =
      if stale < 1L then other
      else (2, Completed (stale, Info_result graph_version)) :: other
    in
    let events = match state.pending with
      | None -> other
      | Some { ticket; read } ->
        let complete weight result = weight, Completed (ticket, result) in
        let replies = match read with
          | Graph_before _ -> [ complete 24 (Info_result graph_version) ]
          | Outline_root selected ->
            [ complete 18 (Block_result
                { uuid = selected.root; parent = selected.root; page = uuid 0L; title = "Block" })
            ; complete 8 (Missing_block selected.root)
            ; complete 1 (Missing_block root)
            ]
          | Page_root selected ->
            [ complete 20 (Page_result (selected.root, Some "Page"))
            ; complete 2 (Missing_page selected.root)
            ]
          | Child_page { outline; current; _ } ->
            let reply =
              { parent = current.parent
              ; revision_scope = Worker_pure_data.V2_children_revision current.parent
              ; scope_revision = Option.value ~default:"children" current.revision
              ; items = []
              ; next = None
              }
            in
            let child =
              { uuid = root; parent = current.parent; page = outline.page; title = "Line 1\nLine 2" }
            in
            [ complete 16 (Children_result reply)
            ; complete 7 (Children_result { reply with items = [ child ] })
            ; complete 1 (Children_result { reply with items = [ child; child ] })
            ]
          | Reference_page (_, target) ->
            [ complete 20 (Page_result (target.uuid, Some "Page"))
            ; complete 2 (Missing_page target.uuid)
            ]
          | Reference_block (_, target) ->
            [ complete 20 (Missing_block target.uuid) ]
          | Graph_after (version, _) ->
            [ complete 20 (Info_result version)
            ; complete 3 (Info_result { version with projection_revision = "changed" })
            ]
        in
        (1, Read_failed (ticket, "synthetic read failure")) :: (replies @ other)
    in
    QCheck.make ~print:show_input_event
      (QCheck.Gen.oneof_weighted
         (List.map (fun (weight, event) -> weight, QCheck.Gen.return event) events))
  ;;
end
