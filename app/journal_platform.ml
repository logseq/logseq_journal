module Graph_service = Logseq_db_worker_lui.Logseq_db_worker_lui_service

type network_lifecycle =
  | Backgrounded of { generation : int64 }
  | Foreground_resumed of { generation : int64 }

type local_account_binding =
  { user_id : string
  ; managed_sync_origin : string
  }

let envelope_header_size = 32
let maximum_envelope_payload_bytes = 256 * 1024

let encode_versioned_envelope ~runtime_generation ~graph_generation tag payload =
  let payload_length = Bytes.length payload in
  if
    payload_length > maximum_envelope_payload_bytes
    || Int64.compare runtime_generation 0L < 0
    || Int64.compare graph_generation 0L < 0
  then Error "application platform payload exceeds 256 KiB"
  else (
    let bytes = Bytes.make (envelope_header_size + payload_length) '\000' in
    Bytes.blit_string "LJP2" 0 bytes 0 4;
    Bytes.set_uint16_le bytes 4 2;
    Bytes.set_uint16_le bytes 6 tag;
    Bytes.set_int64_le bytes 8 runtime_generation;
    Bytes.set_int64_le bytes 16 graph_generation;
    Bytes.set_int32_le bytes 24 (Int32.of_int payload_length);
    Bytes.blit payload 0 bytes envelope_header_size payload_length;
    Ok bytes)
;;

let encode_envelope tag payload =
  encode_versioned_envelope ~runtime_generation:0L ~graph_generation:0L tag payload
;;

let decode_versioned_envelope bytes =
  let length = Bytes.length bytes in
  if length < envelope_header_size
  then Error "application platform envelope is truncated"
  else if length > envelope_header_size + maximum_envelope_payload_bytes
  then Error "application platform envelope exceeds its bound"
  else if not (Bytes.sub_string bytes 0 4 = "LJP2")
  then Error "application platform envelope magic is invalid"
  else if Bytes.get_uint16_le bytes 4 <> 2
  then Error "application platform envelope version is unsupported"
  else if Bytes.get_int32_le bytes 28 <> 0l
  then Error "application platform envelope reserved field is invalid"
  else (
    let tag = Bytes.get_uint16_le bytes 6 in
    let runtime_generation = Bytes.get_int64_le bytes 8 in
    let graph_generation = Bytes.get_int64_le bytes 16 in
    let payload_length = Bytes.get_int32_le bytes 24 in
    if
      Int64.compare runtime_generation 0L < 0
      || Int64.compare graph_generation 0L < 0
      || Int32.compare payload_length 0l < 0
      || Int32.to_int payload_length <> length - envelope_header_size
    then Error "application platform envelope payload length is invalid"
    else
      Ok
        ( tag
        , runtime_generation
        , graph_generation
        , Bytes.sub bytes envelope_header_size (Int32.to_int payload_length) ))
;;

let decode_envelope accepted_tags bytes =
  Result.bind (decode_versioned_envelope bytes) (fun (tag, runtime, graph, payload) ->
    if not (List.mem tag accepted_tags)
    then Error "application platform envelope tag is unsupported"
    else if runtime <> 0L || graph <> 0L
    then Error "application platform envelope generation fields are invalid"
    else Ok payload)
;;

let decode_network_lifecycle bytes =
  Result.bind (decode_envelope [ 15 ] bytes) (fun payload ->
    if Bytes.length payload <> 16
    then Error "application network lifecycle packet has an invalid length"
    else if Bytes.sub_string payload 0 4 <> "LJP1"
    then Error "application network lifecycle magic is invalid"
    else if Bytes.get_uint16_le payload 4 <> 1
    then Error "application network lifecycle version is unsupported"
    else (
      let generation = Bytes.get_int64_le payload 8 in
      if Int64.compare generation 0L < 0
      then Error "application network lifecycle generation is invalid"
      else (
        match Bytes.get_uint16_le payload 6 with
        | 1 -> Ok (Backgrounded { generation })
        | 2 -> Ok (Foreground_resumed { generation })
        | _ -> Error "application network lifecycle transition is unsupported")))
;;

let authenticated_user_request = encode_envelope 6 Bytes.empty |> Result.get_ok
let local_account_binding_request = encode_envelope 20 Bytes.empty |> Result.get_ok
let scope_json (scope : Graph_service.startup_scope) =
  `Assoc ["accountGeneration",`Int scope.account_generation;"presentationGeneration",`Int scope.presentation_generation]
;;
let decode_scope = function
  | `Assoc fields ->
    (match List.assoc_opt "accountGeneration" fields,List.assoc_opt "presentationGeneration" fields with
     | Some (`Int account_generation),Some (`Int presentation_generation) when account_generation>=0 && presentation_generation>=0 ->
       Ok ({account_generation;presentation_generation} : Graph_service.startup_scope)
     | _ -> Error "Invalid startup scope")
  | _ -> Error "Invalid startup scope"
;;
let scoped_request tag scope =
  encode_envelope tag (Bytes.of_string (Yojson.Safe.to_string (scope_json scope))) |> Result.get_ok
;;
let scoped_online_requested_request = scoped_request 30
let scoped_online_cancelled_request = scoped_request 32
let scoped_timeline_presented_request = scoped_request 22
let decode_online_event bytes =
  Result.bind (decode_versioned_envelope bytes) (fun (tag,_,_,payload) ->
    if tag<>34 && tag<>35 then Error "Not an online intent" else
    try Result.map (fun scope -> tag=34,scope) (decode_scope (Yojson.Safe.from_string (Bytes.to_string payload)))
    with Yojson.Json_error _ -> Error "Invalid online intent")
;;
let decode_authenticated_scope bytes =
  Result.bind (decode_envelope [7] bytes) (fun payload ->
    try match Yojson.Safe.from_string (Bytes.to_string payload) with
      | `Assoc fields -> (match List.assoc_opt "startupScope" fields with
          | Some scope -> decode_scope scope | None -> Error "Missing authentication scope")
      | _ -> Error "Invalid authentication scope"
    with Yojson.Json_error _ -> Error "Invalid authentication scope")
;;

let timeline_presented_request = encode_envelope 22 Bytes.empty |> Result.get_ok

module Json = struct
  type account = { userId : string option; managedSyncOrigin : string option }
  [@@deriving yojson]
  type startup_scope = { accountGeneration : int; presentationGeneration : int }
  [@@deriving yojson]
  type user =
    { userId : string option
    ; startupScope : startup_scope option [@default None]
    }
  [@@deriving yojson]
  type challenge = { challengeId : string } [@@deriving yojson]
  type token = { challengeId : string; token : string } [@@deriving yojson]
  type sign_out = { signedOut : bool } [@@deriving yojson]
  type ready = { ready : bool } [@@deriving yojson]
  type presented = { presented : bool } [@@deriving yojson]
  type copied = { copied : bool } [@@deriving yojson]
end

let decode_json label decoder bytes =
  try Logseq_db_types.Json_codec.decode decoder (Yojson.Safe.from_string (Bytes.to_string bytes))
  with Yojson.Json_error _ -> Error (label ^ " is not valid JSON")
;;

let bounded_string maximum value =
  if String.length value > 0 && String.length value <= maximum
     && Journal_validation.is_valid_utf_8 value && not (String.contains value '\000')
  then Ok value else Error "platform auth text is invalid"
;;

let secure_origin value =
  let uri = Uri.of_string value in
  match Uri.scheme uri, Uri.host uri with
  | Some "https", Some _ when String.length value <= 2048 -> Ok value
  | _ -> Error "managed-sync origin must be one bounded HTTPS origin"
;;

let decode_local_account_binding bytes =
  let ( let* ) = Result.bind in
  let* payload = decode_envelope [21] bytes in
  let* wire = decode_json "local-account-binding response" Json.account_of_yojson payload in
  match wire.userId, wire.managedSyncOrigin with
  | None, None -> Ok None
  | Some user_id, Some managed_sync_origin ->
    let* user_id = bounded_string 512 user_id in
    let* managed_sync_origin = secure_origin managed_sync_origin in
    Ok (Some { user_id; managed_sync_origin })
  | _ -> Error "local-account-binding response fields are invalid"
;;

let decode_timeline_presented bytes =
  let ( let* ) = Result.bind in
  let* payload = decode_envelope [23] bytes in
  let* wire = decode_json "Timeline-presented response" Json.presented_of_yojson payload in
  if wire.presented then Ok () else Error "Timeline-presented response is malformed"
;;

let decode_authenticated_user bytes =
  let ( let* ) = Result.bind in
  let* payload = decode_envelope [7] bytes in
  let* wire = decode_json "authenticated-user response" Json.user_of_yojson payload in
  match wire.userId with
  | None -> Ok None
  | Some user -> Result.map Option.some (bounded_string 512 user)
;;

let json_request tag encoder value =
  encoder value |> Yojson.Safe.to_string |> Bytes.of_string |> encode_envelope tag
;;

let id_token_request (challenge : Graph_service.token_request) =
  json_request 8 Json.challenge_to_yojson
    { challengeId = Graph_service.token_request_id challenge } |> Result.get_ok
;;

let decode_id_token_response ~challenge_id bytes =
  let ( let* ) = Result.bind in
  let* payload = decode_envelope [9] bytes in
  let* wire = decode_json "ID-token response" Json.token_of_yojson payload in
  if String.equal wire.challengeId challenge_id
  then bounded_string maximum_envelope_payload_bytes wire.token
  else Error "ID-token response is unsolicited"
;;

let sign_out_request = encode_envelope 10 Bytes.empty |> Result.get_ok

let decode_sign_out_response bytes =
  let ( let* ) = Result.bind in
  let* payload = decode_envelope [11] bytes in
  let* wire = decode_json "sign-out response" Json.sign_out_of_yojson payload in
  if wire.signedOut then Ok () else Error "sign-out response fields are invalid"
;;

let is_prepare_to_terminate_event bytes =
  match decode_envelope [12] bytes with
  | Ok payload -> Bytes.length payload = 0
  | Error _ -> false
;;

let termination_ready_request = encode_envelope 13 Bytes.empty |> Result.get_ok

let decode_termination_ready_response bytes =
  let ( let* ) = Result.bind in
  let* payload = decode_envelope [14] bytes in
  let* wire = decode_json "termination-ready response" Json.ready_of_yojson payload in
  if wire.ready then Ok () else Error "termination-ready response fields are invalid"
;;

let decode_environment_event bytes =
  Result.bind (decode_envelope [24] bytes) (fun payload ->
    match Yojson.Basic.from_string (Bytes.to_string payload) |> Journal_environment.decode_json with
    | Ok snapshot -> Ok snapshot
    | Error error -> Error ("environment event: " ^ error)
    | exception Yojson.Json_error _ -> Error "environment event is not valid JSON")
;;

let is_environment_event bytes = Result.is_ok (decode_envelope [24] bytes)

let copy_text_request ~text =
  Result.bind (Journal_pure_copy.clipboard_payload ~text) (encode_envelope 28)
;;

let decode_copy_text_response bytes =
  let ( let* ) = Result.bind in
  let* payload = decode_envelope [29] bytes in
  let* wire = decode_json "clipboard response" Json.copied_of_yojson payload in
  if wire.copied then Ok () else Error "Clipboard write was not acknowledged."
;;

module Draft_store = struct
  type t = { directory : string; binding : local_account_binding
    ; directory_sync : (string -> unit) option
    ; cleanup_pending : string list option ref }
  type draft = { graph : string; parent : string option; capture : Journal_capture.t }

  module Wire = struct
    module Graph = Logseq_db_types.Graph_types
    type asset = { name : string; title : string; kind : string } [@@deriving yojson]
    type share = { id : string; time : int64; day : int; minute : int } [@@deriving yojson]
    type draft =
      { graph : string; parent : string option; source : string; task : string option
      ; bot_page : Graph.bot_page option [@default None]
      ; share : share option [@default None]
      ; interrupted : bool; assets : asset list }
    [@@deriving yojson { strict = false }]
    type snapshot = { version : int; origin : string; user : string; drafts : draft list }
    [@@deriving yojson]
  end

  let create ~directory ~binding = {directory;binding;directory_sync=None;cleanup_pending=ref None}
  module For_testing = struct
    let with_directory_sync t synchronize = {t with directory_sync=Some synchronize}
  end
  let maximum_metadata = 2 * 1024 * 1024
  let maximum_media = 128 * 1024 * 1024
  let maximum_file = 32 * 1024 * 1024
  let fail cause = invalid_arg cause
  let protect operation =
    try Ok(operation ()) with
    | Invalid_argument cause -> Error cause
    | Unix.Unix_error(cause,_,_) -> Error("Draft storage: " ^ Unix.error_message cause)
    | Sys_error _ -> Error "Draft storage file access failed."
    | Yojson.Json_error _ -> Error "Draft recovery metadata is malformed."
    | End_of_file -> Error "Draft recovery file is truncated."

  let parent t = Filename.concat t.directory "JournalDrafts-v1"
  let directory t = Filename.concat (parent t)
    (Digest.to_hex(Digest.string(t.binding.managed_sync_origin ^ "\000" ^ t.binding.user_id)))
  let exists path = try ignore(Unix.lstat path);true with
    | Unix.Unix_error(Unix.ENOENT,_,_) -> false
  let private_directory path =
    if not(exists path) then Unix.mkdir path 0o700;
    let stat=Unix.lstat path in
    if stat.st_kind<>Unix.S_DIR || stat.st_uid<>Unix.getuid() || stat.st_perm land 0o077<>0
    then fail "Draft storage directory is not private."
  let prepare t = private_directory(parent t);private_directory(directory t)
  let regular path limit =
    let stat=Unix.lstat path in
    if stat.st_kind<>Unix.S_REG || stat.st_uid<>Unix.getuid() || stat.st_size>limit
    then fail "Draft recovery file is unsafe or exceeds its size limit.";
    stat.st_size
  let media_name name =
    String.length name=38 && String.ends_with ~suffix:".media" name
    && String.for_all(fun character->match character with '0'..'9'|'a'..'f'->true|_->false)
      (String.sub name 0 32)
  let owned name = name="state.json" || media_name name
    || String.starts_with ~prefix:"pending-" name
  let sync_directory path =
    let descriptor=Unix.openfile path [Unix.O_RDONLY] 0 in
    Fun.protect ~finally:(fun()->Unix.close descriptor)(fun()->Unix.fsync descriptor)
  let atomic ?(committed=fun()->()) ?(synchronize=sync_directory) path write =
    let temporary,channel=Filename.open_temp_file ~temp_dir:(Filename.dirname path)
      ~mode:[Open_binary] "pending-" ".tmp" in
    Fun.protect ~finally:(fun()->close_out_noerr channel;
      if exists temporary then Unix.unlink temporary) (fun()->
      Unix.chmod temporary 0o600;
      write channel;
      flush channel;Unix.fsync(Unix.descr_of_out_channel channel);close_out channel;
      Unix.rename temporary path;committed();synchronize(Filename.dirname path))
  let read path limit =
    let size=regular path limit in
    let channel=open_in_bin path in
    Fun.protect ~finally:(fun()->close_in_noerr channel)(fun()->
      if (Unix.fstat(Unix.descr_of_in_channel channel)).st_size<>size
      then fail "Draft recovery file changed while reading.";
      really_input_string channel size)
  let copy source destination =
    ignore(regular source maximum_file);
    let channel=open_in_bin source in
    Fun.protect ~finally:(fun()->close_in_noerr channel)(fun()->
      atomic destination (fun output->
        let buffer=Bytes.create 65536 in
        let rec loop total =
          let count=input channel buffer 0 (Bytes.length buffer) in
          if total+count>maximum_file then fail "Draft attachment exceeds 32 MiB.";
          if count>0 then (output_bytes output (Bytes.sub buffer 0 count);loop(total+count)) in
        loop 0))
  let uuid text = Result.is_ok(Logseq_db_types.Graph_types.Uuid.of_string text)
  let share_time (share : Wire.share) =
    if not (uuid share.id) then fail "Shared draft identity is invalid.";
    match Journal_time.create ~instant_unix_ms:share.time ~local_day:share.day
      ~local_minute_of_day:share.minute with
    | Ok value -> value
    | Error _ -> fail "Shared draft date is invalid."

  let validate drafts =
    if List.length drafts>128 then fail "Draft recovery exceeds 128 drafts.";
    let keys=Hashtbl.create 128 in
    let media_count=ref 0 in
    List.iter(fun (draft:Wire.draft)->
      if not(uuid draft.graph) || not(Option.fold ~none:true ~some:uuid draft.parent)
      then fail "Draft recovery graph or parent identity is invalid.";
      media_count:= !media_count+List.length draft.assets;
      if !media_count>256 then fail "Draft recovery exceeds 256 attachments.";
      let key=draft.graph,draft.parent in
      if Hashtbl.mem keys key then fail "Draft recovery contains duplicate owners.";
      Hashtbl.add keys key ();
      if String.length draft.source>256*1024 || List.length draft.assets>Journal_capture.attachment_limit
      then fail "Draft text or attachment count exceeds its recovery limit.";
      Option.iter (fun share -> ignore (share_time share : Journal_time.t)) draft.share;
      Option.iter(fun task->if task<>"default" && not(uuid task)
        then fail "Draft task identity is invalid.")draft.task;
      List.iter(fun(asset:Wire.asset)->
        if not(media_name asset.name) || String.length asset.title>4096 || String.length asset.kind>256
        then fail "Draft attachment metadata is invalid.")draft.assets)drafts
  let snapshot t drafts = Wire.{version=1;origin=t.binding.managed_sync_origin;user=t.binding.user_id;drafts}
  let read_snapshot t =
    let path=Filename.concat(directory t)"state.json" in
    if not(exists path) then [] else
    let json=read path maximum_metadata |> Yojson.Safe.from_string in
    let wire=match Logseq_db_types.Json_codec.decode Wire.snapshot_of_yojson json with
      | Ok value->value | Error _->fail "Draft recovery metadata is invalid." in
    if wire.version<>1 then fail "Draft recovery version is unsupported.";
    if wire.origin<>t.binding.managed_sync_origin || wire.user<>t.binding.user_id
    then fail "Draft recovery account binding does not match.";
    validate wire.drafts;wire.drafts
  let entries path =
    let handle=Unix.opendir path in
    Fun.protect ~finally:(fun()->Unix.closedir handle)(fun()->
      let rec loop count names =
        match Unix.readdir handle with
        |"."|".."->loop count names
        |name->if count>=768 then fail "Draft storage exceeds its file count limit.";
          loop(count+1)(name::names)
        |exception End_of_file->names in
      loop 0 [])
  let sweep t keep =
    List.iter(fun name->
      if not(owned name) then fail "Draft storage contains an unexpected file.";
      if name<>"state.json" && not(List.mem name keep) then (
        let path=Filename.concat(directory t)name in
        ignore(regular path maximum_file);Unix.unlink path)) (entries(directory t))
  let clear t = protect(fun()->
    if exists(directory t) then (
      private_directory(parent t);private_directory(directory t);
      let names=entries(directory t) in
      List.iter(fun name->if not(owned name) then fail "Draft storage contains an unexpected file.";
        ignore(regular(Filename.concat(directory t)name)(max maximum_file maximum_metadata)))names;
      List.iter(fun name->Unix.unlink(Filename.concat(directory t)name))names;
      Unix.rmdir(directory t);sync_directory(parent t)))
  let report_cleanup_warning cause =
    Printf.eprintf "journal: draft committed; cleanup pending: %s\n%!" cause
  let retry_cleanup t on_cleanup_warning =
    match !(t.cleanup_pending) with
    |None->()
    |Some keep->
      (match protect(fun()->sweep t keep) with
      |Ok()->t.cleanup_pending:=None
      |Error cause->
        let warning="Draft saved, but cleanup is pending: " ^ cause in
        (try on_cleanup_warning warning with _->report_cleanup_warning warning))
  let save ?(on_cleanup_warning=report_cleanup_warning) t drafts = protect(fun()->
    prepare t;
    let copies=ref [] in
    let wire=List.map(fun (draft:draft)->
      let capture=draft.capture in
      let assets=List.map(fun staged->
        let name=Digest.to_hex(Digest.string(Journal_asset_import.staged_token staged)) ^ ".media" in
        copies:=(Journal_asset_import.staged_path staged,name)::!copies;
        Wire.{name;title=Journal_asset_import.staged_title staged;kind=Journal_asset_import.staged_type staged})
        (Journal_capture.pending_attachments capture) in
      let task=match Journal_capture.task_state capture with
        |Journal_model.No_status->None |Default_status->Some "default"
        |Status id->Some id |Invalid_status _->fail "Draft task status is invalid." in
      let share = Option.map (fun (id, time) ->
        Wire.{id; time=Journal_time.instant_unix_ms time; day=Journal_time.local_day time;
          minute=Journal_time.local_minute_of_day time}) (Journal_capture.shared_draft capture) in
      Wire.{graph=draft.graph;parent=draft.parent;source=Journal_capture.source capture;task;share;
        bot_page=Journal_capture.bot_page capture;
        interrupted=Journal_capture.retry_identity_locked capture || Journal_capture.phase capture=Saving;assets})drafts in
    validate wire;
    let encoded=Yojson.Safe.to_string(Wire.snapshot_to_yojson(snapshot t wire)) in
    if String.length encoded>maximum_metadata then fail "Draft metadata exceeds 2 MiB.";
    let copies=List.sort_uniq(fun (_,left) (_,right)->String.compare left right)!copies in
    let total=List.fold_left(fun total (source,name)->
      let destination=Filename.concat(directory t)name in
      let size=regular (if exists destination then destination else source) maximum_file in
      if total+size>maximum_media then fail "Draft attachments exceed 128 MiB.";total+size)0 copies in
    ignore total;
    let created=ref [] in
    let published=ref false in
    (try
      List.iter(fun(source,name)->let destination=Filename.concat(directory t)name in
        if not(exists destination) then (created:=destination::!created;copy source destination))copies;
      atomic ~committed:(fun()->published:=true)
        ~synchronize:(Option.value t.directory_sync ~default:sync_directory)
        (Filename.concat(directory t)"state.json")
        (fun channel->output_string channel encoded)
    with error->
      if !published then
        fail "Draft manifest was published, but directory synchronization failed. Its restart durability is unknown; do not submit."
      else (
        List.iter(fun path->if exists path then Unix.unlink path)!created;
        raise error));
    t.cleanup_pending:=Some(List.map snd copies);
    retry_cleanup t on_cleanup_warning)
  let fresh_uuid () =
    let channel=open_in_bin "/dev/urandom" in
    let bytes=Fun.protect ~finally:(fun()->close_in_noerr channel)(fun()->really_input_string channel 16) in
    let hex=String.concat "" (List.init 16(fun index->Printf.sprintf "%02x" (Char.code bytes.[index]))) in
    Printf.sprintf "%s-%s-4%s-8%s-%s" (String.sub hex 0 8)(String.sub hex 8 4)
      (String.sub hex 13 3)(String.sub hex 17 3)(String.sub hex 20 12)
  let staged_file ~title ~kind ~path =
    let selection=`Assoc["operation",`String(fresh_uuid());"asset",`String(fresh_uuid());
      "localMutation",`String(fresh_uuid());"metadataMutation",`String(fresh_uuid());
      "path",`String path;"title",`String title;"type",`String kind] in
    let payload=Yojson.Safe.to_string(`Assoc["action",`String "picked";"selection",selection]) in
    match Journal_asset_import.decode_event payload with
    |Ok(Picked(staged,_))->staged
    |_->fail "Draft attachment could not be recovered."

  let load t = protect(fun()->
    if not(exists(directory t)) then [] else (
      private_directory(parent t);private_directory(directory t);
      let drafts=read_snapshot t in
      let total=ref 0 in
      List.iter(fun (draft:Wire.draft)->List.iter(fun(asset:Wire.asset)->
        total:= !total+regular(Filename.concat(directory t)asset.name)maximum_file;
        if !total>maximum_media then fail "Draft attachments exceed 128 MiB.")draft.assets)drafts;
      let staged_files=ref [] in
      try List.mapi(fun index (draft:Wire.draft)->
        let capture =
          Journal_capture.initial { session_number = Int64.of_int (index + 1); source = draft.source }
          |> Result.get_ok
        in
        let capture = match draft.share with
          | None -> capture
          | Some share -> Journal_capture.with_shared_draft capture ~id:share.id ~time:(share_time share) in
        let task=match draft.task with None->Journal_model.No_status
          |Some "default"->Default_status |Some id->Status id in
        let capture=(Journal_capture.step capture (Set_task_state task)).next in
        let capture=Journal_capture.select_bot capture draft.bot_page in
        let capture=List.fold_left(fun capture(asset:Wire.asset)->
          let temporary=Filename.temp_file "journal-import-recovered-" ".tmp" in
          staged_files:=temporary::!staged_files;
          copy(Filename.concat(directory t)asset.name)temporary;
          let staged = staged_file ~title:asset.title ~kind:asset.kind ~path:temporary in
          (Journal_capture.step capture (Add_attachment staged)).next)capture draft.assets in
        let capture =
          if draft.interrupted then
            let capture = (Journal_capture.step capture Lock_for_retry).next in
            let message =
              "The previous save could not be confirmed. Check the graph before discarding this draft."
            in
            (Journal_capture.step capture (Fail message)).next
          else capture
        in
        {graph=draft.graph;parent=draft.parent;capture})drafts
      with error->List.iter(fun path->if exists path then Unix.unlink path)!staged_files;raise error))

  module Writer = struct
    type store = t
    type job = { revision : int; snapshot : unit -> draft list }
    type t =
      { pending : job option Atomic.t
      ; completed : (int * (unit, string) result) Atomic.t
      ; running : bool Atomic.t
      ; mutable revision : int
      ; mutable thread : Thread.t option
      }
    let create ?(on_complete=fun _->()) ?(on_cleanup_warning=report_cleanup_warning) store =
      let writer={pending=Atomic.make None;completed=Atomic.make(0,Ok());
        running=Atomic.make true;revision=0;thread=None} in
      let last_saved = ref None in
      let same_snapshot left right =
        List.length left=List.length right && List.for_all2(fun left right->
          left.graph=right.graph && left.parent=right.parent && left.capture==right.capture)left right in
      let rec work () =
        match Atomic.exchange writer.pending None with
        |Some job->
          let result=try
            let drafts=job.snapshot () in
            if Option.fold ~none:false ~some:(same_snapshot drafts) !last_saved then (
              retry_cleanup store on_cleanup_warning;Ok()) else
            let result=save ~on_cleanup_warning store drafts in
            (match result with Ok()->last_saved:=Some drafts|Error _->last_saved:=None);result
          with _->last_saved:=None;Error "Draft storage worker failed; restart recovery is unavailable." in
          Atomic.set writer.completed (job.revision,result);
          (try on_complete result with _->());work ()
        |None when Atomic.get writer.running->Unix.sleepf 0.005;work ()
        |None->() in
      writer.thread<-Some(Thread.create work ());writer
    let enqueue writer snapshot =
      if not(Atomic.get writer.running) then Error "Draft storage writer is closed."
      else (
        writer.revision<-writer.revision+1;
        Atomic.set writer.pending (Some{revision=writer.revision;snapshot});Ok())
    let flush writer =
      let target=writer.revision in
      let rec wait () =
        let revision,result=Atomic.get writer.completed in
        if revision>=target then result else (Unix.sleepf 0.001;wait ()) in
      wait ()
    let close writer =
      let result=flush writer in
      Atomic.set writer.running false;
      Option.iter Thread.join writer.thread;writer.thread<-None;result
  end
end

module Share_inbox = struct
  module Wire = struct
    type destination = { account : string; graph : string } [@@deriving yojson]
    type image = { name : string; title : string; kind : string } [@@deriving yojson]
    type item =
      { destination : destination; time : int64; day : int; minute : int
      ; text : string; images : image list }
    [@@deriving yojson]
  end

  type destination = Wire.destination
  type item = { id : string; time : Journal_time.t; contents : Wire.item }

  let unwrap_startup payload =
    if not (String.starts_with ~prefix:"JSH1" payload) || String.length payload < 6
    then None, payload
    else
      let length = Char.code payload.[4] + (Char.code payload.[5] lsl 8) in
      if length = 0 || length > 4096 || length > String.length payload - 6
      then None, payload
      else
        let path = String.sub payload 6 length in
        let remaining = String.sub payload (6 + length) (String.length payload - 6 - length) in
        let path =
          if not (Filename.is_relative path) && not (String.contains path '\000')
             && Filename.basename path = "ShareInbox-v1"
          then Some path else None
        in
        path, remaining

  let destination ~binding ~graph =
    let account = Digest.to_hex (Digest.string (binding.managed_sync_origin ^ "\000" ^ binding.user_id)) in
    Wire.{ account; graph }

  let publish root value =
    Draft_store.protect (fun () ->
      let path = Filename.concat root "destination.json" in
      match value with
      | None -> if Draft_store.exists path then Unix.unlink path
      | Some destination ->
        Draft_store.private_directory root;
        let json = Wire.destination_to_yojson destination |> Yojson.Safe.to_string in
        Draft_store.atomic path (fun output -> output_string output json))

  let id item = item.id
  let for_destination destination item = item.contents.destination = destination

  let valid_id name = String.length name = 36 && Draft_store.uuid name

  let read_item root id =
    let directory = Filename.concat root id in
    Draft_store.private_directory directory;
    let json = Draft_store.read (Filename.concat directory "item.json") (2 * 1024 * 1024)
      |> Yojson.Safe.from_string in
    let contents = match Wire.item_of_yojson json with
      | Ok item -> item
      | Error _ -> Draft_store.fail "Shared draft metadata is invalid." in
    let time = Draft_store.share_time { id; time=contents.time; day=contents.day; minute=contents.minute } in
    if String.length contents.text > 256 * 1024
       || List.length contents.images > Journal_capture.attachment_limit
       || (contents.text = "" && contents.images = [])
    then Draft_store.fail "Shared draft exceeds the editor limits.";
    let names = List.map (fun (image : Wire.image) -> image.name) contents.images in
    if List.length (List.sort_uniq String.compare names) <> List.length names
    then Draft_store.fail "Shared draft contains duplicate attachments.";
    let total = List.fold_left (fun total (image : Wire.image) ->
      if not (valid_id image.name) || String.length image.title > 4096
         || String.length image.kind > 16 || image.kind = ""
         || not (String.for_all (function 'a'..'z' | '0'..'9' -> true | _ -> false) image.kind)
      then Draft_store.fail "Shared attachment metadata is invalid.";
      total + Draft_store.regular (Filename.concat directory image.name) (32 * 1024 * 1024))
      0 contents.images in
    if total > 128 * 1024 * 1024 then Draft_store.fail "Shared attachments exceed 128 MiB.";
    { id; time; contents }

  let remove_consumed directory =
    Draft_store.private_directory directory;
    List.iter (fun name -> if name = "item.json" || valid_id name
      then Unix.unlink (Filename.concat directory name)) (Draft_store.entries directory);
    Unix.rmdir directory

  let pending root =
    Draft_store.protect (fun () ->
      if not (Draft_store.exists root) then [], false
      else
        let items, invalid = List.fold_left (fun (items, invalid) name ->
          if valid_id name then
            match Draft_store.protect (fun () -> read_item root name) with
            | Ok item -> item :: items, invalid
            | Error _ -> items, true
          else (
            if String.starts_with ~prefix:".done-" name
            then ignore (Draft_store.protect (fun () -> remove_consumed (Filename.concat root name)));
            items, invalid)) ([], false) (Draft_store.entries root) in
        List.sort (fun left right -> compare
          (Journal_time.instant_unix_ms left.time, left.id)
          (Journal_time.instant_unix_ms right.time, right.id)) items, invalid)

  let stage root item ~session_number =
    let paths = ref [] in
    let result = Draft_store.protect (fun () ->
      let capture = Journal_capture.initial { session_number; source=item.contents.text } |> Result.get_ok in
      let capture = List.fold_left (fun capture (image : Wire.image) ->
        let path = Filename.temp_file "journal-import-shared-" ("." ^ image.kind) in
        paths := path :: !paths;
        Draft_store.copy (Filename.concat (Filename.concat root item.id) image.name) path;
        let staged = Draft_store.staged_file ~title:image.title ~kind:image.kind ~path in
        (Journal_capture.step capture (Add_attachment staged)).next) capture item.contents.images in
      Journal_capture.with_shared_draft capture ~id:item.id ~time:item.time)
    in
    (match result with Error _ -> List.iter (fun path -> try Unix.unlink path with Unix.Unix_error _ -> ()) !paths
    | Ok _ -> ());
    result

  let acknowledge root item =
    Draft_store.protect (fun () ->
      let source = Filename.concat root item.id in
      let consumed = Filename.concat root (".done-" ^ item.id) in
      if Draft_store.exists source then Unix.rename source consumed;
      if Draft_store.exists consumed then (
        Draft_store.sync_directory root;
        ignore (Draft_store.protect (fun () -> remove_consumed consumed))))
end

module Diagnostic_log = struct
  module Error = Logseq_db_worker.Error

  type event =
    | Started
    | Backgrounded
    | Resumed
    | Startup of Journal_startup.startup_phase
    | Graph of Logseq_db_worker.graph_phase
    | Sync of Graph_service.sync_phase
    | Worker_error of Error.component * Error.code

  type entry =
    { timestamp : string
    ; level : string
    ; source : string
    ; message : string
    }
  [@@deriving yojson]

  type query = Latest | Day of string | Older of string * int

  type page =
    { days : string list
    ; day : string
    ; entries : entry list
    ; older : query option
    ; skipped : bool
    ; incomplete : bool
    }

  type result = Empty | Unavailable | Page of page

  let sync_phase_name : Graph_service.sync_phase -> string = function
    | Offline -> "Offline"
    | Connecting -> "Connecting"
    | Pulling -> "Pulling"
    | Submitting -> "Submitting"
    | Current -> "Current"
    | Paused -> "Paused"
    | Failed -> "Failed"
  ;;

  let startup_phase_name : Journal_startup.startup_phase -> string = function
    | Signed_out -> "Signed out"
    | Loading_catalog -> "Loading catalog"
    | Awaiting_selection -> "Awaiting selection"
    | Restoring_local -> "Restoring local"
    | Deleting_local -> "Deleting local copy"
    | Bootstrapping -> "Bootstrapping"
    | Awaiting_e2ee_password -> "Awaiting E2EE password"
    | Ready -> "Ready"
    | Failed -> "Failed"
  ;;

  let graph_phase_name : Logseq_db_worker.graph_phase -> string = function
    | Graph_closed -> "Closed"
    | Graph_opening -> "Opening"
    | Graph_open -> "Open"
    | Graph_closing -> "Closing"
    | Graph_failed -> "Failed"
  ;;

  let describe = function
    | Started -> "info", "Journal", "Started"
    | Backgrounded -> "info", "Journal", "Entered background"
    | Resumed -> "info", "Journal", "Returned to foreground"
    | Startup phase ->
      (if phase = Failed then "error" else "info"), "Startup", startup_phase_name phase
    | Graph phase ->
      (if phase = Graph_failed then "error" else "info"), "Graph", graph_phase_name phase
    | Sync phase ->
      (if phase = Failed then "error" else "info"), "Sync", sync_phase_name phase
    | Worker_error (component, code) ->
      "error", Error.component_string component, Error.code_string code
  ;;

  let date day =
    Printf.sprintf "%04d-%02d-%02d" (day / 10000) (day / 100 mod 100) (day mod 100)
  ;;

  let parse_filename name =
    try
      Scanf.sscanf name "%4d-%2d-%2d.jsonl%!" (fun year month day ->
        let value = year * 10000 + month * 100 + day in
        if Journal_validation.is_journal_day value && name = date value ^ ".jsonl"
        then Some value
        else None)
    with Scanf.Scan_failure _ | End_of_file | Failure _ -> None
  ;;

  let regular path =
    try
      let stat = Unix.lstat path in
      stat.st_kind = S_REG && stat.st_uid = Unix.getuid () && stat.st_nlink = 1
    with Unix.Unix_error (ENOENT, _, _) -> false
  ;;

  let prune directory today =
    Draft_store.private_directory directory;
    let today = Journal_calendar.days_from_civil today in
    let days = ref [] in
    Sys.readdir directory |> Array.iter (fun name ->
      match parse_filename name with
      | Some day when regular (Filename.concat directory name) ->
        let age = today - Journal_calendar.days_from_civil day in
        if age < 0 || age >= 7 then Unix.unlink (Filename.concat directory name)
        else days := date day :: !days
      | _ -> ());
    List.sort (Fun.flip String.compare) !days
  ;;

  let append directory previous_day instant event =
    let tm = Unix.localtime instant in
    let day = Journal_calendar.day_of_tm tm in
    if day <> !previous_day then (
      ignore (prune directory day);
      previous_day := day);
    let timestamp =
      Printf.sprintf "%sT%02d:%02d:%02d.%03d" (date day)
        tm.tm_hour tm.tm_min tm.tm_sec (int_of_float (instant *. 1000.) mod 1000)
    in
    let level, source, message = describe event in
    let line =
      entry_to_yojson { timestamp; level; source; message }
      |> Yojson.Safe.to_string
    in
    let path = Filename.concat directory (date day ^ ".jsonl") in
    let create = if regular path then [] else [Unix.O_CREAT; O_EXCL] in
    let fd = Unix.openfile path (O_RDWR :: O_APPEND :: O_CLOEXEC :: create) 0o600 in
    Fun.protect ~finally:(fun () -> Unix.close fd) (fun () ->
      let length = Unix.lseek fd 0 SEEK_END in
      let needs_separator =
        length > 0 && (
          ignore (Unix.lseek fd (-1) SEEK_END);
          let last = Bytes.create 1 in
          Unix.read fd last 0 1 = 1 && Bytes.get last 0 <> '\n')
      in
      let bytes = (if needs_separator then "\n" else "") ^ line ^ "\n" in
      let length = String.length bytes in
      if Unix.write_substring fd bytes 0 length <> length then raise (Sys_error "Short log write"))
  ;;

  let read_page path before =
    In_channel.with_open_bin path (fun channel ->
      let length = in_channel_length channel in
      let limit = max 0 (min length before) in
      let start = max 0 (limit - 16384) in
      seek_in channel start;
      let data = really_input_string channel (limit - start) in
      let rec collect stop remaining entries skipped =
        if stop = 0 || remaining = 0 then entries, start + stop, skipped
        else
          let last = if data.[stop - 1] = '\n' then stop - 1 else stop in
          match String.rindex_from_opt data (last - 1) '\n' with
          | None when start > 0 ->
            if stop = String.length data then entries, start, true
            else entries, start + stop, skipped
          | previous ->
            let first = Option.value previous ~default:(-1) + 1 in
            let line = String.sub data first (last - first) in
            let entry =
              try entry_of_yojson (Yojson.Safe.from_string line) |> Result.to_option
              with Yojson.Json_error _ -> None
            in
            match entry with
            | Some entry when String.length entry.timestamp = 23 ->
              collect first (remaining - 1) (entry :: entries) skipped
            | _ -> collect first remaining entries true
      in
      let entries, offset, skipped = collect (String.length data) 40 [] false in
      List.rev entries, offset, skipped)
  ;;

  let read directory query incomplete now =
    let today = Journal_calendar.day_of_tm (Unix.localtime now) in
    match prune directory today with
    | [] -> if incomplete then Unavailable else Empty
    | latest :: _ as days ->
      let day, before =
        match query with
        | Latest -> latest, max_int
        | Day day -> day, max_int
        | Older (day, offset) -> day, offset
      in
      if not (List.mem day days) then Empty
      else
        let path = Filename.concat directory (day ^ ".jsonl") in
        let entries, offset, skipped = read_page path before in
        let older = if offset > 0 then Some (Older (day, offset)) else None in
        Page { days; day; entries; older; skipped; incomplete }
  ;;

  type job = Write of float * event | Read of query * (result -> unit) | Stop

  type t =
    { clock : unit -> float
    ; enqueue : job -> unit
    ; thread : Thread.t
    }

  let create ~directory ~clock =
    let directory = Filename.concat directory "Diagnostics" in
    let pending = Queue.create () in
    let mutex = Mutex.create () in
    let ready = Condition.create () in
    let incomplete = Atomic.make false in
    let enqueue job =
      Mutex.protect mutex (fun () ->
        match job with
        | Write _ when Queue.length pending >= 512 -> Atomic.set incomplete true
        | _ ->
          Queue.add job pending;
          Condition.signal ready)
    in
    let take () =
      Mutex.protect mutex (fun () ->
        while Queue.is_empty pending do Condition.wait ready mutex done;
        Queue.take pending)
    in
    let previous_day = ref 0 in
    let rec work () =
      match take () with
      | Stop -> ()
      | Write (instant, event) ->
        (try append directory previous_day instant event
         with Unix.Unix_error _ | Sys_error _ | Invalid_argument _ ->
           previous_day := 0;
           Atomic.set incomplete true);
        work ()
      | Read (query, reply) ->
        let result =
          try read directory query (Atomic.get incomplete) (clock ())
          with Unix.Unix_error _ | Sys_error _ | Invalid_argument _ | End_of_file -> Unavailable
        in
        reply result;
        work ()
    in
    { clock; enqueue; thread = Thread.create work () }
  ;;

  let record t event = t.enqueue (Write (t.clock (), event))
  let load t query reply = t.enqueue (Read (query, reply))
  let close t =
    t.enqueue Stop;
    Thread.join t.thread
  ;;
end
