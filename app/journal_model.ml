type task_state =
  | No_status
  | Status of string
  | Default_status
  | Invalid_status of string

type status_category =
  | Todo_category
  | Doing_category
  | Done_category
  | Later_category

let status_category = function
  | No_status | Invalid_status _ -> None
  | Status _ | Default_status -> Some Todo_category
;;

let status_name ?(lookup = fun _ -> None) = function
  | No_status -> "No status"
  | Default_status -> "Default task status"
  | Invalid_status value -> "Invalid status: " ^ value
  | Status uuid ->
    (match lookup uuid with
     | Some title when String.trim title <> "" -> title
     | Some _ -> "Unnamed status"
     | None -> "Unavailable status (" ^ uuid ^ ")")
;;

type t =
  { id : string
  ; page_id : string
  ; journal_day : int option
  ; parent_id : string option
  ; sibling_order : string
  ; source : string
  ; asset_file_type : string option
  ; properties : Logseq_db_types.Graph_types.property_summary list
  ; display_properties : Logseq_db_types.Graph_types.property_summary list
  ; reactions : Logseq_db_types.Graph_types.reaction_summary list
  ; bot_authored : bool
  ; task_state : task_state
  ; tag_titles : string list
  ; tags_present : bool
  ; attachments_present : bool
  ; child_count : int
  ; creation_time : Journal_time.t
  ; revision : string
  ; last_mutation_id : string
  }

let create_on_page
      ~id
      ~page_id
      ~journal_day
      ~parent_id
      ~sibling_order
      ~source
      ~task_state
      ~child_count
      ~creation_time
      ~revision
      ~last_mutation_id
  =
  if not (Journal_validation.is_uuid id)
  then Error "Journal entry ID must be a UUID"
  else if not (Journal_validation.is_uuid page_id)
  then Error "Journal page ID must be a UUID"
  else if
    Option.fold
      ~none:false
      ~some:(fun day -> not (Journal_validation.is_journal_day day))
      journal_day
  then Error "Journal day must be a valid YYYYMMDD date"
  else if
    match parent_id with
    | Some parent_id -> not (Journal_validation.is_uuid parent_id)
    | None -> false
  then Error "Journal parent ID must be a UUID"
  else if
    match parent_id with
    | Some parent_id -> String.equal id parent_id
    | None -> false
  then Error "Journal entry cannot be its own parent"
  else if
    String.equal sibling_order ""
    || String.length sibling_order > 512
    || (not (Journal_validation.is_valid_utf_8 sibling_order))
    || Journal_validation.contains_nul sibling_order
  then Error "Journal sibling order is invalid"
  else if child_count < 0
  then Error "Journal child count must not be negative"
  else if String.equal revision ""
  then Error "Journal revision must not be empty"
  else if not (Journal_validation.is_uuid last_mutation_id)
  then Error "Journal mutation ID must be a UUID"
  else (
    match Journal_validation.validate_block_source source with
    | Error error -> Error error
    | Ok () ->
      Ok
        { id
        ; page_id
        ; journal_day
        ; parent_id
        ; sibling_order
        ; source
        ; asset_file_type = None
        ; properties = []
        ; display_properties = []
        ; reactions = []
        ; bot_authored = false
        ; task_state
        ; tag_titles = []
        ; tags_present = false
        ; attachments_present = false
        ; child_count
        ; creation_time
        ; revision
        ; last_mutation_id
        })
;;

let create
      ~id
      ~page_id
      ~journal_day
      ~parent_id
      ~sibling_order
      ~source
      ~task_state
      ~child_count
      ~creation_time
      ~revision
      ~last_mutation_id
  =
  create_on_page
    ~id
    ~page_id
    ~journal_day:(Some journal_day)
    ~parent_id
    ~sibling_order
    ~source
    ~task_state
    ~child_count
    ~creation_time
    ~revision
    ~last_mutation_id
;;

let id value = value.id
let page_id value = value.page_id
let parent_id value = value.parent_id
let sibling_order value = value.sibling_order
module Graph = Logseq_db_types.Graph_types

let reference uuid = "[[" ^ Graph.Uuid.to_string uuid ^ "]]"

let rec internal_source = function
  | Graph.Internal_null -> ""
  | Internal_bool value -> if value then "Yes" else "No"
  | Internal_number value | Internal_string value | Internal_keyword value -> value
  | Internal_uuid uuid -> reference uuid
  | Internal_list values -> String.concat ", " (List.map internal_source values)
  | Internal_map values -> String.concat ", " (List.map (fun (key,value) ->
      internal_source key ^ ": " ^ internal_source value) values)
;;

let datetime_source ~localtime unix_ms =
  let (tm : Unix.tm) = localtime (Int64.to_float unix_ms /. 1000.) in
  Printf.sprintf "%04d-%02d-%02d %02d:%02d"
    (tm.tm_year+1900) (tm.tm_mon+1) tm.tm_mday tm.tm_hour tm.tm_min
;;

let property_source ~localtime = function
  | Graph.Checkbox_value value -> if value then "Yes" else "No"
  | Default_value value ->
    (match Graph.Uuid.of_string value with
     | Ok uuid -> reference uuid
     | Error _ -> value)
  | String_value value | Url_value value | Number_value value | Raw_number_value value
  | Keyword_value value | Property_value value | Json_value value -> value
  | Node_value uuid | Asset_value uuid | Entity_value uuid | Class_value uuid
  | Page_value uuid -> reference uuid
  | Date_value {journal_day} -> Printf.sprintf "%04d-%02d-%02d"
      (journal_day / 10000)
      (journal_day / 100 mod 100)
      (journal_day mod 100)
  | Datetime_value {unix_ms} ->
    datetime_source ~localtime unix_ms
  | Any_value value -> internal_source value
  | Map_value values -> internal_source (Internal_map values)
  | Collection_value values -> internal_source (Internal_list values)
;;

let property_sources ?(localtime = Unix.localtime) properties =
  List.filter_map (fun (p : Graph.property_summary) ->
    if p.schema.hidden || p.ident = "logseq.property/status" || p.ident = "block/tags" || p.values = [] then None
       else (
      let render = function
        | Graph.Default_value "logseq.property/priority.low" when p.ident = "logseq.property/priority" -> "Low"
        | Default_value "logseq.property/priority.medium" when p.ident = "logseq.property/priority" -> "Medium"
        | Default_value "logseq.property/priority.high" when p.ident = "logseq.property/priority" -> "High"
        | Default_value "logseq.property/priority.urgent" when p.ident = "logseq.property/priority" -> "Urgent"
        | value -> property_source ~localtime value
      in
      let values = List.map render p.values |> List.filter (fun s -> String.trim s <> "") in
      if values = [] then None
         else
           Some
             (p.title, String.concat ", " values ^ if p.values_truncated then " …" else "")))
    properties
;;

let source value =
  if String.trim value.source <> "" then value.source else
  List.find_map (fun (p : Graph.property_summary) ->
    if p.ident = "logseq.property/value" then
      Some (String.concat ", " (List.map (property_source ~localtime:Unix.localtime) p.values)) else None)
      value.display_properties
    |> Option.value ~default:value.source
;;

let properties value = value.properties

let creator_id properties =
  List.find_map (fun (property : Graph.property_summary) ->
    match property.ident, property.values with
    | "logseq.property/created-by-ref", [ Graph.Entity_value uuid ] ->
      Some uuid
    | _ -> None) properties
;;

let display_properties value = value.display_properties
let reactions value = value.reactions
let bot_authored value = value.bot_authored

let with_reactions_and_author value ~reactions ~bot_authored =
  { value with reactions; bot_authored }
;;

let with_properties ?(localtime = Unix.localtime) value ~properties =
  let display_properties = List.map (fun (p : Graph.property_summary) ->
    {p with values=List.map (function
      | Graph.Datetime_value {unix_ms} -> Graph.String_value (datetime_source ~localtime unix_ms)
      | value -> value) p.values}) properties in
  {value with properties; display_properties}
;;

let is_image_file_type value =
  match String.lowercase_ascii (String.trim value) with
  | "png"
  | "jpg"
  | "jpeg"
  | "gif"
  | "webp"
  | "heic"
  | "heif"
  | "tif"
  | "tiff"
  | "bmp"
  | "avif" -> true
  | _ -> false
;;

let asset_file_type value = value.asset_file_type
let with_asset_file_type value ~asset_file_type = { value with asset_file_type }
let has_tags value = value.tags_present || value.tag_titles <> []

let has_attachments value =
  value.attachments_present
  || Option.fold ~none:false ~some:(fun t -> String.trim t <> "") value.asset_file_type
;;

let with_content_metadata value ~tags_present ~attachments_present =
  { value with tags_present; attachments_present }
;;

let task_state value = value.task_state
let child_count value = value.child_count
let creation_time value = value.creation_time
let journal_day_opt value = value.journal_day

let journal_day value =
  match value.journal_day with
  | Some day -> day
  | None -> invalid_arg "Non-journal block in journal feed"
;;

let revision value = value.revision
let last_mutation_id value = value.last_mutation_id

let with_child_count value ~child_count =
  if child_count < 0
  then Error "Journal child count must not be negative"
  else Ok { value with child_count }
;;

let tag_titles value = value.tag_titles

let has_tag value ~name =
  let normalize title = String.lowercase_ascii (String.trim title) in
  let name = normalize name in
  List.exists (fun title -> normalize title = name) value.tag_titles
;;

let with_tag_titles value ~tag_titles =
  { value with
    tag_titles = List.filter (fun title -> String.trim title <> "") tag_titles
  }
;;

(* The literal-text renderer recognizes only exact UUID links. Scanning is linear
   in source bytes, with the same validator used for block identity. *)
let fold_references source ~init ~f =
  let length = String.length source in
  let rec scan offset acc =
    if offset >= length
    then acc
    else if source.[offset] = '\\'
    then scan (min length (offset + 2)) acc
    else if
      offset + 40 <= length
      && source.[offset] = '['
      && source.[offset + 1] = '['
      && source.[offset + 38] = ']'
      && source.[offset + 39] = ']'
    then (
      let id = String.sub source (offset + 2) 36 in
      if Journal_validation.is_uuid id
      then scan (offset + 40) (f acc offset (String.lowercase_ascii id))
      else scan (offset + 1) acc)
    else scan (offset + 1) acc
  in
  scan 0 init
;;

let maximum_reference_depth = 16

let expand_references ~fold ~lookup ~maximum_bytes ~maximum_expansions ~fallback source =
  let remaining = ref maximum_expansions in
  let rec expand path depth source =
    let output = Buffer.create (min 65536 (String.length source)) in
    let copied = ref 0
    and cyclic = ref false in
    fold source (fun start_pos end_pos id label ->
      Buffer.add_substring output source !copied (start_pos - !copied);
      let replacement =
        if List.mem id path
        then (
          cyclic := true;
          None)
        else if depth >= maximum_reference_depth
        then None
        else if !remaining = 0
        then fallback ()
        else (
          match lookup id with
          | None -> None
          | Some target ->
            decr remaining;
            let result = expand (id :: path) (depth + 1) (Option.value label ~default:target) in
            if Option.is_none result then cyclic := true;
            result)
      in
      (* Reserve space for the literal suffix, so a large expansion falls back
         to its original token without truncating the surrounding source. *)
      let replacement =
        Option.bind replacement (fun text ->
          if
            Buffer.length output + String.length text + String.length source - end_pos
            <= maximum_bytes
          then Some text
          else fallback ())
      in
      (match replacement with
       | Some text -> Buffer.add_string output text
       | None -> Buffer.add_substring output source start_pos (end_pos - start_pos));
      copied := end_pos);
    Buffer.add_substring output source !copied (String.length source - !copied);
    if !cyclic && depth > 0 then None else Some (Buffer.contents output)
  in
  Option.value (expand [] 0 source) ~default:source
;;

let render_references ~lookup source =
  let fold source emit =
    fold_references source ~init:() ~f:(fun () offset id -> emit offset (offset + 40) id None)
  in
  expand_references ~fold ~lookup ~maximum_bytes:65536 ~maximum_expansions:256
    ~fallback:(fun () -> None) source
;;

(* Parse once per source, independently of graph identity. Resolved output is
   never cached: graph-session sources and their epoch fences remain authoritative. *)
module Title = struct
  module I = Mldoc.Inline
  module B = Mldoc.Type

  type run =
    { text : string
    ; styles : string list
    ; url : string option
    ; reference : string option [@default None]
    }
  [@@deriving yojson]

  type t = run list
  type reference_style = Expanded | Bracketed | Linked

  type atom =
    | Text of string
    | Span of string * atom list
    | External of string * atom list
    | Reference of string * string * atom list option

  let config =
    Mldoc.Conf.of_yojson
      (`Assoc
          [ "format", `String "Markdown"
          ; "keep_line_break", `Bool true
          ; "parse_marker", `Bool false
          ; "parse_priority", `Bool false
          ])
    |> Result.get_ok
  ;;

  let reference_id id =
    if Journal_validation.is_uuid id then Some (String.lowercase_ascii id) else None
  ;;

  let bracket_contents token =
    let length = String.length token in
    if length >= 4
       && String.starts_with ~prefix:"[[" token
       && String.ends_with ~suffix:"]]" token
    then Some (String.sub token 2 (length - 4))
    else None
  ;;

  let external_url url =
    let value =
      match url with
      | I.Complex { protocol; link }
        when String.lowercase_ascii protocol = "https"
             || String.lowercase_ascii protocol = "http" ->
        String.lowercase_ascii protocol
        ^ ":"
        ^ if String.starts_with ~prefix:"//" link then link else "//" ^ link
      | _ -> I.string_of_url url
    in
    match
      String.lowercase_ascii (Uri.scheme (Uri.of_string value) |> Option.value ~default:"")
    with
    | "https" | "http" | "mailto" -> Some value
    | _ -> None
  ;;

  exception Title_budget

  let spend budget =
    decr budget;
    if !budget < 0 then raise Title_budget
  ;;

  let rec inline budget value =
    spend budget;
    match value with
    | I.Plain text | Spaces text | Verbatim text -> Text text
    | Code text -> Span ("code", [ Text text ])
    | Break_Line | Hard_Break_Line -> Text "\n"
    | Emphasis (kind, content) ->
      Span
        ( (match kind with
           | `Bold -> "bold"
           | `Italic -> "italic"
           | `Underline -> "underline"
           | `Strike_through -> "strike"
           | `Highlight -> "highlight")
        , List.map (inline budget) content )
    | Link link ->
      let labeled =
        match link.label with
        | [] | [ Plain "" ] -> false
        | _ -> true
      in
      let label =
        if labeled
        then List.map (inline budget) link.label
        else
          [ Text
              (Option.value (external_url link.url) ~default:(I.string_of_url link.url))
          ]
      in
      (match link.url with
       | I.Page_ref target -> Reference (target, link.full_text, if labeled then Some label else None)
       | _ ->
         (match external_url link.url with
          | Some url when not (String.starts_with ~prefix:"!" link.full_text) ->
            External (url, label)
          | _ -> Text link.full_text))
    | Tag content -> Span ("tag", Text "#" :: List.map (inline budget) content)
    | Subscript content | Superscript content ->
      Span ("", List.map (inline budget) content)
    | Entity entity -> Text entity.unicode
    | Latex_Fragment (Inline text | Displayed text) -> Text text
    | Target text | Radio_Target text | Inline_Html text | Inline_Hiccup text -> Text text
    | Export_Snippet (_, text) -> Text text
    | Inline_Source_Block block -> Span ("code", [ Text block.code ])
    | Email email -> Text (email.local_part ^ "@" ^ email.domain)
    | Nested_link value ->
      (match bracket_contents value.content with
       | Some target -> Reference (target, value.content, None)
       | None -> Text value.content)
    | Cookie (Percent value) -> Text (Printf.sprintf "[%d%%]" value)
    | Cookie (Absolute (current, total)) -> Text (Printf.sprintf "[%d/%d]" current total)
    | Footnote_Reference value -> Text ("[^" ^ value.name ^ "]")
    | Timestamp (Date value) -> Text (Mldoc.Timestamp.to_string value)
    | Macro value ->
      Text
        ("{{"
         ^ value.name
         ^ (match value.arguments with
            | [] -> ""
            | args -> " " ^ String.concat ", " args)
         ^ "}}")
    | Timestamp (Scheduled value) -> Text ("SCHEDULED: " ^ Mldoc.Timestamp.to_string value)
    | Timestamp (Deadline value) -> Text ("DEADLINE: " ^ Mldoc.Timestamp.to_string value)
    | Timestamp (Closed value) -> Text ("CLOSED: " ^ Mldoc.Timestamp.to_string value)
    | Timestamp (Clock (Started value)) ->
      Text ("CLOCK: " ^ Mldoc.Timestamp.to_string value)
    | Timestamp (Clock (Stopped value)) ->
      Text
        ("CLOCK: "
         ^ Mldoc.Timestamp.to_string value.start
         ^ "--"
         ^ Mldoc.Timestamp.to_string value.stop)
    | Timestamp (Range value) ->
      Text
        (Mldoc.Timestamp.to_string value.start
         ^ "--"
         ^ Mldoc.Timestamp.to_string value.stop)
  ;;

  let inlines budget values = List.map (fun (value, _) -> inline budget value) values

  let rec blocks budget values =
    let rec join = function
      | [] -> []
      | [ value ] -> block budget value
      | value :: (next :: _ as rest) ->
        block budget value
        @ (match value, next with
           | B.Paragraph_Sep _, _ | _, B.Paragraph_Sep _ -> []
           | _ -> [ Text "\n" ])
        @ join rest
    in
    join values

  and block budget value =
    spend budget;
    match value with
    | B.Paragraph content -> inlines budget content
    | Heading heading -> inlines budget heading.title
    | Paragraph_Sep _ -> [ Text "\n\n" ]
    | Paragraph_line text -> [ Text text ]
    | Quote content -> blocks budget content
    | List items -> List.concat_map (item budget) items
    | Src source -> [ Span ("code", [ Text (String.concat "" source.lines) ]) ]
    | Example lines -> [ Span ("code", [ Text (String.concat "" lines) ]) ]
    | Property_Drawer _ | Drawer _ | Comment _ | CommentBlock _ -> []
    | Footnote_Definition (_, content) -> inlines budget content
    | Table table ->
      let rows = Option.to_list table.header @ List.concat table.groups in
      List.concat_map
        (fun row ->
           List.concat_map
             (fun column -> List.map (inline budget) column @ [ Text "  " ])
             row
           @ [ Text "\n" ])
        rows
    | Custom (_, _, content, _) -> blocks budget content
    | Displayed_Math text | Raw_Html text | Hiccup text -> [ Text text ]
    | Latex_Fragment (Inline text | Displayed text) -> [ Text text ]
    | Latex_Environment (_, _, text) | Export (_, _, text) -> [ Text text ]
    | Horizontal_Rule -> [ Text "—" ]
    | Directive (name, value) -> [ Text (name ^ ": " ^ value) ]
    | Results -> []

  and item budget value =
    [ Text
        (match value.B.number with
         | Some n -> string_of_int n ^ ". "
         | None -> "• ")
    ]
    @ blocks budget value.content
    @ [ Text "\n" ]
    @ List.concat_map (item budget) value.items
  ;;

  let cache = Hashtbl.create 128
  let order = Queue.create ()
  let bytes = ref 0
  let mutex = Mutex.create ()
  let maximum_cache_entries = 512
  let maximum_cache_bytes = 2 * 1024 * 1024

  (* A complexity admission check, not a second Markdown parser. mldoc's
     nested-link backtracking can otherwise spend seconds on a short title. *)
  let safe_to_parse source =
    let depth = ref 0
    and markup = ref 0
    and safe = ref true in
    String.iter
      (function
        | '[' | '(' | '{' ->
          incr depth;
          incr markup;
          if !depth > 32 || !markup > 4096 then safe := false
        | ']' | ')' | '}' -> depth := max 0 (!depth - 1)
        | _ -> ())
      source;
    !safe
  ;;

  let parse source =
    if String.length source > 65536
    then [ Text source ]
    else (
      Mutex.lock mutex;
      Fun.protect
        ~finally:(fun () -> Mutex.unlock mutex)
        (fun () ->
           match Hashtbl.find_opt cache source with
           | Some value -> value
           | None ->
             let value =
               try
                 if safe_to_parse source
                 then Mldoc.Parser.parse config source |> List.map fst |> blocks (ref 512)
                 else [ Text source ]
               with
               | _ -> [ Text source ]
             in
             while
               Hashtbl.length cache >= maximum_cache_entries
               || !bytes + String.length source > maximum_cache_bytes
             do
               let old = Queue.pop order in
               Hashtbl.remove cache old;
               bytes := !bytes - String.length old
             done;
             Hashtbl.add cache source value;
             Queue.push source order;
             bytes := !bytes + String.length source;
             value))
  ;;

  let reference_ids source =
    let seen = Hashtbl.create 8
    and ids = ref [] in
    let rec visit = function
      | Reference (target, _, _) ->
        Option.iter (fun id ->
          if not (Hashtbl.mem seen id)
          then (
            Hashtbl.add seen id ();
            ids := id :: !ids))
          (reference_id target)
      | Span (_, content) | External (_, content) ->
        List.iter visit content
      | Text _ -> ()
    in
    List.iter visit (parse source);
    List.rev !ids
  ;;

  let render ?(reference_style = Expanded) ?(lookup = fun _ -> None) source =
    let remaining = ref 256
    and work = ref 512 in
    let rec expand path depth styles url atoms =
      let output = ref []
      and size = ref 0
      and cyclic = ref false in
      let emit runs =
        List.iter
          (fun run ->
             size := !size + String.length run.text;
             output := run :: !output)
          runs
      in
      let emit_atom atom =
        let text_run text = { text; styles; url; reference = None } in
        decr work;
        if !work >= 0
        then (
          match atom with
          | Text text -> emit [ text_run text ]
          | Span (style, content) ->
            let runs, cycle =
              expand
                path
                depth
                (if style = "" then styles else style :: styles)
                url
                content
            in
            cyclic := !cyclic || cycle;
            emit runs
          | External (target, content) ->
            let runs, cycle = expand path depth styles (Some target) content in
            cyclic := !cyclic || cycle;
            emit runs
          | Reference (target, token, label) ->
            let contents =
              if reference_style = Expanded then None else bracket_contents token
            in
            let brackets runs =
              match contents with
              | None -> runs
              | Some _ ->
                let bracket text = { (text_run text) with styles = "reference-bracket" :: styles } in
                bracket "[[" :: (runs @ [ bracket "]]" ])
            in
            let emit_reference ?id runs =
              let runs = brackets runs in
              match id with
              | Some id when reference_style = Linked && path = [] ->
                (* The entire expansion opens the outer reference, even if its
                   label contains references or URLs of its own. *)
                emit (List.map (fun run -> { run with url = None; reference = Some id }) runs)
              | _ -> emit runs
            in
            let fallback ?id () =
              emit_reference ?id [ text_run (Option.value contents ~default:token) ]
            in
            match reference_id target with
            | None -> fallback ()
            | Some id when List.mem id path -> cyclic := true; fallback ()
            | Some _ when depth >= maximum_reference_depth || !remaining = 0 -> fallback ()
            | Some id ->
              match lookup id with
              | None -> fallback ()
              | Some target ->
                decr remaining;
                let content = match label with Some label -> label | None -> parse target in
                let runs, cycle = expand (id :: path) (depth + 1) styles None content in
                let delimiter_bytes = if Option.is_some contents then 4 else 0 in
                if cycle
                then (
                  cyclic := true;
                  fallback ~id ())
                else if
                  !size + delimiter_bytes
                  + List.fold_left (fun n run -> n + String.length run.text) 0 runs
                  > 65536
                then fallback ~id ()
                else emit_reference ~id runs)
      in
      List.iter emit_atom atoms;
      List.rev !output, !cyclic
    in
    let runs, _ = expand [] 0 [] None (parse source) in
    if
      List.fold_left (fun n run -> n + String.length run.text) 0 runs > 65536 || !work < 0
    then [ { text = source; styles = []; url = None; reference = None } ]
    else runs
  ;;

  let plain runs = String.concat "" (List.map (fun run -> run.text) runs)
  let to_yojson runs = `List (List.map run_to_yojson runs)
end

let reference_ids = Title.reference_ids

let positioned_markdown = { Title.config with inline_type_with_pos = true }

let copy_link_label token id =
  let rec before_destination i =
    if i > 1 && (token.[i] = ' ' || token.[i] = '\t')
    then before_destination (i - 1)
    else i
  in
  fold_references token ~init:None ~f:(fun label at target ->
    if target <> id || at < 3
    then label
    else
      let open_paren = before_destination (at - 1) in
      if token.[open_paren] = '(' && token.[open_paren - 1] = ']'
      then Some (String.sub token 1 (open_paren - 2))
      else label)
;;

(* Edit only the source slices that mldoc identifies as references. Copy uses
   the original bytes between those slices, including Markdown delimiters. *)
let iter_copy_references source emit =
  let length = String.length source in
  let has_uuid = fold_references source ~init:false ~f:(fun _ _ _ -> true) in
  let rec inlines depth offset limit =
    if depth < maximum_reference_depth && offset < limit
    then (
      let text = String.sub source offset (limit - offset) in
      let parsed = try Mldoc.Inline.parse_opt positioned_markdown text with _ -> None in
      parsed
      |> Option.iter (List.iter (function
        | node, Some { Mldoc.Pos.start_pos; end_pos }
          when start_pos >= 0 && start_pos < end_pos && end_pos <= limit - offset ->
          let start_pos = offset + start_pos and end_pos = offset + end_pos in
          let reference id label = emit start_pos end_pos id label in
          (match node with
           | Mldoc.Inline.Link { url = Page_ref target; _ }
             when source.[start_pos] = '[' ->
             Option.iter (fun id ->
               if start_pos + 1 < end_pos && source.[start_pos + 1] = '['
               then reference id None
               else
                 let token = String.sub source start_pos (end_pos - start_pos) in
                 Option.iter (fun label -> reference id (Some label)) (copy_link_label token id))
               (Title.reference_id target)
           | Nested_link { content; _ } ->
             Option.bind (Title.bracket_contents content) Title.reference_id
             |> Option.iter (fun id -> reference id None)
           | Emphasis _ ->
             let marker = source.[start_pos] in
             let rec leading i =
               if i < end_pos && source.[i] = marker then leading (i + 1) else i
             in
             let rec trailing i =
               if i > start_pos && source.[i - 1] = marker then trailing (i - 1) else i
             in
             inlines (depth + 1) (leading start_pos) (trailing end_pos)
           | Tag _ -> inlines (depth + 1) (start_pos + 1) end_pos
           | _ -> ())
        | _ -> ())))
  in
  if has_uuid && Title.safe_to_parse source
  then
    if String.contains source '`' || String.contains source '~'
    then (
      let blocks = try Some (Mldoc.Parser.parse Title.config source) with _ -> None in
      Option.iter
        (fun blocks ->
           let offset =
             List.fold_left
               (fun offset -> function
                  | Mldoc.Type.Src _, { Mldoc.Pos.start_pos; end_pos }
                    when offset <= start_pos && start_pos < end_pos && end_pos <= length ->
                    inlines 0 offset start_pos;
                    end_pos
                  | _ -> offset)
               0 blocks
           in
           inlines 0 offset length)
        blocks)
    else inlines 0 0 length
;;

let fold_copy_reference_ids source ~init ~f =
  let acc = ref init in
  let rec visit source =
    iter_copy_references source (fun _ _ id label ->
      acc := f !acc id;
      Option.iter visit label)
  in
  visit source;
  !acc
;;

let render_copy_references ~lookup ~maximum_bytes source =
  let exception Expansion_limit in
  try
    Ok (expand_references ~fold:iter_copy_references ~lookup ~maximum_bytes
          ~maximum_expansions:8192 ~fallback:(fun () -> raise Expansion_limit) source)
  with
  | Expansion_limit -> Error ()
;;
