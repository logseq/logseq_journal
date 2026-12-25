type phase =
  | Prepared
  | Local_committed
  | Uploading
  | Remote_stored
  | Metadata_pending
  | Complete
  | Cancelled
[@@deriving yojson]

type t =
  { operation_id : Graph_types.Uuid.t
  ; origin : string
  ; account : string
  ; graph : Graph_types.Uuid.t
  ; asset : Graph_types.Uuid.t
  ; version : Asset_descriptor.version
  ; title : string
  ; size : int64
  ; staged_file : string
  ; replace_reference : Graph_types.Uuid.t option
  ; target : Graph_types.Uuid.t
  ; local_mutation : Graph_types.Uuid.t
  ; metadata_mutation : Graph_types.Uuid.t
  ; journal_day : int option
  ; journal_title : string option
  ; phase : phase
  ; revision : int
  }

type rejection = Invalid_phase_transition | Invalid_checkpoint

let legacy_max_revision = 6

module Config = struct
  type t =
    { operation_id : Graph_types.Uuid.t
    ; origin : string
    ; account : string
    ; graph : Graph_types.Uuid.t
    ; asset : Graph_types.Uuid.t
    ; version : Asset_descriptor.version
    ; title : string
    ; size : int64
    ; staged_file : string
    ; replace_reference : Graph_types.Uuid.t option
    ; target : Graph_types.Uuid.t
    ; local_mutation : Graph_types.Uuid.t
    ; metadata_mutation : Graph_types.Uuid.t
    ; journal_day : int option
    ; journal_title : string option
    }
end

module Machine = struct
  type nonrec t = t

  type config = Config.t
  type init_error = string

  type input_event =
    | Advance of phase
    | Restore of { phase : phase; revision : int }

  type output_instruction = Rejected of rejection

  type transition =
    { next : t
    ; effects : output_instruction list
    }

  let initial
        ({ operation_id
        ; origin
        ; account
        ; graph
        ; asset
        ; version
        ; title
        ; size
        ; staged_file
        ; replace_reference
        ; target
        ; local_mutation
        ; metadata_mutation
        ; journal_day
        ; journal_title
        } : config)
    =
    if
      origin = ""
      || account = ""
      || String.trim title = ""
      || String.length title > 1024
      || (not (String.is_valid_utf_8 title))
      || String.contains title '\000'
      || size < 0L
      || size > 209715200L
      || staged_file = ""
      || staged_file <> Filename.basename staged_file
      || staged_file = "."
      || staged_file = ".."
      || replace_reference = Some asset
      || Graph_types.Uuid.equal local_mutation metadata_mutation
      || (match journal_day, journal_title with
          | None, None -> false
          | Some day, Some title ->
            replace_reference <> None
            || (not (Journal_title.valid_journal_day day))
            || (match Journal_title.journal_page_anchor ~day with
                | Some anchor -> not (Graph_types.Uuid.equal anchor target)
                | None -> true)
            || (not (String.is_valid_utf_8 title))
            || String.contains title '\000'
          | None, Some _ | Some _, None -> true)
    then Error "Invalid asset upload intent"
    else
      Ok
        { operation_id
        ; origin
        ; account
        ; graph
        ; asset
        ; version
        ; title
        ; size
        ; staged_file
        ; replace_reference
        ; target
        ; local_mutation
        ; metadata_mutation
        ; journal_day
        ; journal_title
        ; phase = Prepared
        ; revision = 0
        }
  ;;

  let step t event =
    let accept phase revision = { next = { t with phase; revision }; effects = [] } in
    let reject reason = { next = t; effects = [ Rejected reason ] } in
    match event with
    | Advance phase ->
      (match t.phase, phase with
       | ( Prepared, Local_committed
         | Local_committed, Uploading
         | Uploading, Remote_stored
         | Remote_stored, Metadata_pending
         | Metadata_pending, Complete
         | (Prepared | Local_committed | Uploading | Remote_stored | Metadata_pending), Cancelled )
         when t.revision < max_int -> accept phase (t.revision + 1)
       | _ -> reject Invalid_phase_transition)
    | Restore { phase; revision } ->
      (* Every phase previously accepted revisions through six. Leave room for each
         advance from those checkpoints, including cancellation after Metadata_pending. *)
      let minimum, max_steps =
        match phase with
        | Prepared -> 0, 0
        | Local_committed -> 1, 1
        | Uploading -> 2, 2
        | Remote_stored -> 3, 3
        | Metadata_pending -> 4, 4
        | Complete -> 5, 5
        | Cancelled -> 1, 5
      in
      if
        t.phase = Prepared
        && t.revision = 0
        && revision >= minimum
        && revision <= legacy_max_revision + max_steps
      then accept phase revision
      else reject Invalid_checkpoint
  ;;

  let show_phase = function
    | Prepared -> "Prepared"
    | Local_committed -> "Local_committed"
    | Uploading -> "Uploading"
    | Remote_stored -> "Remote_stored"
    | Metadata_pending -> "Metadata_pending"
    | Complete -> "Complete"
    | Cancelled -> "Cancelled"
  ;;

  let show_input_event = function
    | Advance phase -> "Advance " ^ show_phase phase
    | Restore { phase; revision } ->
      Printf.sprintf "Restore %s (revision %d)" (show_phase phase) revision
  ;;

  let show (t : t) = Printf.sprintf "%s (revision %d)" (show_phase t.phase) t.revision
end

include (Machine : module type of struct include Machine end with type t := t)

let prepare
      ~operation_id
      ~origin
      ~account
      ~graph
      ~asset
      ~version
      ~title
      ~size
      ~staged_file
      ~replace_reference
      ~target
      ~local_mutation
      ~metadata_mutation
      ~journal_day
      ~journal_title
  =
  initial
    { operation_id
    ; origin
    ; account
    ; graph
    ; asset
    ; version
    ; title
    ; size
    ; staged_file
    ; replace_reference
    ; target
    ; local_mutation
    ; metadata_mutation
    ; journal_day
    ; journal_title
    }
;;

let run t event =
  match step t event with
  | { next; effects = [] } -> Ok next
  | { effects = Rejected Invalid_phase_transition :: _; _ } ->
    Error "Invalid upload phase transition"
  | { effects = Rejected Invalid_checkpoint :: _; _ } ->
    Error "Invalid persisted upload checkpoint"
;;

let advance t phase = run t (Advance phase)
let restore t ~phase ~revision = run t (Restore { phase; revision })

module Test = struct
  include Machine

  let precond _ _ = true

  let stages = [ Prepared; Local_committed; Uploading; Remote_stored; Metadata_pending; Complete ]
  let stage phase = List.find_index (fun candidate -> candidate = phase) stages
  let first_revision phase = Option.value (stage phase) ~default:1
  let last_revision phase =
    legacy_max_revision + Option.value (stage phase) ~default:(List.length stages - 1)
  ;;

  let postcond (state : t) event { next; effects } =
    let accept phase revision = next = { state with phase; revision } && effects = [] in
    let reject reason = next = state && effects = [ Rejected reason ] in
    match event with
    | Advance phase ->
      let follows =
        match stage state.phase, stage phase with
        | Some before, Some after -> after = before + 1
        | Some before, None -> before < List.length stages - 1
        | None, _ -> false
      in
      if follows && state.revision < max_int
      then accept phase (state.revision + 1)
      else reject Invalid_phase_transition
    | Restore { phase; revision } ->
      if
        state.phase = Prepared
        && state.revision = 0
        && revision >= first_revision phase
        && revision <= last_revision phase
      then accept phase revision
      else reject Invalid_checkpoint
  ;;

  let arb_input_event (state : t) =
    let open QCheck.Gen in
    let phases = Cancelled :: stages in
    let likely_advance =
      match Option.bind (stage state.phase) (fun index -> List.nth_opt stages (index + 1)) with
      | Some next -> oneof_list [ Advance next; Advance Cancelled ]
      | None -> return (Advance state.phase)
    in
    let arbitrary_advance = map (fun phase -> Advance phase) (oneof_list phases) in
    let restore =
      oneof_list phases >>= fun phase ->
      let minimum = first_revision phase in
      let revision =
        if state.phase = Prepared && state.revision = 0
        then int_range (minimum - 1) (last_revision phase + 1)
        else oneof_list [ minimum; state.revision ]
      in
      map (fun revision -> Restore { phase; revision }) revision
    in
    QCheck.make ~print:show_input_event
      (oneof_weighted [ 3, likely_advance; 2, arbitrary_advance; 2, restore ])
  ;;
end

module Pure_codec = struct
  let (let*)=Result.bind
  module Intent=struct type nonrec t=t let prepare=prepare let restore=restore end
  module Uuid=Graph_types.Uuid
  module Asset=Asset_descriptor


type asset_version =
  { checksum : string
  ; file_type : string
  }
[@@deriving yojson]

type checkpoint =
  { format_version : int
  ; operation_id : Uuid.t
  ; origin : string
  ; account : string
  ; graph : Uuid.t
  ; asset : Uuid.t
  ; version : asset_version
  ; title : string
  ; size : int64
  ; staged_file : string
  ; replace_reference : Uuid.t option
  ; target : Uuid.t
  ; local_mutation : Uuid.t
  ; metadata_mutation : Uuid.t
  ; journal_day : int option
  ; journal_title : string option
  ; phase : phase
  ; revision : int
  }
[@@deriving yojson]

let encode (i : Intent.t) =
  checkpoint_to_yojson
    { format_version = 1
    ; operation_id = i.operation_id
    ; origin = i.origin
    ; account = i.account
    ; graph = i.graph
    ; asset = i.asset
    ; version = { checksum = i.version.checksum; file_type = i.version.file_type }
    ; title = i.title
    ; size = i.size
    ; staged_file = i.staged_file
    ; replace_reference = i.replace_reference
    ; target = i.target
    ; local_mutation = i.local_mutation
    ; metadata_mutation = i.metadata_mutation
    ; journal_day = i.journal_day
    ; journal_title = i.journal_title
    ; phase = i.phase
    ; revision = i.revision
    }
  |> Yojson.Safe.to_string
;;

let decode payload =
  try
    if String.length payload > 8192
    then Error "Upload checkpoint exceeds size limit"
    else
      let json = Yojson.Safe.from_string payload in
      let () = match json with
        | `Assoc fields when List.mem_assoc "journal_day" fields && List.mem_assoc "journal_title" fields -> ()
        | _ -> raise (Failure "missing journal_day or journal_title")
      in
      let* value =
        Json_codec.decode
          checkpoint_of_yojson
          json
        |> Result.map_error (fun source ->
          let diagnostic = Failure_diagnostic.of_source
              ~operation:"restoreUploads" ~reason:"invalidContent" source in
          if Failure_diagnostic.source_class diagnostic = "unknown"
          then "Upload checkpoint shape is invalid"
          else Failure_diagnostic.encode diagnostic)
      in
      if value.format_version <> 1
      then Error "Unsupported upload checkpoint format"
      else
        let* version =
          Asset.version
            ~checksum:value.version.checksum
            ~file_type:value.version.file_type
          |> Result.map_error (fun _ -> "Upload checkpoint asset version is invalid")
        in
        let* prepared =
          Intent.prepare
            ~operation_id:value.operation_id
            ~origin:value.origin
            ~account:value.account
            ~graph:value.graph
            ~asset:value.asset
            ~version
            ~title:value.title
            ~size:value.size
            ~staged_file:value.staged_file
            ~replace_reference:value.replace_reference
            ~target:value.target
            ~local_mutation:value.local_mutation
            ~metadata_mutation:value.metadata_mutation
            ~journal_day:value.journal_day
            ~journal_title:value.journal_title
          |> Result.map_error (fun _ -> "Upload checkpoint intent is invalid")
        in
        Intent.restore prepared ~phase:value.phase ~revision:value.revision
        |> Result.map_error (fun _ -> "Upload checkpoint phase is invalid")
  with
  | Yojson.Json_error _ -> Error "Upload checkpoint JSON is invalid"
  | Failure _ | Invalid_argument _ -> Error "Upload checkpoint shape is invalid"
;;

end
