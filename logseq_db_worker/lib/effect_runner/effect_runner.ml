module Read = Worker_pure_read
(* Secondary warnings must preserve the operation result and finish cleanup. *)
let report_warning message =
  try output_string stderr message; flush stderr with _ -> ()
;;

module Upload = Logseq_db_worker_pure_reducer.Asset_upload
module Core = Logseq_db_worker_pure_reducer.Core
module Orphan_cleanup = Core.Orphan_cleanup
module Database = Logseq_overlay_db.Database
module Overlay = Logseq_overlay_db.Types
module Graph = Logseq_db_types.Graph_types
module Sync = Logseq_sync_pure_reducer.Core
module Transit = Transit_core.Json
module Transit_codec = Transit_native.Transit.Json

type token_owner =
  { managed_sync_origin : Uri.t
  ; user_id : string
  ; account_generation : int
  }
[@@warning "-69"]

type id_token_request =
  { challenge_id : string
  ; owner : token_owner
  ; epoch : int
  }

type token_entry =
  { owner : token_owner
  ; token : string
  ; reuse_deadline_ns : int64
  }

type token_flight =
  { request : id_token_request
  ; outcome : (string, string) result Eio.Promise.t
  ; resolve : (string, string) result Eio.Promise.u
  }

type id_token_cache =
  { wall_clock_s : unit -> float
  ; monotonic_ns : unit -> int64
  ; request : id_token_request -> unit
  ; lock : Eio.Mutex.t
  ; mutable authenticated_user : string option
  ; mutable entry : token_entry option
  ; mutable flight : token_flight option
  ; mutable next_challenge : int
  ; mutable epoch : int
  ; mutable stopped : bool
  }

let id_token_request_id request = request.challenge_id

let id_token_cache ~wall_clock_s ~monotonic_ns ~request =
  { wall_clock_s
  ; monotonic_ns
  ; request
  ; lock = Eio.Mutex.create ()
  ; authenticated_user = None
  ; entry = None
  ; flight = None
  ; next_challenge = 1
  ; epoch = 0
  ; stopped = false
  }
;;

let token_owner (account : Sync.account_scope) =
  { managed_sync_origin = account.managed_sync_origin
  ; user_id = account.user_id
  ; account_generation = account.account_generation
  }
;;

let base64url_value = function
  | 'A' .. 'Z' as character -> Some (Char.code character - Char.code 'A')
  | 'a' .. 'z' as character -> Some (Char.code character - Char.code 'a' + 26)
  | '0' .. '9' as character -> Some (Char.code character - Char.code '0' + 52)
  | '-' -> Some 62
  | '_' -> Some 63
  | _ -> None
;;

let base64url_decode value =
  let length = String.length value in
  if length = 0 || length mod 4 = 1
  then None
  else (
    let output = Buffer.create (length * 3 / 4) in
    let rec decode offset =
      if offset = length
      then Some (Buffer.contents output)
      else (
        let count = min 4 (length - offset) in
        if count = 1
        then None
        else (
          let decoded = Array.make 4 0 in
          let rec read index =
            if index = count
            then true
            else (
              match base64url_value value.[offset + index] with
              | None -> false
              | Some byte ->
                decoded.(index) <- byte;
                read (index + 1))
          in
          if not (read 0)
          then None
          else (
            Buffer.add_char
              output
              (Char.chr ((decoded.(0) lsl 2) lor (decoded.(1) lsr 4)));
            if count >= 3
            then
              Buffer.add_char
                output
                (Char.chr (((decoded.(1) land 0x0f) lsl 4) lor (decoded.(2) lsr 2)));
            if count = 4
            then
              Buffer.add_char
                output
                (Char.chr (((decoded.(2) land 0x03) lsl 6) lor decoded.(3)));
            decode (offset + count))))
    in
    decode 0)
;;

type token_claims = { exp : int64 } [@@deriving of_yojson { strict = false }]

let token_expiration token =
  if String.length token = 0 || String.length token > 1024 * 1024
  then Error "ID token response is invalid."
  else (
    match String.split_on_char '.' token with
    | [ header; payload; signature ]
      when String.length header > 0 && String.length signature > 0 ->
      (match base64url_decode payload with
       | None -> Error "ID token response is invalid."
       | Some decoded ->
         (try
            Yojson.Safe.from_string decoded
            |> Logseq_db_types.Json_codec.decode token_claims_of_yojson
            |> Result.map (fun claims -> Int64.to_float claims.exp)
            |> Result.map_error (fun _ -> "ID token response is invalid.")
          with
          | Yojson.Json_error _ -> Error "ID token response is invalid."))
    | _ -> Error "ID token response is invalid.")
;;

let cancel_token_flight cache message =
  match cache.flight with
  | None -> ()
  | Some flight ->
    cache.flight <- None;
    ignore (Eio.Promise.try_resolve flight.resolve (Error message) : bool)
;;

let clear_id_token_cache cache message =
  cache.entry <- None;
  cache.epoch <- cache.epoch + 1;
  cancel_token_flight cache message
;;

let reconcile_authenticated_user cache ~user_id =
  Eio.Mutex.use_rw ~protect:true cache.lock (fun () ->
    if cache.authenticated_user <> user_id
    then (
      cache.authenticated_user <- user_id;
      clear_id_token_cache cache "ID token request is no longer current."))
;;

let reusable_token cache owner =
  match cache.entry with
  | Some entry
    when entry.owner = owner
         && Int64.compare (cache.monotonic_ns ()) entry.reuse_deadline_ns < 0 ->
    Some entry.token
  | Some _ ->
    cache.entry <- None;
    None
  | None -> None
;;

type token_acquisition =
  | Cached_token of string
  | Await_token of (string, string) result Eio.Promise.t
  | Start_token_request of token_flight
  | Token_cache_stopped

let start_token_request cache owner =
  let outcome, resolve = Eio.Promise.create () in
  let request =
    { challenge_id = Printf.sprintf "id-token-%d" cache.next_challenge
    ; owner
    ; epoch = cache.epoch
    }
  in
  cache.next_challenge <- cache.next_challenge + 1;
  let flight = { request; outcome; resolve } in
  cache.flight <- Some flight;
  Start_token_request flight
;;

let acquire_id_token cache ~(account : Sync.account_scope) =
  let owner = token_owner account in
  let acquisition =
    Eio.Mutex.use_rw ~protect:true cache.lock (fun () ->
      if cache.stopped
      then Token_cache_stopped
      else (
        (match cache.authenticated_user with
         | Some user_id when not (String.equal user_id owner.user_id) ->
           clear_id_token_cache cache "ID token request is no longer current."
         | None | Some _ -> ());
        cache.authenticated_user <- Some owner.user_id;
        match reusable_token cache owner with
        | Some token -> Cached_token token
        | None ->
          (match cache.flight with
           | Some flight when flight.request.owner = owner -> Await_token flight.outcome
           | Some _ ->
             clear_id_token_cache cache "ID token request is no longer current.";
             start_token_request cache owner
           | None -> start_token_request cache owner)))
  in
  match acquisition with
  | Cached_token token -> Ok token
  | Await_token outcome -> Eio.Promise.await outcome
  | Token_cache_stopped -> Error "ID token cache is stopped."
  | Start_token_request flight ->
    (try cache.request flight.request with
     | _ ->
       Eio.Mutex.use_rw ~protect:true cache.lock (fun () ->
         match cache.flight with
         | Some current when current.request = flight.request ->
           cache.flight <- None;
           ignore
             (Eio.Promise.try_resolve current.resolve (Error "ID token is unavailable.")
              : bool)
         | None | Some _ -> ()));
    Eio.Promise.await flight.outcome
;;

let provide_id_token cache request token =
  Eio.Mutex.use_rw ~protect:true cache.lock (fun () ->
    match cache.flight with
    | Some flight
      when flight.request = request && request.epoch = cache.epoch && not cache.stopped ->
      cache.flight <- None;
      let result =
        Result.bind (token_expiration token) (fun expiration ->
          let now = cache.wall_clock_s () in
          if Float.compare expiration now <= 0
          then Error "ID token response is expired."
          else (
            let reuse_seconds = min 86_400. (expiration -. now -. 3_600.) in
            if Float.compare reuse_seconds 0. > 0
            then (
              let duration_ns = Int64.of_float (reuse_seconds *. 1_000_000_000.) in
              cache.entry
              <- Some
                   { owner = request.owner
                   ; token
                   ; reuse_deadline_ns = Int64.add (cache.monotonic_ns ()) duration_ns
                   });
            Ok token))
      in
      ignore (Eio.Promise.try_resolve flight.resolve result : bool)
    | None | Some _ -> ())
;;

let reject_id_token cache request _message =
  Eio.Mutex.use_rw ~protect:true cache.lock (fun () ->
    match cache.flight with
    | Some flight when flight.request = request ->
      cache.flight <- None;
      ignore
        (Eio.Promise.try_resolve flight.resolve (Error "ID token is unavailable.") : bool)
    | None | Some _ -> ())
;;

let invalidate_id_token cache ~(account : Sync.account_scope) ~token =
  let owner = token_owner account in
  Eio.Mutex.use_rw ~protect:true cache.lock (fun () ->
    match cache.entry with
    | Some entry when entry.owner = owner && String.equal entry.token token ->
      cache.entry <- None
    | None | Some _ -> ())
;;

let shutdown_id_token_cache cache =
  Eio.Mutex.use_rw ~protect:true cache.lock (fun () ->
    if not cache.stopped
    then (
      cache.stopped <- true;
      cache.authenticated_user <- None;
      clear_id_token_cache cache "ID token cache is stopped."))
;;

module Authorized_graphs = Set.Make (String)

type runtime =
  { fork : sw:Eio.Switch.t -> (unit -> unit) -> unit
  ; sleep : float -> unit
  }

type sync_runner =
  { submit : Sync.runner_effect -> unit
  ; shutdown : unit -> unit
  ; retire_account : account:Sync.account_scope -> (unit,string)result
  }

type dependencies =
  { runtime : runtime
  ; config : Logseq_db_worker_contract.Config.t
  ; overlay : Database.dependencies
  ; sync_runner : sync_runner
  ; publish : Core.output -> unit
  }

type dependency_error = Invalid_dependency of string
type create_error = Invalid_create of string

type waiter =
  { read : Read.packed_query
  ; resolve : Read.answer Eio.Promise.u
  }

type asset_waiter =
  { request : Sync.asset_request
  ; resolve : Sync.asset_output Eio.Promise.u
  ; mutable delivered : Sync.asset_output option
  ; mutable accepted : bool
  ; mutable reclaimed : bool
  ; mutable diagnostic : Logseq_db_types.Failure_diagnostic.t option
  }

type notice_diagnostic_key = Upload_notice of Graph.Uuid.t | Download_notice of Graph.Uuid.t

type notice_diagnostic =
  { scope : Sync.graph_scope
  ; key : notice_diagnostic_key
  ; detail : Logseq_db_types.Failure_diagnostic.t
  ; ticket_id : int
  }

type protected_waiter =
  { protected_request : Sync.protected_request
  ; protected_resolve : Sync.protected_output Eio.Promise.u
  }

type change_window =
  { encoded_bytes : int
  ; id : string
  ; predecessor : string
  ; successor : string
  ; block_uuids : Graph.block_uuid list
  ; page_uuids : Graph.page_uuid list
  ; structure_interests : Worker_pure_data.structure_interest list
  }

type database_session =
  { graph_scope : Sync.graph_scope
  ; database : Database.t
  ; subscription : Database.subscription
  ; mutable generation : string
  ; mutable next_window : int
  ; mutable acknowledged_through : string
  ; mutable windows : change_window Rrbvec.t
  ; mutable changefeed : Core.Changefeed_owner.t
  }

type observation_result = (int64 * Worker_pure_read.answer, string) result

type observation_slot =
  { registration : int64
  ; logical_id : Graph.Uuid.t
  ; observation_scope : Sync.graph_scope
  ; database_id : string
  ; read : Worker_pure_read.packed_query
  ; current : unit -> bool
  ; notify : epoch:int64 -> unit
  ; initial : observation_result Eio.Promise.t
  ; initial_resolve : observation_result Eio.Promise.u
  ; mutable subscription : Database.subscription option
  ; mutable closing : bool
  ; mutable work : int
  ; mutable idle : unit Eio.Promise.t * unit Eio.Promise.u
  }

type asset_cleanup_job=
  {cleanup_id:int64;cleanup_scope:Sync.graph_scope;finished:unit Eio.Promise.t;
   mutable children:asset_cleanup_job Rrbvec.t}
type asset_cleanup_snapshot={snapshot_scope:Sync.graph_scope;snapshot_jobs:asset_cleanup_job Rrbvec.t}
type writer_job={writer_operation:Core.Writer_fence.operation;writer_scope:Sync.graph_scope;
  writer_finished:unit Eio.Promise.t;writer_resolve:unit Eio.Promise.u}
module Cleanup_ids=Set.Make(Int64)

type host_copy={mutable copy_handoff:Graph.Uuid.t;copy_registration:int64;copy_owner:Sync.account_scope;
  copy_graph:Graph.Uuid.t;copy_retirement:Sync.retirement_id;
  copy_preparation:Database.prepared_mirror_deletion;copy_generation:Overlay.mirror_generation;
  mutable copy_bound:Sync.mirror_deletion option}

type t =
  { sw : Eio.Switch.t
  ; dependencies : dependencies
  ; post : Core.event -> unit
  ; upload_operations : (Upload.ticket, unit Eio.Promise.u) Hashtbl.t
  ; protected_waiters : (string, protected_waiter) Hashtbl.t
  ; asset_waiters : (string, asset_waiter) Hashtbl.t
  ; mutable notice_diagnostics : notice_diagnostic list
  ; asset_operations : (Logseq_sync_pure_reducer.Asset_transfer.ticket, string) Hashtbl.t
  ; mutable next_asset_operation : int64
  ; upload_staging_lock : Eio.Mutex.t
  ; mutable staging_reconciled : Sync.graph_scope list
  ; local_imports : (Sync.graph_scope * Graph.Uuid.t * string, Graph.Uuid.t) Hashtbl.t
  ; recovery_current : Core.upload_recovery_ticket -> bool
  ; upload_current : Upload.ticket -> bool
  ; asset_current : Logseq_sync_pure_reducer.Asset_transfer.ticket -> bool
  ; observation_slots : (int64 * Graph.Uuid.t, observation_slot) Hashtbl.t
  ; mutable observation_registry : Core.Observation_registry.t
  ; mutable orphan_cleanup : Core.Orphan_cleanup.t
  ; mutable orphan_cleanup_running : bool
  ; mutable next_asset_cleanup : int64
  ; mutable next_asset_barrier : int64
  ; asset_cleanup_jobs : (int64,asset_cleanup_job) Hashtbl.t
  ; asset_cleanup_barriers : (int64,unit Eio.Promise.u) Hashtbl.t
  ; sync_io_waiters : (int64,Sync.effect_scope * (unit,string)result Eio.Promise.u)Hashtbl.t
  ; cancelled_asset_jobs : (Logseq_sync_pure_reducer.Asset_transfer.ticket,asset_cleanup_job)Hashtbl.t
  ; asset_result_sources : ((Sync.graph_scope*string),Logseq_sync_pure_reducer.Asset_transfer.ticket)Hashtbl.t
  ; asset_cleanup_stopped : unit Eio.Promise.t * unit Eio.Promise.u
  ; resource_cleanup_owners : ((Sync.graph_scope * string),asset_cleanup_job) Hashtbl.t
  ; resource_release_waiters : ((Sync.graph_scope * string),unit Eio.Promise.u list) Hashtbl.t
  ; mutable writer_fence : Core.Writer_fence.t
  ; writer_jobs : (int64,writer_job)Hashtbl.t
  ; resource_scopes : (Sync.graph_scope,unit)Hashtbl.t
  ; failed_database_closes : (string,Core.effect_error)Hashtbl.t
  ; durable_slots : Eio.Semaphore.t
  ; databases : (string, database_session) Hashtbl.t
  ; inspections : (string, Database.mirror_inspection) Hashtbl.t
  ; waiters : (int64, waiter) Hashtbl.t
  ; waiter_lock : Eio.Mutex.t
  ; attachments : (Sync.graph_scope, string) Hashtbl.t
  ; session_snapshots : (Sync.graph_scope, Sync.snapshot) Hashtbl.t
  ; mutable attached : (string * Sync.graph_scope) option
  ; mutable next_database_id : int64
  ; mutable stopped : bool
  ; mutable latest_snapshot : Sync.snapshot option
  ; mutable authorized_graphs : Authorized_graphs.t
  ; mutable host_copy : host_copy option
  ; mutable deletion_owner : Sync.mirror_deletion option
  }

let runtime ~fork ~sleep = Ok { fork; sleep }
let sync_runner ~submit ~shutdown ~retire_account () = { submit; shutdown;retire_account }

let dependencies ~runtime ~config ~overlay ~sync_runner ~publish =
  Ok { runtime; config; overlay; sync_runner; publish }
;;

let create ~sw dependencies ~post ~recovery_current ~upload_current ~asset_current =
  let orphan_cleanup =
    match Orphan_cleanup.initial () with
    | Ok state -> state
    | Error _ -> .
  in
  Ok
    { sw
    ; dependencies
    ; post
    ; asset_current
    ; upload_current
    ; recovery_current
    ; upload_operations = Hashtbl.create 32
    ; protected_waiters = Hashtbl.create 32
    ; asset_waiters = Hashtbl.create 32
    ; notice_diagnostics = []
    ; asset_operations = Hashtbl.create 8
    ; next_asset_operation = 0L
    ; upload_staging_lock = Eio.Mutex.create ()
    ; staging_reconciled = []
    ; local_imports = Hashtbl.create 32
    ; observation_slots = Hashtbl.create 32
    ; observation_registry = Core.Observation_registry.empty
    ; orphan_cleanup
    ; orphan_cleanup_running = false
    ; next_asset_cleanup = 0L
    ; next_asset_barrier = 0L
    ; asset_cleanup_jobs = Hashtbl.create 16
    ; asset_cleanup_barriers = Hashtbl.create 16
    ; sync_io_waiters = Hashtbl.create 4
    ; cancelled_asset_jobs = Hashtbl.create 16
    ; asset_result_sources = Hashtbl.create 16
    ; asset_cleanup_stopped = Eio.Promise.create ()
    ; resource_cleanup_owners = Hashtbl.create 16
    ; resource_release_waiters = Hashtbl.create 16
    ; writer_fence = (match Core.Writer_fence.initial () with Ok state -> state | Error _ -> .)
    ; writer_jobs = Hashtbl.create 32
    ; resource_scopes = Hashtbl.create 16
    ; failed_database_closes = Hashtbl.create 4
    ; durable_slots = Eio.Semaphore.make 8
    ; databases = Hashtbl.create 4
    ; inspections = Hashtbl.create 4
    ; waiters = Hashtbl.create 32
    ; waiter_lock = Eio.Mutex.create ()
    ; attachments = Hashtbl.create 3
    ; session_snapshots = Hashtbl.create 3
    ; attached = None
    ; next_database_id = 0L
    ; stopped = false
    ; latest_snapshot = None
    ; authorized_graphs = Authorized_graphs.empty
    ; host_copy = None
    ; deletion_owner = None
    }
;;

let with_upload_store t action =
  let root = t.dependencies.config.application_support_directory in
  let path = Filename.concat root "asset-upload-intents.sqlite" in
  try
    let fd = Unix.openfile path [ Unix.O_RDWR; Unix.O_CREAT ] 0o600 in
    Unix.close fd;
    let db = Sqlite3.db_open path in
    Fun.protect
      ~finally:(fun () -> (if not (Sqlite3.db_close db) then report_warning "journal: phase=cleanup operation=closeSqlite scope=temporaryStorageHandle code=closePending recovery=reopen\n" ))
      (fun () ->
         Unix.chmod path 0o600;
         Result.bind
           (Logseq_db_storage.Asset_upload_store.initialize_database db)
           (fun () -> action db))
    |> Result.map (fun value ->
      let fd = Unix.openfile root [ Unix.O_RDONLY ] 0 in
      Fun.protect ~finally:(fun () -> Unix.close fd) (fun () -> Unix.fsync fd);
      value)
  with
  | exn -> Error (Printexc.to_string exn)
;;

let asset_request t ~scope action =
  Hashtbl.replace t.resource_scopes scope ();
  let operation = "worker-asset:" ^ Int64.to_string t.next_asset_operation in
  t.next_asset_operation <- Int64.succ t.next_asset_operation;
  { Sync.scope; operation; action }
;;

let post_asset_request t request = t.post (Core.Sync_event (Sync.Asset_requested request))

let send_asset t ~scope action =
  Eio.Cancel.protect (fun () -> post_asset_request t (asset_request t ~scope action))
;;

let reclaim_asset_output t (output : Sync.asset_output) =
  let action =
    match output.result with
    | Ok (Sync.Asset_staged { file; _ }) -> Some (Sync.Release_staged_file file)
    | Ok (Sync.Asset_deletion_prepared deletion) -> Some (Sync.Cancel_graph_asset_deletion deletion)
    | Ok
        ( Asset_retained (Some (handle, _))
        | Asset_cached (Some handle)
        | Asset_downloaded handle ) -> Some (Sync.Release_asset_file handle)
    | Ok _ | Error _ -> None
  in
  Option.iter (send_asset t ~scope:output.request.scope) action
;;

let reclaim_waiter t waiter =
  if (not waiter.accepted) && not waiter.reclaimed
  then (
    waiter.reclaimed <- true;
    Option.iter (reclaim_asset_output t) waiter.delivered)
;;

let current_graph_scope t (scope : Sync.graph_scope) =
  match t.latest_snapshot with
  | Some snapshot -> not t.stopped
      && snapshot.startup.account_generation = scope.account.account_generation
      && (if snapshot.resident_graphs=[] then
        snapshot.startup.graph_generation=scope.graph_generation && snapshot.selected_graph=Some scope.graph_id
        else List.mem scope.graph_id snapshot.resident_graphs
          && (match Hashtbl.find_opt t.session_snapshots scope with
              | Some own -> own.selected_graph=Some scope.graph_id && own.startup.graph_generation=scope.graph_generation
              | None -> Hashtbl.mem t.attachments scope))
  | None -> false
;;

let publish_scoped_asset_detail t scope detail =
  if current_graph_scope t scope then (
    let module D = Logseq_db_types.Failure_diagnostic in
    try t.dependencies.publish (Core.Diagnostic (D.signal_prefix ^ D.encode detail)) with _ -> ())
;;

let asset_call ?(started = fun _ -> ()) ?on_diagnostic t ~scope action =
  let request = asset_request t ~scope action in
  let promise, resolve = Eio.Promise.create () in
  let waiter =
    { request; resolve; delivered = None; accepted = false; reclaimed = false; diagnostic = None }
  in
  Hashtbl.add t.asset_waiters request.operation waiter;
  Fun.protect
    ~finally:(fun () ->
      Hashtbl.remove t.asset_waiters request.operation;
      if not waiter.accepted
      then (
        reclaim_waiter t waiter;
        send_asset t ~scope (Sync.Cancel_asset_operation request.operation)))
    (fun () ->
       started request.operation;
       post_asset_request t request;
       let output = Eio.Promise.await promise in
       waiter.accepted <- true;
       (match output.Sync.result, waiter.diagnostic with
        | Error Sync.Asset_cancelled, _ | Ok _, _ | _, None -> ()
        | Error _, Some detail ->
          (try (Option.value on_diagnostic ~default:(publish_scoped_asset_detail t scope)) detail with _ -> ()));
       waiter.diagnostic <- None;
       output.Sync.result)
;;

let protected_call t action =
  let key =
    match action with
    | Sync.Encrypt_values (key, _) | Decrypt_value (key, _) -> key
  in
  let operation = "worker-protected:" ^ Int64.to_string t.next_asset_operation in
  t.next_asset_operation <- Int64.succ t.next_asset_operation;
  let request =
    { Sync.protected_operation = operation
    ; protected_scope = Sync.graph_key_handle_scope key
    ; protected_action = action
    }
  in
  let promise, resolve = Eio.Promise.create () in
  Hashtbl.add
    t.protected_waiters
    operation
    { protected_request = request; protected_resolve = resolve };
  Fun.protect
    ~finally:(fun () -> Hashtbl.remove t.protected_waiters operation)
    (fun () ->
       t.post (Core.Sync_event (Sync.Protected_requested request));
       (Eio.Promise.await promise).Sync.protected_result)
;;

let encrypt_protected_values t key plaintexts =
  match protected_call t (Sync.Encrypt_values (key, plaintexts)) with
  | Ok (Sync.Encrypted_values values) -> Ok values
  | Ok _ -> Error "Unexpected protected encryption completion"
  | Error (Sync.Effect_failed message | Crypto_failed (_, message)) -> Error message
;;

let decrypt_protected_value t key source =
  match protected_call t (Sync.Decrypt_value (key, source)) with
  | Ok (Sync.Decrypted_value value) -> Ok value
  | Ok _ -> Error "Unexpected protected decryption completion"
  | Error (Sync.Effect_failed message | Crypto_failed (_, message)) -> Error message
;;

let asset_failure_message = function
  | Sync.Asset_with_cause (_, detail) -> Logseq_db_types.Failure_diagnostic.message detail
  | Sync.Asset_invalid_content source ->
    let module D = Logseq_db_types.Failure_diagnostic in
    Option.value (D.decode source)
      ~default:(D.of_source ~operation:"assetPreview" ~reason:"invalidContent" source)
    |> D.message
  | Asset_network -> "Asset network request failed"
  | Asset_not_found | Asset_missing_source -> "Asset source is unavailable"
  | Asset_checksum_mismatch -> "Asset checksum mismatch"
  | Asset_authentication -> "Asset authentication failed"
  | Asset_locked -> "Asset encryption key is unavailable"
  | Asset_storage_full -> "Asset storage is full"
  | Asset_size_rejected -> "Asset size exceeds the limit"
  | Asset_revoked_access -> "Asset access was revoked"
  | Asset_cancelled -> "Asset operation was cancelled"
;;

let asset_unit ?(on_failure = fun _ -> ()) ?on_diagnostic t ~scope action =
  let detail = ref None in
  match asset_call ~on_diagnostic:(fun value -> detail := Some value) t ~scope action with
  | Ok Sync.Asset_unit -> Ok ()
  | Error failure ->
    (try match !detail with
      | Some detail -> (Option.value on_diagnostic ~default:(publish_scoped_asset_detail t scope)) detail
      | None -> on_failure failure with _ -> ());
    Error (asset_failure_message failure)
  | Ok _ ->
    (try on_failure (Sync.Asset_invalid_content "Unexpected asset completion") with _ -> ());
    Error "Unexpected asset completion"
;;

let step_writer_fence t event =
  let transition = Core.Writer_fence.step t.writer_fence event in
  t.writer_fence <- transition.next;
  transition.effects
;;

let reserve_writer ?(cleanup=false) t scope =
  if t.stopped then Error "The Worker stopped before graph operation admission." else
  let module Fence = Core.Writer_fence in
  let admission = if cleanup then Fence.Cleanup else Fence.Data in
  let outcome =
    match step_writer_fence t (Fence.Admit (admission, scope)) with
    | [ Fence.Admission_result outcome ] -> outcome
    | _ -> assert false
  in
  Result.map_error(function Core.Writer_fence.Fenced->"The graph incarnation is quiescing."
    |Full->"Graph operation capacity is full.")outcome
  |> Result.map(fun writer_operation->
    let writer_finished,writer_resolve=Eio.Promise.create() in
    let job={writer_operation;writer_scope=scope;writer_finished;writer_resolve} in
    Hashtbl.replace t.resource_scopes scope ();
    Hashtbl.add t.writer_jobs(Core.Writer_fence.operation_id writer_operation)job;job)
;;
let finish_writer t job =
  ignore (step_writer_fence t (Core.Writer_fence.Finish job.writer_operation)
    : Core.Writer_fence.output_instruction list);
  Hashtbl.remove t.writer_jobs(Core.Writer_fence.operation_id job.writer_operation);
  ignore(Eio.Promise.try_resolve job.writer_resolve():bool)
;;
let with_writer t scope action =
  Result.bind(reserve_writer t scope)(fun job->
    Fun.protect ~finally:(fun()->finish_writer t job) action)
;;

let with_staging_lock t action =
  Eio.Mutex.lock t.upload_staging_lock;
  Fun.protect
    ~finally:(fun () -> Eio.Mutex.unlock t.upload_staging_lock)
    (fun () ->
       match action () with
       | result ->
         if Result.is_error result then t.staging_reconciled <- [];
         result
       | exception error ->
         t.staging_reconciled <- [];
         raise error)
;;

let local_retirement_account_directory t (account : Sync.account_scope) =
  let identity = Digest.to_hex (Digest.string
    (Uri.to_string account.managed_sync_origin ^ "\000" ^ account.user_id)) in
  Filename.concat t.dependencies.config.application_support_directory
    (Filename.concat "logseq-db-worker/local-copy-retirements" identity)
;;

let account_input_namespaces t (account : Sync.account_scope) =
  let graph_directories path graphs =
    let directory = try Ok (Some (Unix.opendir path)) with
      | Unix.Unix_error (Unix.ENOENT,_,_) -> Ok None
      | error -> Error (Printexc.to_string error) in
    Result.bind directory (function None -> Ok graphs | Some directory ->
      Fun.protect ~finally:(fun () -> Unix.closedir directory) (fun () ->
        let rec collect graphs =
          match Unix.readdir directory with
          | entry ->
            (match Graph.Uuid.of_string entry with
             | Error _ -> collect graphs
             | Ok graph ->
               let stat = Unix.lstat (Filename.concat path entry) in
               if stat.st_kind=Unix.S_DIR
               then collect (Authorized_graphs.add (Graph.Uuid.to_string graph) graphs)
               else collect graphs)
          | exception End_of_file -> Ok graphs in
        try collect graphs with error -> Error (Printexc.to_string error))) in
  let mirrors = Filename.concat t.dependencies.config.application_support_directory
    "logseq-db-worker/synced-graphs" in
  let (let*) = Result.bind in
  let* graphs = graph_directories mirrors Authorized_graphs.empty in
  (* A committed mirror rename can precede source-input cleanup. Its existing
     retirement directory still supplies the graph identity, including Unknown. *)
  let* graphs = graph_directories (Filename.concat mirrors ".mirror-deletions") graphs in
  let* graphs = graph_directories (local_retirement_account_directory t account) graphs in
  Ok (Authorized_graphs.to_seq graphs |> Rrbvec.of_seq |> Rrbvec.map (fun graph ->
    Logseq_db_worker_contract.Worker_pure_mutation.namespace_for_owner
      ~origin:account.managed_sync_origin ~user:account.user_id
      ~graph:(Graph.Uuid.of_string graph |> Result.get_ok)))
;;

let cleanup_account_uploads ?(wait=true) t (account : Sync.account_scope) =
  let cleanup () = Result.bind (account_input_namespaces t account) (fun input_namespaces ->
    with_upload_store t (fun db -> Logseq_db_storage.Asset_upload_store.delete_account db
      ~origin:(Uri.to_string account.managed_sync_origin) ~account:account.user_id ~input_namespaces:(Rrbvec.to_seq input_namespaces))) in
  if wait then with_staging_lock t cleanup
  else if Eio.Mutex.try_lock t.upload_staging_lock then
    Fun.protect ~finally:(fun () -> Eio.Mutex.unlock t.upload_staging_lock) cleanup
  else Error "Account attachment preparation has not settled."
;;

let reconcile_staging t (scope : Sync.graph_scope) ~current =
  if (not (current ())) || t.stopped
  then Error "Stale staging recovery"
  else if List.mem scope t.staging_reconciled
  then Ok ()
  else (
    Hashtbl.filter_map_inplace (fun (owner,_,_) operation -> if owner=scope then None else Some operation) t.local_imports;
    let keep =
      with_upload_store t (fun db ->
        let rec read after reversed =
          if (not (current ())) || t.stopped
          then Error "Stale staging recovery"
          else
            Result.bind
              (Logseq_db_storage.Asset_upload_store.list
                 db
                 ~origin:(Uri.to_string scope.account.managed_sync_origin)
                 ~account:scope.account.user_id
                 ~graph:scope.graph_id
                 ~after
                 ~limit:128)
              (fun intents ->
                 let reversed =
                   List.fold_left
                     (fun files intent ->
                        let module I = Logseq_db_types.Asset_upload_intent in
                        if intent.I.phase <> I.Cancelled then
                          Hashtbl.replace t.local_imports
                            (scope, intent.asset, intent.version.checksum) intent.operation_id;
                        intent.staged_file :: files)
                     reversed
                     intents
                 in
                 match List.rev intents with
                 | [] -> Ok (List.rev reversed)
                 | last :: _ when List.length intents = 128 ->
                   read
                     (Some last.Logseq_db_types.Asset_upload_intent.operation_id)
                     reversed
                 | _ -> Ok (List.rev reversed))
        in
        read None [])
    in
    Result.bind keep (fun keep ->
      if (not (current ())) || t.stopped
      then Error "Stale staging recovery"
      else (
        match asset_call t ~scope (Sync.Prune_asset_staging keep) with
        | Ok (Sync.Asset_pruned _) ->
          if current ()
          then (
            t.staging_reconciled <- scope :: t.staging_reconciled;
            Ok ())
          else Error "Stale staging recovery"
        | Error failure -> Error (asset_failure_message failure)
        | Ok _ -> Error "Unexpected staging recovery completion")))
;;

let save_upload t intent expected =
  with_upload_store t (fun db ->
    Logseq_db_storage.Asset_upload_store.save db ~expected intent)
  |> Result.map_error (fun message -> Upload.Persistence_failed message)
;;

let worker_error ~code message =
  Logseq_db_worker_contract.Error.create ~code ~message ~details:[] |> Result.get_ok
;;

let diagnostic_error
      ?(code = Logseq_db_worker_contract.Error.Storage_busy)
      ~operation
      ~reason
      ?source
      ()
  =
  let module E = Logseq_db_worker_contract.Error in
  let module D = Logseq_db_types.Failure_diagnostic in
  let diagnostic =
    match source with
    | None -> D.create ~operation ~reason ()
    | Some source -> D.of_source ~operation ~reason source
  in
  let message = D.message diagnostic in
  let origin =
    E.create_cause
      ~component:E.Managed_sync
      ~operation:(D.operation diagnostic)
      ~code:(Some (D.reason diagnostic))
      ~message
    |> Result.get_ok
  in
  E.create_with_origin
    ~code
    ~message
    ~details:[ E.{ name = D.detail_name; value = Detail_string (D.encode diagnostic) } ]
    ~origin
  |> Result.get_ok
;;

let crypto_result_reason = function
  | Overlay.Crypto_result_missing_item _ -> "missing cryptographic item"
  | Crypto_result_extra_item _ -> "extra cryptographic item"
  | Crypto_result_duplicate_item _ -> "duplicate cryptographic item"
  | Crypto_result_reordered -> "reordered cryptographic items"
  | Crypto_result_stale -> "stale cryptographic result"
  | Crypto_result_limit_exceeded -> "cryptographic result limit exceeded"
;;

let outbox_transition_error error =
  let reason, source =
    match error with
    | Overlay.Outbox_database_closed | Outbox_commit_database_closed ->
      "databaseClosed", None
    | Outbox_sync_token_conflict | Outbox_commit_token_conflict -> "tokenConflict", None
    | Outbox_transition_invalid s -> "transitionInvalid", Some s
    | Outbox_dependency_ineligible _ -> "missingPrecondition", None
    | Outbox_delete_requires_singleton -> "unsupportedFootprint", None
    | Outbox_limit_exceeded -> "limitExceeded", None
    | Outbox_crypto_required -> "cryptoRequired", None
    | Outbox_crypto_unexpected -> "cryptoUnexpected", None
    | Outbox_crypto_error e -> "cryptoInvalid", Some (crypto_result_reason e)
    | Outbox_preparation_consumed -> "preparationConsumed", None
    | Outbox_commit_generation_invalidated -> "generationInvalidated", None
    | Outbox_commit_busy -> "busy", None
    | Outbox_commit_persistence_failed s -> "persistenceFailed", Some s
    | Outbox_commit_integrity_failure s -> "integrityFailed", Some s
  in
  diagnostic_error ~operation:"applyOutbox" ~reason ?source ()
;;

let mirror_error error =
  let reason, source =
    match error with
    | Overlay.Invalid_application_support_directory -> "invalidPath", None
    | Mirror_location_unavailable s -> "resourceFailed", Some s
    | Mirror_inspection_failed s -> "inspectionFailed", Some s
  in
  diagnostic_error ~operation:"inspectMirror" ~reason ?source ()
;;

let snapshot_activation_error error =
  let reason, source =
    match error with
    | Overlay.Invalid_snapshot_path -> "invalidPath", None
    | Invalid_expected_rows -> "invalidExpectedRows", None
    | Snapshot_input_too_large -> "inputTooLarge", None
    | Mirror_exists -> "mirrorExists", None
    | Stale_snapshot_inspection -> "staleInspection", None
    | Snapshot_state_error state ->
      let source = match state with
        | Overlay.Snapshot_root_unavailable -> "snapshot root directory is unavailable"
        | Snapshot_next_after_persist_or_commit -> "snapshot next batch requested after persist or commit"
        | Snapshot_crypto_batch_pending -> "snapshot crypto batch is pending"
        | Snapshot_supply_after_persist_or_commit -> "snapshot supply requested after persist or commit"
        | Snapshot_persist_awaiting_crypto -> "snapshot persist requested while awaiting crypto"
        | Snapshot_checkpoint_invalid `Schema_negative -> "sync schema version must be non-negative"
        | Snapshot_checkpoint_invalid `Checksum_invalid -> "sync checksum must be 16 lowercase hexadecimal characters"
        | Snapshot_checkpoint_invalid `Unknown -> "snapshot checkpoint is invalid" in
      "stateError", Some source
    | Snapshot_crypto_result_error e -> "cryptoInvalid", Some (crypto_result_reason e)
    | Snapshot_crypto_error s -> "cryptoInvalid", Some s
    | Snapshot_parse_error s -> "parseFailed", Some s
    | Snapshot_limit_exceeded -> "limitExceeded", None
    | Snapshot_preparation_canceled -> "cancelled", None
    | Snapshot_commit_stale -> "staleCommit", None
    | Snapshot_commit_consumed -> "commitConsumed", None
    | Snapshot_commit_persistence_failed s -> "persistenceFailed", Some s
  in
  diagnostic_error ~operation:"activateSnapshot" ~reason ?source ()
;;

let open_error error =
  let reason, source =
    match error with
    | Overlay.Mirror_absent -> "mirrorAbsent", None
    | Invalid_graph_name -> "invalidRequest", None
    | Ownership_conflict -> "ownershipConflict", None
    | Attachment_stale -> "attachmentStale", None
    | Restore_failed s -> "restoreFailed", Some s
    | Corrupt_authoritative_store s -> "corruptStore", Some s
    | Corrupt_outbox s -> "corruptOutbox", Some s
    | Corrupt_mutation_receipt s -> "corruptReceipt", Some s
    | Open_resource_failed s -> "resourceFailed", Some s
  in
  diagnostic_error ~operation:"attachGraph" ~reason ?source ()
;;

let listen_error error =
  let reason, source =
    match error with
    | Overlay.Listen_database_closed -> "databaseClosed", None
    | Subscription_inactive | Subscription_already_active -> "stateError", None
    | Listen_capacity_unavailable -> "capacityUnavailable", None
    | Listen_fatal_state s -> "fatalState", Some s
  in
  diagnostic_error ~operation:"attachGraph" ~reason ?source ()
;;

let sync_read_error = function
  | Overlay.Sync_database_closed ->
    diagnostic_error ~operation:"inspectSync" ~reason:"databaseClosed" ()
  | Sync_fatal_state source ->
    diagnostic_error ~operation:"inspectSync" ~reason:"fatalState" ~source ()
;;

let close_error = function
  | Overlay.Close_failed source ->
    diagnostic_error ~operation:"closeDatabase" ~reason:"closeFailed" ~source ()
  | Fatal_close source ->
    diagnostic_error ~operation:"closeDatabase" ~reason:"fatalState" ~source ()
;;

let local_commit_error error =
  let code, reason, source =
    match error with
    | Overlay.Local_commit_busy ->
      Logseq_db_worker_contract.Error.Storage_busy, "busy", None
    | Local_commit_persistence_failed s -> Storage_busy, "persistenceFailed", Some s
    | Local_commit_fatal_state s -> Storage_busy, "fatalState", Some s
    | Local_database_closed -> Conflict, "databaseClosed", None
    | Invalid_local_mutation s -> Conflict, "invalidMutation", Some s
    | Mutation_identity_conflict -> Conflict, "identityConflict", None
    | Missing_precondition _ -> Conflict, "missingPrecondition", None
    | Target_precondition_conflict -> Conflict, "preconditionConflict", None
    | Planner_limit_exceeded -> Conflict, "limitExceeded", None
    | Delete_unsupported_for_footprint -> Conflict, "unsupportedFootprint", None
  in
  diagnostic_error ~code ~operation:"commitLocal" ~reason ?source ()
;;

let effect_error message =
  let module D = Logseq_db_types.Failure_diagnostic in
  let module E = Logseq_db_worker_contract.Error in
  match D.decode message with
  | None -> worker_error ~code:E.Storage_busy message
  | Some detail ->
    diagnostic_error ~code:E.Storage_busy ~operation:(D.operation detail)
      ~reason:(D.reason detail) ~source:(D.encode detail) ()
;;


let task_status_to_protocol = function
  | Overlay.Status_uuid uuid -> uuid
  | Legacy_status_ident _ -> invalid_arg "legacy intent escaped durable replay"
;;

let task_status_of_protocol uuid = Overlay.Status_uuid uuid

let block_record ?(tag_titles = []) (value : Overlay.block_record)
  : Worker_pure_data.block_record
  =
  { block = value.block
  ; task_status = Option.map task_status_to_protocol value.task_status
  ; rendered_page_title = value.rendered_page_title
  ; tag_titles
  }
;;

let revision_scope_to_protocol = function
  | Overlay.Children_revision parent -> Worker_pure_data.V2_children_revision parent
;;

let structure_interest_to_data = function
  | Overlay.Children_interest parent -> Worker_pure_data.V2_children_interest parent
  | Page_tree_interest page -> Worker_pure_data.V2_page_tree_interest page
  | Journal_index_interest -> Worker_pure_data.V2_journal_index_interest
;;

let resync_reason = function
  | Overlay.Change_limit_exceeded -> "changeLimitExceeded"
  | Dispatcher_retention_exceeded -> "dispatcherRetentionExceeded"
  | Generation_changed -> "generationChanged"
  | Publication_recovered -> "publicationRecovered"
;;

let publish_projection_change t session = function
  | Overlay.Exact
      { generation
      ; before_revision
      ; after_revision
      ; block_uuids
      ; page_uuids
      ; structure_interests
      } ->
    let generation = Overlay.Generation.to_string generation in
    if not (String.equal generation session.generation)
    then (
      session.generation <- generation;
      session.changefeed<-Core.Changefeed_owner.invalidate session.changefeed;
      session.windows <- Rrbvec.empty;
      session.next_window <- 1;
      session.acknowledged_through <- "change-window:v1:0");
    let id = Printf.sprintf "change-window:v1:%d" session.next_window in
    session.next_window <- session.next_window + 1;
    let window:Worker_pure_data.change_window=
      {id;predecessor=Overlay.Projection_revision.to_string before_revision;
       successor=Overlay.Projection_revision.to_string after_revision;block_uuids;page_uuids;
       structure_interests=List.map structure_interest_to_data structure_interests} in
    (* Retention owns the complete physical window and its generation, not an
       RPC response. Count that artifact directly, before admitting the window. *)
    let encoded_bytes=String.length(Yojson.Safe.to_string(`Assoc
      ["generation",`String generation;"window",Worker_pure_data.change_window_to_yojson window])) in
    let retained,keep=Core.Changefeed_owner.retain_window session.changefeed ~encoded_bytes in
    session.changefeed<-retained;
    if keep then session.windows<-Rrbvec.push_back session.windows
      {encoded_bytes;id;predecessor=window.predecessor;successor=window.successor;
       block_uuids;page_uuids;structure_interests=window.structure_interests}
    else (session.windows<-Rrbvec.empty;session.acknowledged_through<-id);
    (try
       report_warning ("journal-timeline: " ^ Yojson.Safe.to_string (`Assoc
         [ "stage", `String "worker-change-window"; "generation", `String generation
         ; "window", `String id
         ; "beforeProjection", `String (Overlay.Projection_revision.to_string before_revision)
         ; "projection", `String (Overlay.Projection_revision.to_string after_revision)
         ; "blockCount", `Int (List.length block_uuids)
         ; "pageCount", `Int (List.length page_uuids)
         ; "interestCount", `Int (List.length structure_interests)
         ]) ^ "\n")
     with _ -> ());
    t.post
      (Core.Projection_push_for_scope
         (session.graph_scope, if keep then Worker_pure_data.Changes_available {generation=generation;through=id}
          else Worker_pure_data.Resync_required {generation=generation;reason="changeHistoryRetentionExceeded"}))
  | Overlay.Projection_resync_required { generation; reason; _ } ->
    let generation = Overlay.Generation.to_string generation in
    if not (String.equal generation session.generation) then session.next_window <- 1;
    session.generation <- generation;
    session.changefeed<-Core.Changefeed_owner.invalidate session.changefeed;
    session.windows <- Rrbvec.empty;
    session.acknowledged_through
    <- Printf.sprintf "change-window:v1:%d" (session.next_window - 1);
    t.post
      (Core.Projection_push_for_scope
         (session.graph_scope, Worker_pure_data.Resync_required {generation=generation;reason=resync_reason reason}))
;;

let report_current_graph t (scope : Sync.graph_scope) code =
  if current_graph_scope t scope then
    t.dependencies.publish (Core.Diagnostic code)
;;

let failure_detail ?source ~operation ~reason () =
  let module D = Logseq_db_types.Failure_diagnostic in
  match source with
  | None -> D.create ~operation ~reason ()
  | Some source -> D.of_source ~operation ~reason source
;;

let publish_failure report detail =
  let module D = Logseq_db_types.Failure_diagnostic in
  try report (D.signal_prefix ^ D.encode detail) with _ -> ()
;;

let exception_failure ~operation ~reason error =
  let module D = Logseq_db_types.Failure_diagnostic in
  let literal = match error with Failure source | Invalid_argument source -> Some source | _ -> None in
  let detail = failure_detail ?source:literal ~operation ~reason () in
  if Option.is_some (Option.bind literal D.decode) || D.source_class detail <> "unknown"
  then detail
  else failure_detail ~source:(Printexc.to_string error) ~operation ~reason ()
;;

let report_worker_error report error =
  let module D = Logseq_db_types.Failure_diagnostic in
  List.iter (fun (item:Logseq_db_worker_contract.Error.detail) ->
    match item.name,item.value with
    | name,Detail_string source when name=D.detail_name ->
      Option.iter (publish_failure report) (D.decode source)
    | _ -> ()) (Logseq_db_worker_contract.Error.details error)
;;

let asset_failure_detail ~operation failure =
  let reason, source = match failure with
    | Sync.Asset_network -> "networkFailed", None
    | Asset_not_found -> "notFound", None
    | Asset_missing_source -> "missingSource", None
    | Asset_checksum_mismatch -> "checksumMismatch", None
    | Asset_authentication -> "authenticationFailed", None
    | Asset_locked -> "locked", None
    | Asset_storage_full -> "storageFull", None
    | Asset_size_rejected -> "sizeRejected", None
    | Asset_revoked_access -> "revokedAccess", None
    | Asset_cancelled -> "cancelled", None
    | Asset_invalid_content source -> "invalidContent", Some source
    | Asset_with_cause (_, detail) ->
      let module D = Logseq_db_types.Failure_diagnostic in
      D.reason detail, Some (D.encode detail) in
  failure_detail ?source ~operation ~reason ()
;;

let report_asset_failure ?detail t scope operation failure =
  match Sync.asset_failure_kind failure with
  | Sync.Asset_cancelled -> ()
  | _ ->
    let detail = match detail with
      | None -> asset_failure_detail ~operation failure
      | Some detail ->
        let module D = Logseq_db_types.Failure_diagnostic in
        D.of_source ~operation ~reason:(D.reason detail) (D.encode detail) in
    publish_failure (report_current_graph t scope) detail
;;

let report_source_failure t scope operation reason source =
  publish_failure (report_current_graph t scope) (failure_detail ~source ~operation ~reason ())
;;

let clear_notice_diagnostic ?ticket_id t scope key =
  t.notice_diagnostics <- List.filter (fun item -> item.scope <> scope || item.key <> key
    || Option.fold ~none:false ~some:(fun id -> item.ticket_id<>id) ticket_id)
    t.notice_diagnostics
;;

let queue_notice_diagnostic t scope key ticket_id detail =
  clear_notice_diagnostic t scope key;
  if current_graph_scope t scope then (
    let module D = Logseq_db_types.Failure_diagnostic in
    let operation = match key with Upload_notice _ -> "assetUpload" | Download_notice _ -> "assetDownload" in
    let detail = D.of_source ~operation ~reason:(D.reason detail) (D.encode detail) in
    let rec take n = function [] -> [] | _ when n=0 -> [] | x::xs -> x::take (n-1) xs in
    t.notice_diagnostics <- take 64 ({scope;key;detail;ticket_id} ::
      List.filter (fun item -> current_graph_scope t item.scope) t.notice_diagnostics))
;;

let publish_asset_notice t scope notice output =
  let key, failed, settled = match notice with
    | Core.Upload_status {operation;status;_} ->
      Some (Upload_notice operation), (match status with Upload.Failed_upload _ -> true | _ -> false),
      (match status with Upload.Uploaded | Cancelled -> true | _ -> false)
    | Asset_availability {asset;availability;_} ->
      Some (Download_notice asset), (match availability with
        Logseq_sync_pure_reducer.Asset_transfer.Failed {retry_scheduled=false;_} -> true | _ -> false),
      (match availability with Logseq_sync_pure_reducer.Asset_transfer.Ready _ -> true | _ -> false)
    | Asset_demand_accepted _ | Asset_backpressure _ | Asset_capacity_available -> None, false, false in
  let detail = Option.bind key (fun key ->
    let found = List.find_opt (fun item -> item.scope=scope && item.key=key) t.notice_diagnostics in
    if settled then clear_notice_diagnostic t scope key;
    Option.map (fun item -> item.detail) found) in
  if not t.stopped then t.dependencies.publish output;
  if failed then Option.iter (publish_scoped_asset_detail t scope) detail
;;

let observation_work_start slot =
  if slot.work = 0 then slot.idle <- Eio.Promise.create ();
  slot.work <- slot.work + 1
;;

let observation_work_finish slot =
  slot.work <- slot.work - 1;
  if slot.work = 0 then ignore (Eio.Promise.try_resolve (snd slot.idle) () : bool)
;;

let close_observation t slot =
  slot.closing <- true;
  Option.iter Database.unlisten slot.subscription;
  slot.subscription <- None;
  if slot.work > 0 then Eio.Promise.await (fst slot.idle);
  Hashtbl.remove t.observation_slots (slot.registration, slot.logical_id)
;;

let observation_scope t ~registration ~id =
  Core.Observation_registry.scope t.observation_registry ~registration ~id
;;

let release_observation t ~registration ~id ~scope =
  let next, decision =
    Core.Observation_registry.release t.observation_registry ~registration ~id ~scope
  in
  t.observation_registry <- next;
  match decision with
  | Wrong_owner -> Error "Observation cleanup owner mismatch"
  | Release_full -> Error "Observation cleanup storage is full"
  | Release | Already_released | Unknown ->
    Option.iter
      (close_observation t)
      (Hashtbl.find_opt t.observation_slots (registration, id));
    t.observation_registry
    <- Core.Observation_registry.released t.observation_registry ~registration ~id ~scope;
    Ok ()
;;

let observation_creator_finished t ~registration ~id =
  t.observation_registry<-Core.Observation_registry.creator_finished t.observation_registry ~registration ~id
;;
let finalize_observation t ~registration ~id ~owner =
  let next,result=Core.Observation_registry.finalize t.observation_registry ~registration ~id ~owner in
  t.observation_registry<-next;result
;;

let retire_observation_registration t ~registration =
  t.observation_registry<-Core.Observation_registry.retire_registration t.observation_registry ~registration
;;

let release_unallocated_observation t ~registration ~id ~owner =
  if Hashtbl.mem t.observation_slots (registration, id)
  then Error "Known observation requires physical cleanup with its stored owner"
  else (
    let next, result =
      Core.Observation_registry.release_unallocated
        t.observation_registry
        ~registration
        ~id
        ~owner
    in
    t.observation_registry <- next;
    match result with
    | Unknown | Already_released -> Ok ()
    | _ -> Error "Unallocated observation cleanup was refused")
;;

let release_observations_checked t ~registration =
  let slots=Hashtbl.to_seq_values t.observation_slots
    |> Seq.filter(fun slot->slot.registration=registration) |> Rrbvec.of_seq in
  Rrbvec.fold_left(fun result slot->
    let released=release_observation t ~registration ~id:slot.logical_id ~scope:slot.observation_scope in
    match result with Error _->result|Ok()->released)(Ok())slots
;;
let release_observations t ~registration=ignore(release_observations_checked t ~registration)
;;
let close_database_by_id ?scope t database_id =
  let scope = match scope with
    | Some _ -> scope
    | None -> Option.bind t.attached (fun (id, scope) ->
        if id=database_id then Some scope else None) in
  match Hashtbl.find_opt t.databases database_id with
  | None -> Ok ()
  | Some session ->
    let slots=Hashtbl.to_seq_values t.observation_slots
      |> Seq.filter (fun slot->slot.database_id=database_id) |> List.of_seq in
    let released=List.fold_left(fun result slot->
      let next=release_observation t ~registration:slot.registration
        ~id:slot.logical_id ~scope:slot.observation_scope in
      match result with Error _->result|Ok()->next)(Ok())slots in
    Result.bind(Result.map_error effect_error released)(fun()->
    match Hashtbl.find_opt t.failed_database_closes database_id with
    |Some error->Error error
    |None->
    Database.unlisten session.subscription;
    let result = Database.close session.database in
    (match result with
     | Ok () -> ()
     | Error error ->
       Option.iter (fun (scope:Sync.graph_scope) ->
         match t.latest_snapshot with
         | Some snapshot when not t.stopped
             && snapshot.startup.account_generation=scope.account.account_generation
             && (snapshot.startup.graph_generation=scope.graph_generation
                 || snapshot.selected_graph=None) ->
           (* Returning to the picker advances graph_generation before its
              owned detach runs; a newly selected graph fences that close. *)
           let module D=Logseq_db_types.Failure_diagnostic in
           let reason,source=match error with Overlay.Close_failed s->"closeFailed",s | Fatal_close s->"fatalState",s in
           let detail=D.of_source ~operation:"closeDatabase" ~reason source in
           t.dependencies.publish (Core.Diagnostic(D.signal_prefix ^ D.encode detail))
         | _ -> ()) scope;
       report_warning "journal: operation=closeDatabase code=cleanupPending\n");
    (match result with
     |Error error->Hashtbl.replace t.failed_database_closes database_id(close_error error)
     |Ok()->Hashtbl.remove t.databases database_id);
    if Result.is_ok result then Hashtbl.filter_map_inplace (fun _ id -> if id=database_id then None else Some id) t.attachments;
    (match t.attached with Some (id,_) when id=database_id && Result.is_ok result -> t.attached <- None | _ -> ());
    Result.map_error
      close_error
      result)
;;

let close_attached t =
  match t.attached with
  | None -> Ok ()
  | Some (database_id, scope) ->
    t.attached <- None;
    close_database_by_id ~scope t database_id
;;

let overlay_scope_of_protocol = function
  | Worker_pure_data.V2_children_scope parent -> Overlay.Children_revision parent
;;

let parse_preconditions (value : Worker_pure_data.preconditions) =
  let rec blocks reversed = function
    | [] -> Ok (List.rev reversed)
    | (uuid, revision) :: rest ->
      (match Overlay.Block_state_revision.of_string revision with
       | Error message -> Error message
       | Ok revision -> blocks ((uuid, revision) :: reversed) rest)
  in
  let rec pages reversed = function
    | [] -> Ok (List.rev reversed)
    | (uuid, revision) :: rest ->
      (match Overlay.Page_state_revision.of_string revision with
       | Error message -> Error message
       | Ok revision -> pages ((uuid, revision) :: reversed) rest)
  in
  let rec scopes reversed = function
    | [] -> Ok (List.rev reversed)
    | (scope, revision) :: rest ->
      (match Overlay.Scope_revision.of_string revision with
       | Error message -> Error message
       | Ok revision ->
         scopes ((overlay_scope_of_protocol scope, revision) :: reversed) rest)
  in
  Result.bind (blocks [] value.blocks) (fun blocks ->
    Result.bind (pages [] value.pages) (fun pages ->
      Result.bind (scopes [] value.scopes) (fun scopes ->
        Database.write_precondition ~blocks ~pages ~scopes
        |> Result.map_error (fun _ -> "duplicate write precondition"))))
;;

let rec block_tree (value : Worker_pure_data.block_tree) : Overlay.block_tree =
  { uuid = value.uuid
  ; title = value.title
  ; children = List.map block_tree value.children
  }
;;

let rec append_node (node:Worker_pure_data.append_node) : Overlay.append_node =
  {uuid=node.block_id;title=node.title;task_status=node.task_status;bot_page=node.bot_page;
   children=Rrbvec.map append_node node.children}
;;

let journal_append_title format day =
  Option.get(Logseq_db_types.Journal_title.for_journal_day ~pattern:format day)
;;

let local_mutation ?append_title intent =
  let module Mutation=Logseq_db_worker_contract.Worker_pure_mutation in
  let mutation_id=Mutation.mutation_id intent in
  match intent with
  |Mutation.Append_intent append->
    let value=Mutation.append_parameters append in
    let journal_day=Logseq_db_worker_contract.Worker_pure_day.value value.day in
    let title=Option.value append_title ~default:(journal_append_title None journal_day)in
    Worker_pure_data.{blocks=[];pages=[];scopes=[]},Overlay.Append_journal
      {mutation_id;page=value.page;journal_day;title;root=append_node value.root}
  |Mutation.Mutation_intent mutation->match Mutation.mutation_command mutation with
    |Mutation.Save_block{block;title;preconditions}->preconditions,Overlay.Save_block{mutation_id;block;title}
    |Insert_blocks{parent;roots;initial_task_status;preconditions}->
      (* The sealed intent admits exactly one bounded root. *)
      preconditions,Overlay.Insert_blocks
        {mutation_id;parent;tree=block_tree(List.hd roots);asset=None;initial_task_status}
    |Delete_blocks{root;preconditions}->preconditions,Overlay.Delete_blocks{mutation_id;root}
    |Create_journal{page;day;title;preconditions}->preconditions,Overlay.Create_journal_page
      {mutation_id;page;journal_day=Logseq_db_worker_contract.Worker_pure_day.value day;title}
    |Set_task_status{block;status;preconditions}->preconditions,Overlay.Set_task_status
      {mutation_id;block;status=task_status_of_protocol status}
    |Clear_task_status{block;preconditions}->preconditions,Overlay.Clear_task_status{mutation_id;block}
    |Set_asset_reference{block;previous;asset;preconditions}->preconditions,Overlay.Set_asset_reference
      {mutation_id;block;previous;asset}
;;

let local_status = function
  | Overlay.Applied -> Worker_pure_data.V2_applied
  | No_change -> Worker_pure_data.V2_no_change
  | Already_applied -> Worker_pure_data.V2_already_applied
;;

let commit_proof (commit:Overlay.local_commit)=
  Logseq_db_worker_contract.Worker_pure_mutation.For_worker.commit
    ~mutation_id:commit.mutation_id ~status:(local_status commit.status)
    ~generation:(Overlay.Generation.to_string commit.generation)
    ~before:(Overlay.Projection_revision.to_string commit.before_projection_revision)
    ~after:(Overlay.Projection_revision.to_string commit.after_projection_revision)
;;

let mutation_owner_matches (scope:Sync.graph_scope) intent =
  let module Mutation=Logseq_db_worker_contract.Worker_pure_mutation in
  Mutation.namespace intent=Mutation.namespace_for_owner ~origin:scope.account.managed_sync_origin
    ~user:scope.account.user_id ~graph:scope.graph_id
;;

let typed_read_error ?code error =
  let module E = Logseq_db_worker_contract.Error in
  let failure default reason ?source constructor message =
    let detail = failure_detail ?source ~operation:"workerOperation" ~reason () in
    let module D = Logseq_db_types.Failure_diagnostic in
    let message = match source with None -> message | Some _ -> D.message detail in
    let origin = E.create_cause ~component:E.Read_model ~operation:"read"
      ~code:(Some constructor) ~message |> Result.get_ok in
    Read.Db_error (E.create_with_origin ~code:(Option.value code ~default) ~message
      ~origin ~details:[E.{name=D.detail_name;value=Detail_string(D.encode detail)}] |> Result.get_ok) in
  match error with
  | Overlay.Stale_read_cursor -> (match code with
    | None -> Read.Stale_read "The read continuation is no longer current."
    | Some code -> failure code "stateError" "Stale_read_cursor" "The read continuation is no longer current.")
  | Invalid_read_request source -> failure E.Invalid_request "invalidRequest" ~source
      "Invalid_read_request" "The read request is invalid."
  | Read_limit_exceeded -> failure E.Response_too_large "limitExceeded"
      "Read_limit_exceeded" "The read exceeded its resource limit."
  | Database_closed -> failure E.Closed_session "databaseClosed"
      "Database_closed" "The read database is closed."
  | Snapshot_released -> failure E.Closed_session "stateError"
      "Snapshot_released" "The read snapshot was released."
  | Snapshot_generation_invalidated -> failure E.Closed_session "generationInvalidated"
      "Snapshot_generation_invalidated" "The read snapshot generation was invalidated."
  | Fatal_read_state source -> failure E.Corrupt_storage "fatalState" ~source
      "Fatal_read_state" "The read storage requires recovery."
;;

let ordinary_timeline_block ~page (block : Graph.block) =
  Graph.Uuid.equal block.page page
  && not (List.exists (fun (property : Graph.property_summary) ->
    property.ident = "logseq.property/created-from-property" && property.values <> [])
    block.properties)
;;

let visible_timeline_root (block : Graph.block) =
  String.trim block.title <> "" || block.tags <> []
  || List.exists (fun (property : Graph.property_summary) ->
    List.exists (function
      | Graph.Asset_value _ -> true
      | Node_value _ | Entity_value _ -> property.ident = "logseq.property/asset"
      | String_value value -> property.ident = "logseq.property.asset/type" && String.trim value <> ""
      | _ -> false) property.values) block.properties
;;

let timeline_unread snapshot ~from_day ~through_day ~since_ms ~tags ~statuses ~position =
  let ( let* ) = Result.bind in
  let limit = Worker_pure_data.maximum_page_size in
  let filtered = tags <> [] || statuses <> [] in
  let roots = if filtered then Database.get_timeline_roots_through_grandchildren snapshot ~tags ~statuses
    else Database.get_timeline_roots snapshot in
  let rec iter visit = function
    | [] -> Ok ()
    | item :: rest ->
      let* () = visit item in
      iter visit rest in
  let encode_position journal member =
    let encode f = function None -> `Null | Some value -> `String (f value) in
    Yojson.Safe.to_string (`List [encode Database.journal_position_to_string journal;
      encode Database.member_position_to_string member]) in
  let invalid = Error (Overlay.Invalid_read_request "Invalid unread timeline cursor") in
  let decode f = function
    | `Null -> Ok None
    | `String value -> Result.map Option.some (f value)
    | _ -> invalid in
  let* journal, member = match position with
    | None -> Ok (None, None)
    | Some value ->
      (match Yojson.Safe.from_string value with
       | `List [date; root] ->
         let* journal = decode Database.journal_position_of_string date in
         let* member = decode Database.member_position_of_string root in
         Ok (journal, member)
       | _ | exception Yojson.Json_error _ -> invalid) in
  let updated (block : Graph.block) = Int64.compare block.updated_at_ms since_ms > 0 in
  let descendant_updated page root =
    let seen = Hashtbl.create 16 in
    Hashtbl.add seen root ();
    let rec scan = function
      | [] -> Ok false
      | (parent, after) :: rest ->
        Eio.Fiber.yield ();
        let* items, next = Database.get_timeline_filtered_preview_children snapshot ~parent ~limit ~after in
        let rec inspect pending = function
          | [] ->
            (match next with
             | None -> scan pending
             | Some _ -> scan ((parent, next) :: pending))
          | (item : Overlay.child_member) :: siblings ->
            let block = item.block.block in
            if not (ordinary_timeline_block ~page block) || Hashtbl.mem seen block.uuid
            then inspect pending siblings
            else if updated block then Ok true
            else (
              Hashtbl.add seen block.uuid ();
              inspect ((block.uuid, None) :: pending) siblings) in
        inspect rest items in
    scan [root, None] in
  let unread = ref [] and seen = Hashtbl.create 64 in
  let visit_root page (item : Overlay.tree_member) =
    let block = item.block.block in
    if Hashtbl.mem seen block.uuid || not (ordinary_timeline_block ~page block && visible_timeline_root block)
    then Ok ()
    else (
      Hashtbl.add seen block.uuid ();
      let* changed = if updated block then Ok true else descendant_updated page block.uuid in
      if changed then unread := block.uuid :: !unread;
      Ok ()) in
  Eio.Fiber.yield ();
  let* dates, next_date =
    Database.get_timeline_journals snapshot ~from_day ~through_day ~limit:1 ~after:journal in
  let* next_root = match dates with
    | [item] ->
      let page = item.page.page in
      (match page.kind with
       | Graph.Journal_page _ when not page.recycled ->
         let* items, next = roots ~page:page.uuid ~limit ~after:member in
         let* () = iter (visit_root page.uuid) items in
         Ok next
       | _ -> Ok None)
    | _ -> Ok None in
  let next = match next_root, next_date with
    | Some _, _ -> Some (encode_position journal next_root)
    | None, Some _ -> Some (encode_position next_date None)
    | None, None -> None in
  Ok (Rrbvec.singleton (List.rev !unread), next)
;;

(* A single pinned snapshot supplies each canonical value, including enrichment
   and every summary member. Changes retain their separate physical owner. *)
let read_typed
  : type a. ?snapshot:Database.snapshot -> ?release_snapshot:bool
    -> maximum_bytes:int -> changes:(generation:string -> after:string option -> limit:int -> (Read.change_batch,Read.error)result)
    -> on_enrichment_error:(unit -> unit) -> Database.t -> Read.read_budget -> a Read.query -> (a,Read.error)result
  = fun ?snapshot ?(release_snapshot=true) ~maximum_bytes ~changes ~on_enrichment_error database budget query ->
  let module F=Read.For_worker in
  let owner=F.read_budget_owner budget in
  let limit=F.read_budget_maximum_items budget in
  let next cursor=Option.map(fun cursor->F.continuation ~owner ~budget ~key:(Read.query_key budget query) ~cursor)cursor in
  let fail code message=Error(Read.Db_error(Logseq_db_worker_contract.Error.create ~code ~message ~details:[] |> Result.get_ok)) in
  let checked value=Result.bind value(fun value->Result.map(fun()->value)(Read.validate_value owner budget query value)) in
  let fit read =
    let rec loop limit=match read limit with
      |Ok value when Read.encoded_value_bytes query value>min maximum_bytes(F.read_budget_maximum_bytes budget)->
        (match Read.smaller_page_size query limit with
         |Some next->loop next|None->Error Read.Response_budget_exceeded)
      |value->checked value in
    loop limit in
  let with_snapshot read =
    match (match snapshot with Some value->Ok value|None->Database.current_snapshot database) with
    |Error error->Error(typed_read_error error)
    |Ok snapshot->Fun.protect ~finally:(fun()->if release_snapshot then Database.release_snapshot snapshot)(fun()->
      let exception Enrichment_failed of Read.error in
      let titles=Hashtbl.create 16 in
      let record (value:Overlay.block_record)=
        let missing=List.filter(fun uuid->not(Hashtbl.mem titles(Graph.Uuid.to_string uuid)))value.block.tags in
        if missing<>[] then (match Database.get_pages snapshot missing with
          |Error error->on_enrichment_error();raise(Enrichment_failed(typed_read_error error))
          |Ok pages->List.iter(function
            |Overlay.Present_page{value;_}->Hashtbl.replace titles(Graph.Uuid.to_string value.page.uuid)(Some value.page.title)
            |Missing_page{uuid;_}->Hashtbl.replace titles(Graph.Uuid.to_string uuid)None)pages);
        let tag_titles=List.filter_map(fun uuid->Option.join(Hashtbl.find_opt titles(Graph.Uuid.to_string uuid)))value.block.tags in
        block_record ~tag_titles value in
      try fit (read snapshot record) with Enrichment_failed error->Error error) in
  Result.bind(Read.checked_query owner budget query)(fun cursor->(
    let page_lookup = function
      |Overlay.Present_page{value;revision}->Worker_pure_data.V2_present_page{page=value.page;revision=Overlay.Page_state_revision.to_string revision}
      |Missing_page{uuid;revision}->V2_missing_page{uuid;revision=Overlay.Page_state_revision.to_string revision} in
    let block_lookup record = function
      |Overlay.Present_block{value;revision}->Worker_pure_data.V2_present_block{value=record value;revision=Overlay.Block_state_revision.to_string revision}
      |Missing_block{uuid;revision}->V2_missing_block{uuid;revision=Overlay.Block_state_revision.to_string revision} in
    let timeline_coverage_scope query =
      Option.map (function
        | Read.Timeline.Root_membership -> Database.Journal_root_membership
        | Root_and_descendant_membership -> Database.Journal_root_and_descendant_membership)
        (Read.Timeline.coverage_scope query) in
    let timeline_version : type item. _ -> item Read.Timeline.query -> _ = fun snapshot query ->
      let version scope = Database.timeline_scope_version snapshot scope
        |> Result.map Database.timeline_scope_version_to_string in
      let primary = match query with
        | Read.Timeline.Dates _ -> version Journal_index
        | Roots page -> version (Page_roots page)
        | Roots_through_grandchildren {page;_} -> version (Page_roots page)
        | Preview_children {parent;_} -> version (Parent_children parent)
        | Unread _ ->
          let snapshot = Database.snapshot_version snapshot in
          Ok (Overlay.Generation.to_string snapshot.generation ^ "/" ^
            Overlay.Projection_revision.to_string snapshot.projection_revision) in
      Result.bind primary (fun version ->
        match query with
        | Preview_children {overflow_fallback=true;_} ->
          Database.timeline_scope_version snapshot Journal_root_and_descendant_membership
          |> Result.map (fun depth -> version ^ "/" ^ Database.timeline_scope_version_to_string depth)
        | _ -> Ok version) in
    match query with
    |Read.Timeline_read {query=timeline_query;after}->with_snapshot(fun snapshot record _ ->
      let t_query_start = Unix.gettimeofday () in
      let module Timeline=Read.Timeline in
      let source_error error = match error with
        |Overlay.Read_limit_exceeded->Timeline.Limit_exceeded "Timeline source exceeded its structural bound"
        |_->Timeline.Read_failed(typed_read_error error) in
      let checked = match after with
        |Some cursor when not(Timeline.equal_query timeline_query
            (F.timeline_receipt_query(F.timeline_cursor_receipt cursor)))->
          Error(Timeline.Invalid_request "Timeline cursor belongs to a different query")
        |Some cursor when not(Read.equal_session owner
            (F.timeline_receipt_owner(F.timeline_cursor_receipt cursor)))->
          Error(Timeline.Invalidated Owner_changed)
        |_->Ok() in
      let value=Result.bind checked(fun()->
        timeline_version snapshot timeline_query
        |>Result.map_error source_error
        |>fun version->Result.bind version(fun version->
          if Option.exists(fun cursor->F.timeline_receipt_version(F.timeline_cursor_receipt cursor)<>version)after
          then Error(Timeline.Invalidated Scope_changed) else
          let position=Option.map F.timeline_cursor_position after in
          let decode_position decode=match position with None->Ok None|Some value->Result.map Option.some(decode value) in
          let read : type item. item Timeline.query -> int -> (item Rrbvec.t * string option,Timeline.error)result =
            fun query limit->match query with
            | Unread {from_day; through_day; since_ms; tags; statuses} ->
              timeline_unread snapshot ~from_day:(F.journal_day_value from_day)
                ~through_day:(F.journal_day_value through_day) ~since_ms ~tags ~statuses ~position
              |> Result.map_error source_error
            |Dates {from_day;through_day;_}->
              Result.bind(decode_position Database.journal_position_of_string)(fun after->
                Database.get_timeline_journals snapshot ~from_day:(F.journal_day_value from_day)
                  ~through_day:(F.journal_day_value through_day) ~limit ~after)
              |>Result.map_error source_error
              |>Result.map(fun(items,next)->Rrbvec.of_list(List.map(fun(item:Overlay.journal_item)->
                Worker_pure_data.{page=item.page.page;journal_day=item.journal_day;
                  revision=Overlay.Page_state_revision.to_string item.revision})items),
                Option.map Database.journal_position_to_string next)
            |Roots page->
              Result.bind(decode_position Database.member_position_of_string)(fun after->
                Database.get_timeline_roots snapshot ~page ~limit ~after)
              |>Result.map_error source_error
              |>Result.map(fun(items,next)->Rrbvec.of_list(List.map(fun(item:Overlay.tree_member)->
                Worker_pure_data.{value=record item.block;revision=Overlay.Block_state_revision.to_string item.revision;
                  depth=item.depth;parent=item.parent})items),Option.map Database.member_position_to_string next)
            |Roots_through_grandchildren {page;tags;statuses}->
              Result.bind(decode_position Database.member_position_of_string)(fun after->
                Database.get_timeline_roots_through_grandchildren snapshot ~page ~tags ~statuses ~limit ~after)
              |>Result.map_error (function Overlay.Stale_read_cursor -> Timeline.Invalidated Scope_changed | error -> source_error error)
              |>Result.map(fun(items,next)->Rrbvec.of_list(List.map(fun(item:Overlay.tree_member)->
                Worker_pure_data.{value=record item.block;revision=Overlay.Block_state_revision.to_string item.revision;
                  depth=item.depth;parent=item.parent})items),Option.map Database.member_position_to_string next)
            |Preview_children {parent;overflow_fallback}->
              let read = if overflow_fallback then Database.get_timeline_filtered_preview_children
                else Database.get_timeline_children in
              Result.bind(decode_position Database.member_position_of_string)(fun after->
                read snapshot ~parent ~limit ~after)
              |>Result.map_error (function
                | Overlay.Stale_read_cursor when overflow_fallback -> Timeline.Invalidated Scope_changed
                | error -> source_error error)
              |>Result.map(fun(items,next)->Rrbvec.of_list(List.map(fun(item:Overlay.child_member)->
                Worker_pure_data.{value=record item.block;revision=Overlay.Block_state_revision.to_string item.revision})items),
                Option.map Database.member_position_to_string next) in
          let receipt=F.timeline_receipt ~owner ~query:timeline_query ~version in
          let receipt = match timeline_coverage_scope timeline_query with
            | None -> Ok receipt
            | Some scope ->
              Database.timeline_scope_version snapshot scope
              |> Result.map_error source_error
              |> Result.map (fun coverage -> F.with_timeline_coverage receipt
                (Database.timeline_scope_version_to_string coverage)) in
          Result.bind receipt (fun receipt ->
          let rec bounded limit = Result.bind(read timeline_query limit)(fun(items,next)->
            if Rrbvec.length items>limit then Error(Timeline.Invalid_source_reply "Timeline source exceeded its item bound") else
            let packet=F.timeline_packet ~receipt ~items ~next in
            if Read.encoded_value_bytes query (Ok packet)<=min maximum_bytes(F.read_budget_maximum_bytes budget)
            then Ok packet
            else if limit>1 && (match timeline_query with Unread _ -> false | _ -> true)
            then bounded(max 1(limit/2))
            else Error(Timeline.Limit_exceeded "Timeline packet exceeds its final encoded byte bound")) in
          bounded limit))) in
      (let elapsed_ms = (Unix.gettimeofday () -. t_query_start) *. 1000. in
       if elapsed_ms >= 2. then
         let kind = match timeline_query with
           | Timeline.Dates _ -> "dates"
           | Roots _ -> "roots"
           | Roots_through_grandchildren _ -> "roots_filtered"
           | Preview_children _ -> "preview_children"
           | Unread _ -> "unread"
         in
         (try
            Printf.eprintf
              "journal-startup: {\"stage\":\"worker.timeline_read\",\"kind\":%S,\"elapsed_ms\":%.2f}\n%!"
              kind elapsed_ms
          with Sys_error _ -> ()));
      Ok value)
    |Read.Timeline_check receipts->with_snapshot(fun snapshot _ _ ->
      let module Timeline=Read.Timeline in
      let rec check (Timeline.Receipt receipt) =
        if not(Read.equal_session owner(F.timeline_receipt_owner receipt))
        then Error(Timeline.Invalidated Owner_changed) else
        let query = F.timeline_receipt_query receipt in
        let read_version result = Result.map_error (fun error -> Timeline.Read_failed(typed_read_error error)) result in
        let version =
          if F.timeline_receipt_is_coverage receipt then
            match timeline_coverage_scope query with
            | None -> Error (Timeline.Invalidated Scope_changed)
            | Some scope -> Database.timeline_scope_version snapshot scope
              |> Result.map Database.timeline_scope_version_to_string |> read_version
          else timeline_version snapshot query |> read_version in
        match version with
        |Error error->Error error
        |Ok version when version=F.timeline_receipt_version receipt->
          (match F.timeline_receipt_query receipt with
           | Roots_through_grandchildren _ when not (F.timeline_receipt_is_coverage receipt) ->
             (match Timeline.coverage receipt with
              | Some coverage -> check coverage
              | None -> Error (Timeline.Invalidated Scope_changed))
           | _ -> Ok ())
        |Ok _->Error(Timeline.Invalidated Scope_changed) in
      Ok(F.timeline_check(Rrbvec.map check receipts)))
    |Read.Changes{generation;after}->fit (fun limit->changes ~generation ~after ~limit)
    |Admission->checked(match Database.inspect_admission database with
      |Error Overlay.Admission_database_closed->Error(typed_read_error Overlay.Database_closed)
      |Error (Overlay.Admission_fatal_state source)->Error(typed_read_error (Overlay.Fatal_read_state source))
      |Ok value->Ok Worker_pure_data.{active_records=value.active_records;active_bytes=value.active_bytes;
        protected_wire_bytes=value.protected_wire_bytes;retained_origin_evidence_bytes=value.retained_origin_evidence_bytes;
        maximum_records=value.maximum_records;maximum_bytes=value.maximum_bytes})
    |Graph_info->with_snapshot (fun snapshot _ _->match Database.graph_info snapshot with
      |Error error->Error(typed_read_error ~code:Corrupt_storage error)
      |Ok info->let limits=info.Overlay.limits in Ok(F.graph_info ~graph_uuid:info.graph_uuid ~graph_name:info.graph_name
        ~schema:info.schema ~admission_facts:info.admission_facts ~journal_title_format:info.journal_title_format
        ~limits:Worker_pure_data.{response_budget_bytes=limits.response_budget_bytes;outbox_max_records=limits.outbox_max_records;
          outbox_max_bytes=limits.outbox_max_bytes;change_max_items=limits.change_max_items;change_max_bytes=limits.change_max_bytes;
          dispatcher_capacity=limits.dispatcher_capacity;wire_batch_max_bytes=limits.wire_batch_max_bytes}
        ~generation:(Overlay.Generation.to_string info.version.generation)
        ~projection_revision:(Overlay.Projection_revision.to_string info.version.projection_revision)))
    |Journal day->with_snapshot (fun snapshot _ _->
      let day=F.journal_day_value day in match Database.get_journals snapshot ~from_day:day ~through_day:day ~limit:1 ~cursor:None with
      |Error error->Error(typed_read_error error)
      |Ok{items=[];next_cursor=None}->Ok None
      |Ok{items=[item];next_cursor=None} when item.journal_day=day->Ok(Some(F.page ~data:item.page.page ~revision:(Overlay.Page_state_revision.to_string item.revision)))
      |Ok _->Error(Read.Protocol_mismatch "Response does not match the typed query"))
    |Journals{from_day;through_day;_}->with_snapshot (fun snapshot _ limit->
      Database.get_journals snapshot ~from_day:(F.journal_day_value from_day) ~through_day:(F.journal_day_value through_day) ~limit ~cursor
      |> Result.map_error typed_read_error
      |> Result.map(fun (result:Overlay.journal_list_result)->F.slice ~items:(List.map(fun(item:Overlay.journal_item)->Worker_pure_data.{page=item.page.page;
        journal_day=item.journal_day;revision=Overlay.Page_state_revision.to_string item.revision})result.items) ~next:(next result.next_cursor)))
    |Page{uuid;_}->with_snapshot (fun snapshot _ _->match Database.get_pages snapshot[uuid]with
      |Error error->Error(typed_read_error ~code:Corrupt_storage error)
      |Ok[value]->Ok(page_lookup value)
      |Ok _->fail Corrupt_storage "The page lookup failed.")
    |Outline_block{uuid;_}->with_snapshot (fun snapshot record _->match Database.get_outline_blocks snapshot[uuid]with
      |Error error->Error(typed_read_error ~code:Corrupt_storage error)
      |Ok[value]->Ok(block_lookup record value)
      |Ok _->fail Corrupt_storage "The block lookup failed.")
    |Block_summary{block;_}->with_snapshot(fun snapshot record limit->
      let version=Database.snapshot_version snapshot in
      let summary lookup page scope_revision items next_cursor=Ok(F.block_summary ~lookup ~page ~scope_revision ~items ~next:(next next_cursor)
        ~generation:(Overlay.Generation.to_string version.generation) ~projection_revision:(Overlay.Projection_revision.to_string version.projection_revision))in
      match Database.get_outline_blocks snapshot[block]with
      |Error error->Error(typed_read_error error)
      |Ok[Overlay.Missing_block _ as value]->summary(block_lookup record value)None "" [] None
      |Ok[Present_block{value;_}as original]->
        let lookup=block_lookup record original in
        (match Database.get_pages snapshot[value.block.page]with
         |Error error->Error(typed_read_error ~code:Corrupt_storage error)
         |Ok[Missing_page _ as page]->summary lookup(Some(page_lookup page))""[]None
         |Ok[Present_page _ as page]->
           (match Database.get_structure snapshot(Overlay.Children{parent=block;limit;cursor})with
            |Error error->Error(typed_read_error error)
            |Ok(Page_tree_result _)->fail Invalid_request "The target children query returned a page tree."
            |Ok(Children_result{scope_revision;items;next_cursor;_})->summary lookup(Some(page_lookup page))
              (Overlay.Scope_revision.to_string scope_revision)
              (List.map(fun(item:Overlay.child_member)->Worker_pure_data.{value=record item.block;revision=Overlay.Block_state_revision.to_string item.revision})items)next_cursor)
         |Ok _->fail Corrupt_storage "The target page lookup failed.")
      |Ok _->fail Corrupt_storage "The target block lookup failed.")
    |Children{parent;_}->with_snapshot(fun snapshot record limit->
      match Database.get_structure snapshot(Overlay.Children{parent;limit;cursor})with
      |Error error->Error(typed_read_error error)
      |Ok(Page_tree_result _)->fail Invalid_request "The children query returned a page tree."
      |Ok(Children_result{items;next_cursor;_})->Ok(F.slice
        ~items:(List.map(fun(item:Overlay.child_member)->F.block ~data:(record item.block) ~revision:(Overlay.Block_state_revision.to_string item.revision))items)
        ~next:(next next_cursor)))
    |Child_members{parent;_}->with_snapshot(fun snapshot record limit->
      match Database.get_structure snapshot(Overlay.Children{parent;limit;cursor})with
      |Error error->Error(typed_read_error error)
      |Ok(Page_tree_result _)->fail Invalid_request "The children query returned a page tree."
      |Ok(Children_result{parent;revision_scope;scope_revision;items;next_cursor})->Ok(F.children ~parent
        ~revision_scope:(revision_scope_to_protocol revision_scope) ~scope_revision:(Overlay.Scope_revision.to_string scope_revision)
        ~items:(List.map(fun(item:Overlay.child_member)->Worker_pure_data.{value=record item.block;revision=Overlay.Block_state_revision.to_string item.revision})items)
        ~next:(next next_cursor)))
    |Tree{page;maximum_depth;_}->with_snapshot(fun snapshot record limit->
      match Database.get_structure snapshot(Overlay.Page_tree{page;maximum_depth;limit;cursor})with
      |Error error->Error(typed_read_error error)
      |Ok(Children_result _)->fail Invalid_request "The page-tree query returned children."
      |Ok(Page_tree_result{items;next_cursor;_})->Ok(F.slice
        ~items:(List.map(fun(item:Overlay.tree_member)->Worker_pure_data.{value=record item.block;revision=Overlay.Block_state_revision.to_string item.revision;
          depth=item.depth;parent=item.parent})items) ~next:(next next_cursor)))
    |Favorites _->with_snapshot(fun snapshot _ limit->
      Database.get_favorites snapshot ~limit ~cursor |>Result.map_error typed_read_error |>Result.map(fun (result:Overlay.favorites_result)->
        let items=List.map(fun(item:Overlay.favorite_item)->
          let target=match item.target with
            |Overlay.Favorite_page{uuid;title;revision}->Worker_pure_data.V2_favorite_page{uuid;title;revision=Overlay.Page_state_revision.to_string revision}
            |Favorite_block{uuid;title;task_status;revision}->V2_favorite_block{uuid;title;task_status=Option.map task_status_to_protocol task_status;
              revision=Overlay.Block_state_revision.to_string revision}in
          Worker_pure_data.{membership_uuid=item.membership_uuid;membership_order=item.membership_order;
            membership_revision=Overlay.Block_state_revision.to_string item.membership_revision;target})result.items in
        F.favorites ~favorites_page:result.favorites_page ~items ~next:(next result.next_cursor)
          ~generation:(Overlay.Generation.to_string result.version.generation) ~projection_revision:(Overlay.Projection_revision.to_string result.version.projection_revision)))
    |Tag_search{prefix;_}->with_snapshot(fun snapshot _ limit->
      Database.get_timeline_filter_tags snapshot ~prefix ~limit ~cursor
      |> Result.map_error typed_read_error
      |> Result.map(fun (items, next_cursor)->F.slice ~items ~next:(next next_cursor)))
    |Bot_pages _->with_snapshot(fun snapshot _ limit->
      Database.get_bot_pages snapshot ~limit ~cursor
      |> Result.map_error typed_read_error
      |> Result.map(fun (items, next_cursor)->F.slice ~items ~next:(next next_cursor)))
    |Task_statuses _->with_snapshot(fun snapshot _ limit->
      Database.get_task_statuses snapshot ~limit ~cursor |>Result.map_error typed_read_error |>Result.map(fun (result:Overlay.task_status_catalog_result)->
        F.task_status_catalog ~property_uuid:result.property_uuid ~default_status:result.default_status ~items:result.items ~next:(next result.next_cursor)))
    |Task_status_definitions ids->with_snapshot(fun snapshot _ _->Database.get_task_status_definitions snapshot ids |>Result.map_error typed_read_error)
    |Asset_descriptors ids->with_snapshot(fun snapshot _ _->
      Database.get_asset_descriptors snapshot ids |>Result.map_error typed_read_error |>Result.map(fun items->
        let module Asset_ids=Map.Make(Graph.Uuid) in
        let descriptors=List.fold_left (fun found descriptor->
          Asset_ids.add descriptor.Logseq_db_types.Asset_descriptor.uuid descriptor found)
          Asset_ids.empty items in
        let items=List.map (fun uuid->Asset_ids.find_opt uuid descriptors) ids in
        let version=Database.snapshot_version snapshot in F.asset_lookup_result ~items
          ~generation:(Overlay.Generation.to_string version.generation) ~projection_revision:(Overlay.Projection_revision.to_string version.projection_revision)))
    |Assets{recursive;roots;_}->with_snapshot(fun snapshot _ limit->
      Database.get_assets_under_roots snapshot ~recursive ~roots ~limit ~cursor |>Result.map_error typed_read_error |>Result.map(fun (result:Database.asset_page)->
        let version=Database.snapshot_version snapshot in F.asset_listing ~items:result.assets ~next:(next result.next_cursor)
          ~generation:(Overlay.Generation.to_string version.generation) ~projection_revision:(Overlay.Projection_revision.to_string version.projection_revision))) : (a,Read.error)result))
;;

let index_after session cursor =
  if String.equal cursor session.acknowledged_through
  then Some 0
  else if
    match Rrbvec.peek_back_opt session.windows with
    | Some window -> String.equal window.id cursor
    | None -> false
  then Some (Rrbvec.length session.windows)
  else (
    let position = ref 0 in
    Rrbvec.find_map
      (fun window ->
         incr position;
         if String.equal window.id cursor then Some !position else None)
      session.windows)
;;

let pull_typed_changes session owner ~generation ~after ~limit =
  if generation<>session.generation then Error(Read.Resync_required "generationChanged") else
  let start=match after with None->Some 0|Some cursor->index_after session cursor in
  match start with
  |None->Error(Read.Resync_required "changeCursorUnavailable")
  |Some start->
    let available=Rrbvec.length session.windows-start in
    let count=min limit available in
    let windows=Rrbvec.subvec session.windows start(start+count) |> Option.get in
    let through=match Rrbvec.peek_back_opt windows with
      |Some window->window.id|None->Option.value after ~default:session.acknowledged_through in
    let items=Rrbvec.fold_right(fun(window:change_window) rest->Worker_pure_data.{id=window.id;
      predecessor=window.predecessor;successor=window.successor;block_uuids=window.block_uuids;
      page_uuids=window.page_uuids;structure_interests=window.structure_interests}::rest)windows [] in
    Ok(Read.For_worker.change_batch ~change_owner:owner ~generation ~from_exclusive:after ~through
      ~windows:items ~next:(if count<available then Some through else None))
;;

let observation_alive t slot = (not t.stopped) && (not slot.closing) && slot.current ()

let sample_observation ?snapshot t slot =
  Fun.protect
    ~finally:(fun () -> Option.iter Database.release_snapshot snapshot)
    (fun () ->
       match Hashtbl.find_opt t.databases slot.database_id with
       | None -> Error "Observation graph is no longer attached"
       | Some session ->
         if not (observation_alive t slot)
         then Error "Observation execution was retired"
         else (
           let Read.Read_query(budget,query)=slot.read in
           let owner=Read.For_worker.read_budget_owner budget in
           let response=Read.For_worker.answer budget query (read_typed ?snapshot
             ~release_snapshot:(Option.is_none snapshot) ~maximum_bytes:t.dependencies.config.response_budget_bytes
             ~changes:(pull_typed_changes session owner) ~on_enrichment_error:(fun()->()) session.database budget query) in
           if observation_alive t slot
           then Ok response
           else Error "Observation execution was retired"))
;;

let invalidate_observation t slot _change =
  if observation_alive t slot
  then (
    let next, epoch =
      Core.Observation_registry.advance
        t.observation_registry
        ~registration:slot.registration
        ~id:slot.logical_id
    in
    t.observation_registry <- next;
    Option.iter (fun epoch -> slot.notify ~epoch) epoch)
;;

let register_observation
      t
      ~registration
      ~id
      ~scope
      ~read
      ~current
      ~notify
  =
  if
    t.stopped
    || (not (current ()))
  then Error "Observation execution is not current"
  else (
    let next, decision =
      Core.Observation_registry.reserve
        t.observation_registry
        ~registration
        ~id
        ~scope
        ~read
    in
    t.observation_registry <- next;
    match decision with
    | Existing ->
      (match Hashtbl.find_opt t.observation_slots (registration, id) with
       | Some slot ->
         Eio.Promise.await slot.initial
       | None -> Error "Observation allocation is unavailable")
    | Retired | Mismatch | Full | Invalid -> Error "Observation registration was refused"
    | Start ->
      (match Hashtbl.find_opt t.attachments scope with
       | None ->
         ignore (release_observation t ~registration ~id ~scope);
         Error "Observation graph is no longer attached"
       | Some database_id ->
         let initial, initial_resolve = Eio.Promise.create () in
         let slot =
           { registration
           ; logical_id = id
           ; observation_scope = scope
           ; database_id
           ; read
           ; current
           ; notify
           ; initial
           ; initial_resolve
           ; subscription = None
           ; closing = false
           ; work = 0
           ; idle = Eio.Promise.create ()
           }
         in
         Hashtbl.add t.observation_slots (registration, id) slot;
         observation_work_start slot;
         let result = ref (Error "Observation registration interrupted") in
         Eio.Cancel.protect (fun () ->
           Fun.protect
             ~finally:(fun () ->
               if slot.closing
               then (
                 Option.iter Database.unlisten slot.subscription;
                 slot.subscription <- None);
               observation_work_finish slot;
               (match !result with
                | Error _ -> ignore (release_observation t ~registration ~id ~scope)
                | Ok _ -> ());
               ignore (Eio.Promise.try_resolve slot.initial_resolve !result : bool))
             (fun () ->
                (result
                 := try
                      match Hashtbl.find_opt t.databases database_id with
                      | None -> Error "Observation graph is no longer attached"
                      | Some session ->
                        (match Database.listen session.database with
                         | Error error -> Error (Logseq_db_worker_contract.Error.message (listen_error error))
                         | Ok (subscription, snapshot) ->
                           slot.subscription <- Some subscription;
                           (match sample_observation ~snapshot t slot with
                            | Error _ as error -> error
                            | Ok response ->
                              (match
                                 Database.activate_subscription
                                   subscription
                                   ~notify:(invalidate_observation t slot)
                               with
                               | Error error -> Error (Logseq_db_worker_contract.Error.message (listen_error error))
                               | Ok () -> Ok (0L, response))))
                    with
                    | error -> Error (Logseq_db_types.Failure_diagnostic.message
                        (exception_failure ~operation:"workerOperation" ~reason:"resourceFailed" error)));

                !result))))
;;
let refresh_observation t ~registration ~id ~scope =
  match Hashtbl.find_opt t.observation_slots (registration, id) with
  | None -> Error "Observation registration is not active"
  | Some slot ->
    let _, decision =
      Core.Observation_registry.reserve
        t.observation_registry
        ~registration
        ~id
        ~scope
        ~read:slot.read
    in
    if decision <> Core.Observation_registry.Existing
    then Error "Observation owner mismatch"
    else (
      let initial = Eio.Promise.await slot.initial in
      match initial with
      | Error _ as error -> error
      | Ok _ when not (observation_alive t slot) ->
        Error "Observation execution was retired"
      | Ok _ ->
        let next, epoch =
          Core.Observation_registry.advance t.observation_registry ~registration ~id
        in
        t.observation_registry <- next;
        (match epoch with
         | None -> Error "Observation epoch is unavailable"
         | Some epoch ->
           observation_work_start slot;
           Fun.protect
             ~finally:(fun () -> observation_work_finish slot)
             (fun () ->
                let outcome =
                  sample_observation t slot
                in
                match outcome with
                | Ok response
                  when Core.Observation_registry.current
                         t.observation_registry
                         ~registration
                         ~id
                         ~epoch -> Ok (epoch, response)
                | Ok _ -> Error "Observation read was superseded"
                | Error _ as error -> error)))
;;
let sync_result ?event ?(lifecycle = Core.Lifecycle_unchanged) () =
  Core.{ event; lifecycle }
;;

let attached_session t scope =
  Option.bind (Hashtbl.find_opt t.attachments scope) (Hashtbl.find_opt t.databases)
;;

let retire_changefeed t ~registration =
  Hashtbl.iter(fun _ session->session.changefeed<-Core.Changefeed_owner.retire session.changefeed ~registration) t.databases
;;
let execute_typed_read t session (Read.Read_query(budget,query) as read) =
  let owner=Read.For_worker.read_budget_owner budget in
  let registration=Read.For_worker.binding_serial(Read.For_worker.session_binding owner) in
  let execute : type a. a Read.query -> (a,Read.error)result = fun query ->
    if not(Read.matches_asset_scope owner session.graph_scope) then Error Read.Revoked_session
    else match Read.validate_query owner budget query with
    |Error error->Error error
    |Ok()->
      let changes ~generation ~after ~limit = pull_typed_changes session owner ~generation ~after ~limit in
      let perform ()=read_typed ~maximum_bytes:t.dependencies.config.response_budget_bytes ~changes
        ~on_enrichment_error:(fun()->report_current_graph t session.graph_scope "worker.readTagTitles")
        session.database budget query in
      match query with
      |Read.Changes _->
        let state,claimed=Core.Changefeed_owner.claim session.changefeed ~registration in
        session.changefeed<-state;
        if not claimed then Error(Read.Service_failed "Another registration still owns the changefeed") else
        (match Core.Changefeed_owner.pull state ~registration ~read with
         |Refused->Error(Read.Service_failed "The pending changefeed batch must be applied and acknowledged first")
         |Cached batch->Ok batch
         |Read->Result.bind(perform())(fun batch->
           match Core.Changefeed_owner.remember state ~registration ~read batch with
           |Ok next->session.changefeed<-next;Ok batch
           |Error message->Error(Read.Protocol_mismatch message)))
      |_->perform() in
  Read.For_worker.answer budget query (execute query)
;;
let acknowledge_change_batch t ~registration ~scope ~(batch:Read.change_batch) ~current =
  let owner=Read.change_batch_session batch in
  if t.stopped || not(current()) || not(Read.matches_asset_scope owner scope)
     || Read.For_worker.binding_serial(Read.For_worker.session_binding owner)<>registration
  then Error Read.Revoked_session else
  match reserve_writer t scope with
  |Error message->Error(Read.Service_failed message)
  |Ok job->Fun.protect ~finally:(fun()->finish_writer t job)(fun()->match attached_session t scope with
    |None->Error Read.Revoked_session
    |Some session->
      let state=session.changefeed in
      if batch.generation<>session.generation then Error(Read.Resync_required "generationChanged")
      else if Core.Changefeed_owner.needs_resync state then Error(Read.Resync_required "changeHistoryInvalidated")
      else if not(Core.Changefeed_owner.may_ack state ~registration ~generation:batch.generation ~through:batch.through)
      then Error(Read.Service_failed "The changefeed ACK is not backed by this owner's delivered batch")
      else match index_after session batch.through with
      |None->Error(Read.Resync_required "changeCursorUnavailable")
      |Some start->
        let removed=Rrbvec.subvec session.windows 0 start |> Option.get in
        let encoded_bytes=Rrbvec.fold_left(fun total window->total+window.encoded_bytes)0 removed in
        session.changefeed<-Core.Changefeed_owner.release_windows state ~count:start ~encoded_bytes;
        session.windows<-Rrbvec.subvec session.windows start(Rrbvec.length session.windows)|>Option.get;
        session.acknowledged_through<-batch.through;
        session.changefeed<-Core.Changefeed_owner.acknowledged session.changefeed ~registration
          ~generation:batch.generation ~through:batch.through;
        Ok(Read.For_worker.change_ack ~ack_owner:owner ~generation:batch.generation ~through:batch.through))
;;

let run_durable_mutation t ~(scope:Sync.graph_scope) ~intent ~current =
  let module Mutation=Logseq_db_worker_contract.Worker_pure_mutation in
  if not(mutation_owner_matches scope intent)then
    Mutation.Rejected(worker_error ~code:Invalid_request "Durable intent logical owner does not match")
  else if t.stopped || not(current())then Mutation.Unknown else
  match attached_session t scope with
  |None->Mutation.Unknown
  |Some session->
    let payload=Mutation.encode intent in
    let existing()=Database.find_local_intent session.database ~namespace:(Mutation.namespace intent)
      ~mutation_id:(Mutation.mutation_id intent)in
    let matching prepared=Database.local_intent_payload prepared=payload in
    let report error = if not t.stopped && current () then
      report_worker_error (report_current_graph t scope) error in
    let unknown error =
      let module D = Logseq_db_types.Failure_diagnostic in
      let detail=List.find_map(fun (detail:Logseq_db_worker_contract.Error.detail)->
        match detail.value with
        | Detail_string value when detail.name=D.detail_name -> D.decode value
        | _ -> None)(Logseq_db_worker_contract.Error.details error) in
      Mutation.Unknown_with_cause(Option.value detail
        ~default:(D.create ~operation:"commitLocal" ~reason:"persistenceFailed" ())) in
    let report_commit error =
      let error=local_commit_error error in report error; unknown error in
    let report_read error = match typed_read_error error with
      | Read.Db_error error -> report error | _ -> () in
    let reject error=Mutation.Rejected(local_commit_error error)in
    let prepare()=match existing()with
      |Error error->Error(report_commit error)
      |Ok(Some prepared)when matching prepared->Ok prepared
      |Ok(Some _)->Error(reject Overlay.Mutation_identity_conflict)
      |Ok None->
        let append_title=match intent with
          |Mutation.Append_intent append->
            (match Database.current_snapshot session.database with
             |Error error->report_read error;
                 Error(unknown(match typed_read_error error with Read.Db_error error->error
                   | _->worker_error ~code:Storage_busy "The mutation read failed."))
             |Ok snapshot->Fun.protect ~finally:(fun()->Database.release_snapshot snapshot)(fun()->
               match Database.graph_info snapshot with
               |Error error->report_read error;
                 Error(unknown(match typed_read_error error with Read.Db_error error->error
                   | _->worker_error ~code:Storage_busy "The mutation read failed."))
               |Ok info->Ok(Some(journal_append_title info.journal_title_format
                  (Logseq_db_worker_contract.Worker_pure_day.value(Mutation.append_parameters append).day)))))
          |Mutation.Mutation_intent _->Ok None in
        Result.bind append_title(fun append_title->
          let raw,mutation=local_mutation ?append_title intent in
          match parse_preconditions raw with
          |Error message->Error(Mutation.Rejected(worker_error ~code:Conflict message))
          |Ok expected->
            match Database.persist_local_intent session.database ~namespace:(Mutation.namespace intent)
              ~payload ~expected mutation with
            |Ok prepared->Ok prepared
            |Error(Overlay.Invalid_local_mutation _ as error)
            |Error(Overlay.Mutation_identity_conflict as error)->
              (match existing()with Ok(Some prepared)when matching prepared->Ok prepared|_->Error(reject error))
            |Error error->Error(report_commit error))in
    match prepare()with
    |Error outcome->outcome
    |Ok prepared->
      if t.stopped || not(current())then Mutation.Unknown else
      match Database.commit_local_intent session.database prepared with
      |Error error->
        let cause=report_commit error in
        (match Database.inspect_local_intent session.database prepared with
         | Ok(Database.Intent_rejected error)->reject error
         | Error error->ignore(report_commit error); cause
         | Ok _->cause)
      |Ok proof->
        (* A durable commit (including replay) must wake its own graph even if
           the caller registration retired while storage was committing. The
           scoped sync owner rejects retired graph/account generations. *)
        if not t.stopped then t.post(Core.Sync_event(Sync.Local_graph_outbox_changed scope));
        Mutation.Committed(commit_proof(Database.intent_commit_outcome proof))
;;

let durable_mutation t ~scope ~intent ~current =
  let module Wire=Logseq_db_worker_contract.Worker_pure_mutation in
  match reserve_writer t scope with
  |Error _->Wire.Unknown
  |Ok job->
    (* Reservation precedes any semaphore wait or fork. Once submitted, only the
       physical protected task releases it, even if its Service waiter cancels. *)
    let submitted=ref false and acquired=ref false in
    let promise,resolve=Eio.Promise.create() in
    Fun.protect
      ~finally:(fun()->if not !submitted then (
        if !acquired then Eio.Semaphore.release t.durable_slots;
        finish_writer t job))
      (fun()->
        Eio.Semaphore.acquire t.durable_slots;acquired:=true;
        Eio.Cancel.protect(fun()->
          t.dependencies.runtime.fork ~sw:t.sw(fun()->
            Fun.protect ~finally:(fun()->
              Eio.Semaphore.release t.durable_slots;finish_writer t job)
              (fun()->
                let outcome=try run_durable_mutation t ~scope ~intent ~current with
                  | Eio.Cancel.Cancelled _ -> Wire.Unknown
                  | error ->
                    let cause=exception_failure ~operation:"commitLocal" ~reason:"resourceFailed" error in
                    if not t.stopped && current () then publish_failure (report_current_graph t scope) cause;
                    Wire.Unknown_with_cause cause in
                ignore(Eio.Promise.try_resolve resolve outcome:bool)));
          submitted:=true);
        Eio.Promise.await promise)
;;

let confirm_mutation_unfenced t ~(scope:Sync.graph_scope) ~read:(Read.Read_query(budget,query) as read) ~intent ~original ~current =
  let module Wire=Logseq_db_worker_contract.Worker_pure_mutation in
  let fail message=Read.For_worker.answer budget query(Error(Read.Db_error
    (Logseq_db_worker_contract.Error.create ~code:Conflict ~message ~details:[]|>Result.get_ok)))in
  match mutation_owner_matches scope intent with
  |false->fail "Durable intent logical owner does not match"
  |true->
    let wire=intent in
    let payload=Wire.encode intent in
    if t.stopped || not(current())then fail "The confirmation presentation retired."else
    match attached_session t scope with
    |None->fail "The scoped database is no longer attached."
    |Some session->
      let target_matches=match Wire.readback_target wire,query with
        |`Page target,Read.Page{uuid;revision=None}->target=uuid
        |`Block target,Read.Block_summary{block;after=None}->target=block
        |_->false in
      if not target_matches then fail "The canonical readback target does not match the intent."else
      let checked=Result.bind(Database.find_local_intent session.database ~namespace:(Wire.namespace wire)
        ~mutation_id:(Wire.mutation_id wire))(function
        |None->Error Overlay.Mutation_identity_conflict
        |Some prepared when Database.local_intent_payload prepared<>payload->Error Overlay.Mutation_identity_conflict
        |Some prepared->Database.inspect_local_intent session.database prepared)in
      match checked with
      |Ok(Database.Intent_committed proof)->
        let commit=Database.intent_commit_outcome proof in
        let actual=Overlay.Generation.to_string commit.generation,
          Overlay.Projection_revision.to_string commit.before_projection_revision,
          Overlay.Projection_revision.to_string commit.after_projection_revision in
        if actual<>original || not(current())then fail "The original commit evidence does not match."else
        let answer=execute_typed_read t session read in
        if current()then answer else fail "The confirmation presentation retired during readback."
      |_->fail "No immutable original commit evidence is available."
;;
let confirm_mutation t ~scope ~read:(Read.Read_query(budget,query) as read) ~intent ~original ~current =
  match reserve_writer t scope with
  |Error message->Read.For_worker.answer budget query(Error(Read.Service_failed message))
  |Ok job->Fun.protect ~finally:(fun()->finish_writer t job)
    (fun()->confirm_mutation_unfenced t ~scope ~read ~intent ~original ~current)
;;

let recover_mutations_unfenced t ~(scope:Sync.graph_scope) ~after ~maximum_items ~maximum_bytes ~current =
  let module Wire=Logseq_db_worker_contract.Worker_pure_mutation in
  let fail error=Error(Logseq_db_worker_contract.Error.message(local_commit_error error)) in
  if maximum_items<=0 || maximum_items>256 || maximum_bytes<=0
     || maximum_bytes>Wire.maximum_recovery_bytes || Option.exists(fun after->after<=0L)after
  then Error "Invalid durable recovery budget or cursor"
  else if t.stopped || not(current()) then Error "Durable recovery authority retired"
  else match attached_session t scope with
  | None->Error "The scoped database is no longer attached."
  | Some session->
    let namespace=Wire.namespace_for_owner ~origin:scope.account.managed_sync_origin
      ~user:scope.account.user_id ~graph:scope.graph_id in
    (* Fetch one indexed row at a time: the existing cursor belongs to a full
       database page. This bounds resident payload bytes without guessing a row
       cursor or skipping a row that does not fit the caller's remaining budget. *)
    let rec loop cursor items =
      if t.stopped || not(current()) then Error "Durable recovery authority retired" else
      match Database.pending_local_intents session.database ~namespace ~after:cursor ~limit:1 with
      | Error error->fail error
      | Ok page->
        (match page.items with
         | []->Ok Wire.{items;next=None}
         | [prepared]->
           let intent=Database.local_intent_payload prepared in
           (match Wire.restore ~origin:scope.account.managed_sync_origin ~user:scope.account.user_id ~graph:scope.graph_id intent with
            | Error _->Error "Stored durable intent owner or payload is invalid"
            | Ok wire->
              (match Database.inspect_local_intent session.database prepared with
               | Error error->fail error
               | Ok resolution->
                 let outcome=match resolution with
                   | Database.Intent_pending->Wire.Unknown
                   | Intent_rejected error->Wire.Rejected(local_commit_error error)
                   | Intent_committed proof->Wire.Committed(commit_proof(Database.intent_commit_outcome proof)) in
                 let candidate=Wire.{items=Rrbvec.push_back items {intent=wire;outcome};next=page.next} in
                 if Wire.recovery_page_bytes candidate>maximum_bytes then
                   if Rrbvec.is_empty items then Error "A complete durable recovery item exceeds the byte budget"
                   else Ok Wire.{items;next=cursor}
                 else if candidate.next=None || Rrbvec.length candidate.items=maximum_items then Ok candidate
                 else loop candidate.next candidate.items))
         | _->Error "Durable recovery returned an invalid bounded page") in
    Result.bind(loop after Rrbvec.empty)(fun page->
      if not(current()) || t.stopped then Error "Durable recovery authority retired"
      else if Wire.recovery_page_bytes page>maximum_bytes then Error "Durable recovery envelope exceeds the byte budget"
      else Ok page)
;;

let recover_mutations t ~scope ~after ~maximum_items ~maximum_bytes ~current =
  with_writer t scope(fun()->recover_mutations_unfenced t ~scope ~after ~maximum_items ~maximum_bytes ~current)
;;

let acknowledge_mutation_unfenced t ~(scope:Sync.graph_scope) ~intent ~original ~current =
  let module Wire=Logseq_db_worker_contract.Worker_pure_mutation in
  let fail error=Error(Logseq_db_worker_contract.Error.message(local_commit_error error)) in
  match mutation_owner_matches scope intent with
  | false->Error "Durable intent owner or payload is invalid"
  | true->
    let wire=intent in
    let payload=Wire.encode intent in
    if t.stopped || not(current()) then Error "Durable acknowledgement authority retired" else
    match attached_session t scope with
    | None->Error "The scoped database is no longer attached."
    | Some session->
      (match Database.find_local_intent session.database ~namespace:(Wire.namespace wire) ~mutation_id:(Wire.mutation_id wire) with
       | Error error->fail error
       | Ok None->Error "No durable intent evidence is available"
       | Ok(Some prepared) when Database.local_intent_payload prepared<>payload->Error "Durable intent identity does not match"
       | Ok(Some prepared)->
         match Database.inspect_local_intent session.database prepared with
         | Error error->fail error
         | Ok resolution->
           if not(current()) then Error "Durable acknowledgement authority retired" else
           let acknowledged=match original,resolution with
             | None,Database.Intent_rejected _->Database.acknowledge_rejected_local_intent session.database prepared
             | Some expected,Intent_committed proof->
               let commit=Database.intent_commit_outcome proof in
               let actual=Overlay.Generation.to_string commit.generation,
                 Overlay.Projection_revision.to_string commit.before_projection_revision,
                 Overlay.Projection_revision.to_string commit.after_projection_revision in
               if expected=actual then Database.acknowledge_local_intent session.database proof
               else Error Overlay.Mutation_identity_conflict
             | _->Error(Overlay.Invalid_local_mutation "Intent has no matching settled acknowledgement proof") in
           match acknowledged with
           | Error error->fail error
           | Ok() when current() && not t.stopped->Ok()
           | Ok()->Error "Durable acknowledgement completed after authority retired")
;;

let acknowledge_mutation t ~scope ~intent ~original ~current =
  with_writer t scope(fun()->acknowledge_mutation_unfenced t ~scope ~intent ~original ~current)
;;

let protected_envelope (iv, ciphertext) =
  Transit_codec.to_string (Transit.Array [ Transit.Binary iv; Transit.Binary ciphertext ])
;;

let protect_request t key request =
  match key with
  | None -> Error (effect_error "The graph key is unavailable for protected values.")
  | Some key ->
    let plaintexts = Database.protection_plaintexts request in
    let raw = List.map snd plaintexts in
    (match encrypt_protected_values t key raw with
     | Error message -> Error (effect_error message)
     | Ok encrypted ->
       let encrypted =
         List.map2
           (fun (id, _) value -> id, protected_envelope value)
           plaintexts
           encrypted
       in
       Ok (request, encrypted))
;;

let unprotect_request t key request =
  match key with
  | None -> Error (effect_error "The graph key is unavailable for protected values.")
  | Some key ->
    let maximum = Logseq_db_types.Limits.maximum_sync_websocket_downlink_bytes in
    let limit_error () = Error (effect_error "Authoritative crypto byte limit exceeded") in
    let items = Database.unprotection_ciphertexts request in
    let rec within remaining = function
      | [] -> true
      | (_, ciphertext) :: rest ->
        let bytes = String.length ciphertext in
        bytes <= remaining && within (remaining - bytes) rest
    in
    let rec decrypt remaining reversed = function
      | [] -> Ok (request, List.rev reversed)
      | (id, ciphertext) :: rest ->
        (match decrypt_protected_value t key ciphertext with
         | Error message -> Error (effect_error message)
         | Ok plaintext ->
           let bytes = String.length plaintext in
           if bytes > remaining
           then limit_error ()
           else decrypt (remaining - bytes) ((id, plaintext) :: reversed) rest)
    in
    if within maximum items then decrypt maximum [] items else limit_error ()
;;

let authoritative_transition_error error =
  let module Error = Logseq_db_worker_contract.Error in
  let module Diagnostic = Logseq_db_types.Authoritative_diagnostic in
  let diagnostic =
    match error with
    | Overlay.Authoritative_decode_failed source -> Diagnostic.decode source
    | Overlay.Authoritative_integrity_failure source ->
      Some (Diagnostic.integrity_of_source source)
    | _ -> None
  in
  let bounded =
    match error with
    | Overlay.Authoritative_crypto_error e ->
      Some ("cryptoInvalid", crypto_result_reason e)
    | Authoritative_commit_persistence_failed s -> Some ("persistenceFailed", s)
    | Authoritative_commit_fatal_state s -> Some ("fatalState", s)
    | _ -> None
  in
  let code, category, message =
    match error with
    | Overlay.Authoritative_database_closed ->
      ( Error.Closed_session
      , "authoritativeDatabaseClosed"
      , "Authoritative database is closed." )
    | Overlay.Authoritative_sync_token_conflict ->
      ( Error.Conflict
      , "authoritativeSyncTokenConflict"
      , "Authoritative sync version changed." )
    | Overlay.Authoritative_cursor_discontinuous ->
      ( Error.Ambiguous_sync_state
      , "authoritativeCursorDiscontinuous"
      , "Authoritative transaction cursors are not continuous." )
    | Overlay.Authoritative_checksum_mismatch ->
      ( Error.Ambiguous_sync_state
      , "authoritativeChecksumMismatch"
      , "Authoritative checksum does not match." )
    | Overlay.Authoritative_crypto_required ->
      ( Error.Invalid_request
      , "authoritativeCryptoRequired"
      , "Authoritative transition requires decrypted values." )
    | Overlay.Authoritative_crypto_unexpected ->
      ( Error.Invalid_request
      , "authoritativeCryptoUnexpected"
      , "Authoritative transition received unexpected decrypted values." )
    | Overlay.Authoritative_crypto_error _ ->
      ( Error.Unsupported_value
      , "authoritativeCryptoInvalid"
      , "Authoritative decrypted values are invalid." )
    | Overlay.Authoritative_decode_failed _ ->
      ( Error.Unsupported_semantics
      , "authoritativeDecodeFailed"
      , Option.fold
          ~none:"Authoritative transaction format is unsupported."
          ~some:Diagnostic.message
          diagnostic )
    | Overlay.Authoritative_origin_unresolved ->
      ( Error.Ambiguous_sync_state
      , "authoritativeOriginUnresolved"
      , "Authoritative transaction origin is unresolved." )
    | Overlay.Authoritative_preparation_consumed ->
      ( Error.Invalid_request
      , "authoritativePreparationConsumed"
      , "Authoritative preparation was already consumed." )
    | Overlay.Authoritative_prepare_busy ->
      Error.Storage_busy, "authoritativePrepareBusy", "Authoritative preparation is busy."
    | Overlay.Authoritative_integrity_failure _ ->
      ( Error.Ambiguous_sync_state
      , "authoritativeIntegrityFailure"
      , Option.fold
          ~none:"Authoritative integrity validation failed."
          ~some:Diagnostic.message
          diagnostic )
    | Overlay.Authoritative_commit_database_closed ->
      ( Error.Closed_session
      , "authoritativeCommitDatabaseClosed"
      , "Authoritative database closed before commit." )
    | Overlay.Authoritative_commit_token_conflict ->
      ( Error.Conflict
      , "authoritativeCommitTokenConflict"
      , "Authoritative sync version changed before commit." )
    | Overlay.Authoritative_commit_generation_invalidated ->
      ( Error.Conflict
      , "authoritativeCommitGenerationInvalidated"
      , "Authoritative database generation changed before commit." )
    | Overlay.Authoritative_commit_busy ->
      Error.Storage_busy, "authoritativeCommitBusy", "Authoritative commit is busy."
    | Overlay.Authoritative_commit_persistence_failed _ ->
      ( Error.Ambiguous_sync_state
      , "authoritativeCommitPersistenceFailed"
      , "Authoritative commit could not be persisted." )
    | Overlay.Authoritative_commit_fatal_state _ ->
      ( Error.Closed_session
      , "authoritativeCommitFatalState"
      , "Authoritative storage requires recovery." )
  in
  let bounded =
    Option.map
      (fun (reason, source) ->
         Logseq_db_types.Failure_diagnostic.of_source
           ~operation:"applyAuthoritative"
           ~reason
           source)
      bounded
  in
  let message =
    Option.fold ~none:message ~some:Logseq_db_types.Failure_diagnostic.message bounded
  in
  let origin =
    Error.create_cause
      ~component:Error.Managed_sync
      ~operation:"applyAuthoritative"
      ~code:(Some category)
      ~message
    |> Result.get_ok
  in
  let details =
    match diagnostic with
    | None -> []
    | Some detail ->
      [ Error.
          { name = Diagnostic.detail_name
          ; value = Detail_string (Diagnostic.encode detail)
          }
      ]
  in
  let details =
    details
    @ Option.fold
        ~none:[]
        ~some:(fun value ->
          let module D = Logseq_db_types.Failure_diagnostic in
          [ Error.{ name = D.detail_name; value = Detail_string (D.encode value) } ])
        bounded
  in
  Error.create_with_origin ~code ~message ~details ~origin |> Result.get_ok
;;

let deletion_authorized t (request : Sync.mirror_deletion) =
  match t.latest_snapshot with
  | Some snapshot ->
    snapshot.startup.authenticated
    && snapshot.startup.account_generation = request.account.account_generation
    && snapshot.selected_graph <> Some request.graph_id
    && snapshot.local_deletion = Some (Sync.Deletion_in_progress Sync.Deleting_mirror)
    && Authorized_graphs.mem (Graph.Uuid.to_string request.graph_id) t.authorized_graphs
  | None -> false
;;

let deletion_current t request =
  (not t.stopped) && t.deletion_owner = Some request && deletion_authorized t request
;;

let report_asset_diagnostic t ~scope ~operation ~request_operation detail =
  let module D = Logseq_db_types.Failure_diagnostic in
  let current = current_graph_scope t scope ||
    Option.fold ~none:false ~some:(fun request ->
      deletion_current t request && request.account=scope.Sync.account
      && request.graph_id=scope.graph_id) t.deletion_owner in
  match Hashtbl.find_opt t.asset_waiters request_operation with
  | Some waiter when current && waiter.request.scope=scope
      && not waiter.accepted && waiter.delivered=None && D.operation detail=operation ->
    waiter.diagnostic <- Some detail
  | Some _ | None -> ()
;;

let sync_retirement_directory path =
  let fd = Unix.openfile path [Unix.O_RDONLY] 0 in
  Fun.protect ~finally:(fun () -> Unix.close fd) (fun () -> Unix.fsync fd)
;;

let rec make_retirement_directory path =
  match Unix.lstat path with
  | { st_kind = Unix.S_DIR; _ } -> ()
  | _ -> failwith "Local retirement path is not a physical directory"
  | exception Unix.Unix_error (Unix.ENOENT, _, _) ->
    make_retirement_directory (Filename.dirname path);
    Unix.mkdir path 0o700; sync_retirement_directory (Filename.dirname path)
;;

let local_retirement_directory t (scope : Sync.graph_scope) =
  Filename.concat (local_retirement_account_directory t scope.account)
    (Graph.Uuid.to_string scope.graph_id)
;;

let fresh_retirement () =
  let bytes = In_channel.with_open_bin "/dev/urandom" (fun input -> really_input_string input 16) in
  let hex = String.concat "" (List.init 16 (fun n -> Printf.sprintf "%02x" (Char.code bytes.[n]))) in
  Sync.retirement_id_of_string (Printf.sprintf "%s-%s-4%s-8%s-%s"
    (String.sub hex 0 8) (String.sub hex 8 4) (String.sub hex 13 3)
    (String.sub hex 17 3) (String.sub hex 20 12)) |> Result.get_ok
;;

let write_local_retirement path expected captured =
  let json = `Assoc ["version",`Int 1
    ; "expected", `String (Overlay.Mirror_generation.to_string expected)
    ; "uploads", Logseq_db_storage.Asset_upload_store.captured_graph_to_yojson captured] |> Yojson.Safe.to_string in
  let temporary = path ^ ".part" in
  let fd = Unix.openfile temporary [Unix.O_WRONLY;Unix.O_CREAT;Unix.O_TRUNC] 0o600 in
  Fun.protect ~finally:(fun () -> Unix.close fd) (fun () ->
       let rec write offset =
         if offset < String.length json
         then (
      let n = Unix.write_substring fd json offset (String.length json-offset) in
           if n = 0
           then failwith "retirement journal write stalled"
           else write (offset + n))
       in
    write 0; Unix.fsync fd);
  Unix.rename temporary path; sync_retirement_directory (Filename.dirname path)
;;

let remove_local_retirement path =
  Unix.unlink path; sync_retirement_directory (Filename.dirname path)
;;

let mirror_deletion_detail = function
  | Overlay.Mirror_delete_busy -> failure_detail ~operation:"deleteMirror" ~reason:"busy" ()
  | Mirror_delete_stale -> failure_detail ~operation:"deleteMirror" ~reason:"attachmentStale" ()
  | Mirror_delete_failed source -> failure_detail ~source ~operation:"deleteMirror" ~reason:"deleteFailed" ()
;;

let finish_local_retirement ?(on_diagnostic = fun _ -> ()) t scope deletion captured ~commit =
  let ( let* ) = Result.bind in
  let* () = if commit then
    with_upload_store t (fun db -> Logseq_db_storage.Asset_upload_store.delete_captured_graph db captured)
    |> Result.map_error (fun source ->
      on_diagnostic (failure_detail ~source ~operation:"deleteMirror" ~reason:"persistenceFailed" ()); source)
    else Ok () in
  asset_unit ~on_failure:(fun failure ->
    if Sync.asset_failure_kind failure <> Sync.Asset_cancelled then on_diagnostic (asset_failure_detail ~operation:"deleteMirror" failure))
    ~on_diagnostic:(fun detail ->
      let module D = Logseq_db_types.Failure_diagnostic in
      on_diagnostic (D.of_source ~operation:"deleteMirror" ~reason:"cleanupFailed" (D.encode detail))) t ~scope
    (if commit then Sync.Commit_graph_asset_deletion deletion else Sync.Cancel_graph_asset_deletion deletion)
;;

let recover_local_retirements ?on_diagnostic t (scope : Sync.graph_scope) =
  let report = Option.value on_diagnostic ~default:(fun detail ->
    publish_failure (report_current_graph t scope) detail) in
  let ( let* ) = Result.bind in
  let directory = local_retirement_directory t scope in
  if not (Sys.file_exists directory) then Ok () else
  Array.fold_left (fun result name ->
    let* () = result in
         if not (Filename.check_suffix name ".json")
         then Ok ()
         else (
    try
      let journal_path = Filename.concat directory name in
      let retirement = String.sub name 0 (String.length name - 5) |> Sync.retirement_id_of_string |> Result.get_ok in
      let open Yojson.Safe.Util in
      let json = Yojson.Safe.from_file journal_path in
      if json |> member "version" |> to_int <> 1 then failwith "Unsupported retirement journal";
      let expected = json |> member "expected" |> to_string |> Overlay.Mirror_generation.of_string |> Result.get_ok in
      let captured = json |> member "uploads" |> Logseq_db_storage.Asset_upload_store.captured_graph_of_yojson |> Result.get_ok in
      if not (Logseq_db_storage.Asset_upload_store.captured_graph_matches captured
        ~namespace:(Logseq_db_worker_contract.Worker_pure_mutation.namespace_for_owner ~origin:scope.account.managed_sync_origin ~user:scope.account.user_id ~graph:scope.graph_id)
        ~origin:(Uri.to_string scope.account.managed_sync_origin) ~account:scope.account.user_id ~graph:scope.graph_id)
      then failwith "Retirement journal account mismatch";
      let* prepared, generation = Database.prepare_mirror_deletion
        ~application_support_directory:t.dependencies.config.application_support_directory
        ~graph_id:scope.graph_id ~retirement
               |> Result.map_error (fun error ->
                 report (mirror_deletion_detail error);
                 "Retirement recovery is blocked by mirror ownership or an unknown \
                  commit state.")
             in
      Fun.protect ~finally:(fun () -> Database.cancel_mirror_deletion prepared) (fun () ->
        let committed = Database.mirror_deletion_committed prepared in
        let original = Overlay.Mirror_generation.equal generation expected in
                  if (not committed) && not original
                  then (
                    report (failure_detail ~operation:"deleteMirror" ~reason:"ownershipConflict" ());
                    Error
                      "Retirement recovery conflict; the captured resources were \
                       preserved.")
                  else (
          let deletion = Sync.asset_deletion_reference ~scope ~retirement in
                    let* () =
                      finish_local_retirement ~on_diagnostic:report t scope deletion captured ~commit:committed
                    in
                    if committed
                    then (
                      try remove_local_retirement journal_path with
                      | error ->
                        report (exception_failure ~operation:"deleteMirror" ~reason:"cleanupFailed" error);
                        report_warning "journal: phase=retirement operation=removeCoordinatorJournal code=cleanupPending\n")
                    else remove_local_retirement journal_path;
                    Ok ()))
           with
           | error ->
             report (exception_failure ~operation:"deleteMirror" ~reason:"restoreFailed" error);
             Error "Local copy recovery is incomplete; its resources were preserved."))
      (Ok ())
      (try Sys.readdir directory with error ->
        report (exception_failure ~operation:"deleteMirror" ~reason:"restoreFailed" error);
        raise error)
;;

let prepare_host_copy t ~registration ~handoff_id ~(owner:Sync.account_scope) ~graph_id =
  match t.host_copy with
  |Some copy when copy.copy_bound=None && copy.copy_registration=registration
      && copy.copy_graph=graph_id && copy.copy_owner.user_id=owner.user_id
      && Uri.equal copy.copy_owner.managed_sync_origin owner.managed_sync_origin
      && copy.copy_owner.account_generation=owner.account_generation
      && copy.copy_owner.lifecycle_generation=owner.lifecycle_generation->
    copy.copy_handoff<-handoff_id;Ok copy.copy_generation
  |Some _->Error "Another host change still owns the exclusive local copy."
  |None->
    let scope:Sync.graph_scope={account=owner;graph_id;graph_generation=0} in
    Result.bind(with_staging_lock t(fun()->recover_local_retirements t scope))(fun()->
      let retirement=fresh_retirement() in
      Database.prepare_mirror_deletion
        ~application_support_directory:t.dependencies.config.application_support_directory ~graph_id ~retirement
      |> Result.map_error(fun _->"The local copy is still in use or changed during handoff.")
      |> Result.map(fun(prepared,generation)->
        t.host_copy<-Some{copy_handoff=handoff_id;copy_registration=registration;copy_owner=owner;copy_graph=graph_id;copy_retirement=retirement;copy_preparation=prepared;copy_generation=generation;copy_bound=None};generation))
;;
let bind_host_copy t ~handoff_id (request:Sync.mirror_deletion)=
  match t.host_copy with
  |Some copy when copy.copy_handoff=handoff_id && copy.copy_bound=None
     && copy.copy_graph=request.graph_id && copy.copy_owner.user_id=request.account.user_id
     && Uri.equal copy.copy_owner.managed_sync_origin request.account.managed_sync_origin
     && copy.copy_owner.account_generation=request.account.account_generation->copy.copy_bound<-Some request;Ok()
  |_->Error(effect_error "The deletion does not own this exact prepared host copy.")
;;
let release_host_copy t ~registration =match t.host_copy with
  |None->Ok()
  |Some copy when copy.copy_registration<>registration->Error "The local-copy release owner does not match its registration."
  |Some copy->Result.map(fun()->t.host_copy<-None)(Database.cancel_mirror_deletion_checked copy.copy_preparation)
;;

let handle_sync_worker_effect t = function
  | Sync.Inspect_mirror request ->
    let t0 = Unix.gettimeofday () in
    let recovery = with_staging_lock t (fun () -> recover_local_retirements t request.scope) in
    let t1 = Unix.gettimeofday () in
    (match recovery with
     | Error message -> Error (effect_error message)
     | Ok () ->
       (match
       Database.inspect_mirror
         ~application_support_directory:
           t.dependencies.config.application_support_directory
         ~graph_id:request.graph.graph_id
     with
     | Error error -> Error (mirror_error error)
     | Ok inspection ->
       let t2 = Unix.gettimeofday () in
       Hashtbl.replace
         t.inspections
         (Graph.Uuid.to_string request.graph.graph_id)
         inspection;
       let presence_label, event =
         match Database.mirror_presence inspection with
         | Overlay.Absent _ -> "absent", Sync.Mirror_inspected (Mirror_absent request.scope)
         | Available _ -> "available", Sync.Mirror_inspected (Mirror_available request)
       in
       (try
          Printf.eprintf
            "journal-startup: {\"stage\":\"worker.inspect_mirror\",\"presence\":%S,\"recover_ms\":%.2f,\"inspect_ms\":%.2f,\"total_ms\":%.2f}\n%!"
            presence_label
            ((t1 -. t0) *. 1000.)
            ((t2 -. t1) *. 1000.)
            ((t2 -. t0) *. 1000.)
        with Sys_error _ -> ());
       Ok (sync_result ~event ())))
  | Activate_snapshot request ->
    let key = Graph.Uuid.to_string (Sync.snapshot_activation_scope request).graph_id in
    (match Hashtbl.find_opt t.inspections key with
     | None -> Error (effect_error "The snapshot mirror inspection is stale.")
     | Some inspection ->
       let cursor = (Sync.snapshot_activation_cursor request) in
       (match
          Database.prepare_snapshot_activation
            t.dependencies.overlay
            inspection
            ~path:(Sync.staged_artifact_path (Sync.snapshot_activation_artifact request))
            ~applied_server_cursor:cursor
            ~expected_checksum:None
            ~expected_rows:(Sync.staged_artifact_expected_rows (Sync.snapshot_activation_artifact request))
        with
        | Error error -> Error (snapshot_activation_error error)
        | Ok prepared ->
          Fun.protect
            ~finally:(fun () -> Database.cancel_snapshot_activation prepared)
            (fun () ->
               let rec supply () =
                 match Database.next_snapshot_unprotection_batch prepared with
                 | Error error -> Error (snapshot_activation_error error)
                 | Ok None -> Ok ()
                 | Ok (Some crypto_request) ->
                   let ciphertexts = Database.unprotection_ciphertexts crypto_request in
                   let plaintexts =
                     match (Sync.snapshot_activation_key request) with
                     | None -> Ok ciphertexts
                     | Some graph_key ->
                       let rec decrypt reversed = function
                         | [] -> Ok (List.rev reversed)
                         | (id, ciphertext) :: rest ->
                           (match decrypt_protected_value t graph_key ciphertext with
                            | Error message -> Error message
                            | Ok plaintext -> decrypt ((id, plaintext) :: reversed) rest)
                       in
                       decrypt [] ciphertexts
                   in
                   (match plaintexts with
                    | Error message -> Error (effect_error message)
                    | Ok plaintexts ->
                      (match
                         Database.supply_snapshot_unprotection_batch
                           prepared
                           ~request:crypto_request
                           ~plaintexts
                       with
                       | Error error -> Error (snapshot_activation_error error)
                       | Ok () -> supply ()))
               in
               match supply () with
               | Error error -> Error error
               | Ok () ->
                 (match Database.commit_snapshot_activation prepared with
                  | Error error -> Error (snapshot_activation_error error)
                  | Ok inspection ->
                    Hashtbl.replace t.inspections key inspection;
                    Ok
                      (sync_result
                         ~event:(Sync.Snapshot_activated (Sync.snapshot_activation_completed request))
                         ())))))
  | Delete_mirror request ->
    let ( let* ) = Result.bind in
    let current () = deletion_current t request in
    let report detail =
      if current () then publish_failure
        (fun signal -> t.dependencies.publish (Core.Diagnostic signal)) detail in
    let scope : Sync.graph_scope = {account=request.account;graph_id=request.graph_id;graph_generation=0} in
    let result = try
      let* () = if current () then Ok () else Error "The graph account is no longer current." in
      let* () = match Hashtbl.fold (fun (actual:Sync.graph_scope) _ found -> found || actual.graph_id=request.graph_id) t.attachments false with
        | true ->
          report (failure_detail ~operation:"deleteMirror" ~reason:"busy" ());
          Error "Switch to another graph before deleting."
        | false -> Ok () in
      let* () = with_staging_lock t (fun () -> recover_local_retirements ~on_diagnostic:report t scope) in
      (* A consumed host receipt supplies this original exclusive handle. Never
         reacquire its namespace and accidentally compete with our own owner. *)
      let* retirement,prepared,expected,host_owned=match t.host_copy with
        |Some copy when copy.copy_bound=Some request->Ok(copy.copy_retirement,copy.copy_preparation,copy.copy_generation,true)
        |Some _->Error "The local copy belongs to another host handoff."
        |None->
          let retirement=fresh_retirement() in
          Database.prepare_mirror_deletion
            ~application_support_directory:t.dependencies.config.application_support_directory
            ~graph_id:request.graph_id ~retirement
          |> Result.map_error(fun error->report(mirror_deletion_detail error);
            "The local copy is still in use or changed. Refresh and try again.")
          |> Result.map(fun(prepared,expected)->retirement,prepared,expected,false) in
      Fun.protect ~finally:(fun () ->if not host_owned then Database.cancel_mirror_deletion prepared) (fun () ->
        let same_target (actual : Sync.graph_scope) = actual.graph_id=scope.graph_id
          && actual.account.user_id=scope.account.user_id
          && Uri.equal actual.account.managed_sync_origin scope.account.managed_sync_origin in
        Hashtbl.iter (fun (ticket : Upload.ticket) resolve ->
          if same_target ticket.scope then ignore (Eio.Promise.try_resolve resolve () : bool)) t.upload_operations;
        let rec drain attempts =
          if not (current ()) then Error "The graph account is no longer current."
          else if not (Hashtbl.fold (fun (ticket : Upload.ticket) _ busy -> busy || same_target ticket.scope) t.upload_operations false)
          then Ok ()
          else if attempts=0 then (
            report (failure_detail ~operation:"deleteMirror" ~reason:"busy" ());
            Error "The local copy is still in use. Try again.")
          else (t.dependencies.runtime.sleep 0.005; drain (attempts-1)) in
        let* () = drain 1000 in
        with_staging_lock t (fun () ->
          let* () = if current () then Ok () else Error "The graph account is no longer current." in
          let* captured = with_upload_store t (fun db -> Logseq_db_storage.Asset_upload_store.capture_graph db
            ~namespace:(Logseq_db_worker_contract.Worker_pure_mutation.namespace_for_owner ~origin:request.account.managed_sync_origin ~user:request.account.user_id ~graph:request.graph_id)
            ~origin:(Uri.to_string request.account.managed_sync_origin) ~account:request.account.user_id ~graph:request.graph_id)
            |> Result.map_error (fun source ->
              report (failure_detail ~source ~operation:"deleteMirror" ~reason:"persistenceFailed" ()); source) in
          let directory = local_retirement_directory t scope in
          make_retirement_directory directory;
          let path = Filename.concat directory (Sync.retirement_id_to_string retirement ^ ".json") in
          write_local_retirement path expected captured;
          let deletion = Sync.asset_deletion_reference ~scope ~retirement in
          let committed = ref false in
          let abort () =
                 if not !committed
                 then (
              match finish_local_retirement ~on_diagnostic:report t scope deletion captured ~commit:false with
              | Ok () -> remove_local_retirement path
                   | Error _ -> report_warning "journal: phase=retirement operation=abortLocalRetirement code=cleanupPending\n")
               in
          Fun.protect ~finally:abort (fun () ->
            let* () = match asset_call t ~scope (Sync.Prepare_graph_asset_deletion retirement) with
              | Ok (Sync.Asset_deletion_prepared actual) when actual=deletion -> Ok ()
              | Error error ->
                if Sync.asset_failure_kind error <> Sync.Asset_cancelled then report (asset_failure_detail ~operation:"deleteMirror" error);
                Error (asset_failure_message error)
              | _ ->
                report (failure_detail ~source:"Unexpected attachment retirement response." ~operation:"deleteMirror" ~reason:"invalidContent" ());
                Error "Unexpected attachment retirement response." in
            let* () = if current () then Ok () else Error "The graph account is no longer current." in
            let* _ = Database.commit_mirror_deletion prepared
              |> Result.map_error (fun error ->
                report (mirror_deletion_detail error);
                "Local deletion did not commit; its resources were preserved.") in
            committed := true;
            let report_code code =
              if not t.stopped && current () then t.dependencies.publish (Core.Diagnostic code) in
            if not (Database.mirror_deletion_committed prepared)
            then report_code "worker.confirmMirrorRetirement";
            (* The mirror receipt is the durable commit authority. Cleanup failure
               retains this coordinator journal for exact replay, not a broad sweep. *)
            (try
                    if Database.mirror_deletion_committed prepared
                    then (
                 match finish_local_retirement ~on_diagnostic:report t scope deletion captured ~commit:true with
                 | Ok () -> remove_local_retirement path
                      | Error _ -> report_code "worker.finishLocalRetirement")
                  with
                  | error ->
                    let detail = exception_failure ~operation:"deleteMirror" ~reason:"cleanupFailed" error in
                    if current () then publish_failure
                      (fun signal -> t.dependencies.publish (Core.Diagnostic signal)) detail;
                    report_code "worker.finishLocalRetirement");
            Hashtbl.remove t.inspections (Graph.Uuid.to_string request.graph_id);
            Ok ())))
      with
      | Eio.Cancel.Cancelled _ as cancelled -> raise cancelled
      | error ->
        report (exception_failure ~operation:"deleteMirror" ~reason:"deleteFailed" error);
        Error "The local copy could not be deleted. Check available storage and try again."
    in
    Ok (sync_result ~event:(Sync.Mirror_deleted (request, result)) ())
  | Attach_graph request ->
    let t0 = Unix.gettimeofday () in
    (match t.latest_snapshot with
     | Some snapshot when snapshot.resident_graphs<>[] -> ()
     | _ -> ignore (close_attached t));
    let key = Graph.Uuid.to_string request.graph.graph_id in
    (match Hashtbl.find_opt t.inspections key with
     | None -> Error (effect_error "The graph attachment inspection is stale.")
     | Some inspection ->
       let t_open_start = Unix.gettimeofday () in
       (match
          Database.open_ ~sw:t.sw t.dependencies.overlay inspection ~graph_name:request.graph.name
        with
        | Error error -> Error (open_error error)
        | Ok database ->
          let t_open_end = Unix.gettimeofday () in
          (match Database.listen database with
           | Error error ->
             ignore (Database.close database);
             Error (listen_error error)
           | Ok (subscription, predecessor) ->
             let version = Database.snapshot_version predecessor in
             Database.release_snapshot predecessor;
             let database_id = "managed-" ^ Int64.to_string t.next_database_id in
             t.next_database_id <- Int64.succ t.next_database_id;
             let session =
               { graph_scope = request.scope
               ; database
               ; subscription
               ; generation = Overlay.Generation.to_string version.generation
               ; next_window = 1
               ; acknowledged_through = "change-window:v1:0"
               ; windows = Rrbvec.empty
               ; changefeed=Core.Changefeed_owner.empty
               }
             in
             Hashtbl.replace t.databases database_id session;
             Hashtbl.replace t.attachments request.scope database_id;
             t.attached <- Some (database_id, request.scope);
             (match
                Database.activate_subscription subscription ~notify:(fun change ->
                  publish_projection_change t session change)
              with
              | Error error ->
                ignore (close_database_by_id t database_id);
                Error (listen_error error)
              | Ok () ->
                let t_listen_end = Unix.gettimeofday () in
                let sync = Database.inspect_sync database in
                let t_sync_end = Unix.gettimeofday () in
                let opened =
                  Core.database_opened ~database_id ~graph_id:request.graph.graph_id
                in
                (match sync with
                 | Error error ->
                   ignore (close_database_by_id t database_id);
                   Error (sync_read_error error)
                 | Ok sync ->
                   (try
                      Printf.eprintf
                        "journal-startup: {\"stage\":\"worker.attach_graph\",\"open_ms\":%.2f,\"listen_ms\":%.2f,\"inspect_sync_ms\":%.2f,\"total_ms\":%.2f}\n%!"
                        ((t_open_end -. t_open_start) *. 1000.)
                        ((t_listen_end -. t_open_end) *. 1000.)
                        ((t_sync_end -. t_listen_end) *. 1000.)
                        ((t_sync_end -. t0) *. 1000.)
                    with Sys_error _ -> ());
                   Ok
                     (sync_result
                        ~event:(Sync.Graph_attached { scope = request.scope; sync })
                        ~lifecycle:
                          (Core.Lifecycle_opened (opened, request.scope.graph_generation))
                        ()))))))
  | Detach_graph scope ->
    let closed =
      match Hashtbl.find_opt t.attachments scope with
      | Some database_id -> close_database_by_id ~scope t database_id
      | None -> Ok ()
    in
    Result.map
      (fun () ->
         sync_result
           ~event:(Sync.Graph_detached (scope, Ok ()))
           ~lifecycle:(Core.Lifecycle_closed scope.graph_generation)
           ())
      closed
  | Reset_managed_account account ->
    let owned=Hashtbl.fold (fun (scope:Sync.graph_scope) id result ->
      if scope.account.user_id=account.user_id && scope.account.managed_sync_origin=account.managed_sync_origin
         && scope.account.account_generation=account.account_generation then (scope,id)::result else result) t.attachments [] in
    let closed = List.fold_left (fun result (scope,id) ->
      let next = try close_database_by_id ~scope t id with
        | Eio.Cancel.Cancelled _ as cancelled -> raise cancelled
        | error ->
          let detail=exception_failure ~operation:"closeDatabase" ~reason:"closeFailed" error in
          Error (diagnostic_error ~operation:"closeDatabase" ~reason:"closeFailed"
            ~source:(Logseq_db_types.Failure_diagnostic.encode detail) ()) in
      (match next with
       | Ok () -> ()
       | Error error -> report_worker_error
           (fun signal -> t.dependencies.publish (Core.Diagnostic signal)) error);
      match result with Error _ -> result | Ok () -> next) (Ok ()) owned in
    Result.map (fun () -> sync_result ()) closed
  | Inspect_sync scope ->
    (match attached_session t scope with
     | None -> Error (effect_error "The overlay database is unavailable.")
     | Some session ->
       (match Database.inspect_sync session.database with
        | Error error -> Error (sync_read_error error)
        | Ok sync -> Ok (sync_result ~event:(Sync.Sync_inspected { scope; sync }) ())))
  | Apply_outbox_transition request ->
    (match attached_session t request.scope with
     | None -> Error (effect_error "The overlay database is unavailable.")
     | Some session ->
       let failed error =
         match error with
         | Overlay.Outbox_sync_token_conflict | Outbox_commit_token_conflict
         | Outbox_crypto_error Overlay.Crypto_result_stale ->
           (* These failures precede persistence. A newer observed revision, not
              the error text alone, is required before asking policy to replan. *)
           (match Database.inspect_sync session.database with
            | Ok sync when not(Overlay.sync_token_equal request.expected(Overlay.sync_view_token sync))->
              Ok(sync_result ~event:(Sync.Outbox_transition_superseded{request;sync})())
            | Ok _ | Error _ -> Error(outbox_transition_error error))
         | _ -> Error(outbox_transition_error error) in
       (match
          Database.begin_outbox_transition
            session.database
            ~expected:request.expected
            request.transition
        with
        | Error error -> failed error
        | Ok (prepared, crypto) ->
          let encrypted =
            match crypto with
            | None -> Ok None
            | Some crypto -> Result.map Option.some (protect_request t request.key crypto)
          in
          (match encrypted with
           | Error error -> Error error
           | Ok encrypted ->
             (match
                Database.apply_outbox_transition session.database prepared ~encrypted
              with
              | Error error -> failed error
              | Ok commit ->
                (match Database.inspect_sync session.database with
                 | Error error -> Error (sync_read_error error)
                 | Ok sync ->
                   Ok
                     (sync_result
                        ~event:
                          (Sync.Outbox_transition_applied { request; commit; sync })
                        ()))))))
  | Apply_authoritative_batch request ->
    (match attached_session t request.scope.graph with
     | None -> Error (effect_error "The overlay database is unavailable.")
     | Some session ->
       (match Database.inspect_sync session.database with
        | Error error -> Error (sync_read_error error)
        | Ok sync ->
          (match
             Database.begin_authoritative
               session.database
               ~expected:(Overlay.sync_view_token sync)
               request.input
           with
           | Error error -> Error (authoritative_transition_error error)
           | Ok (prepared, crypto) ->
             let decrypted =
               match crypto with
               | None -> Ok None
               | Some crypto ->
                 Result.map Option.some (unprotect_request t request.key crypto)
             in
             (match decrypted with
              | Error error -> Error error
              | Ok decrypted ->
                (match
                   Database.apply_authoritative session.database prepared ~decrypted
                 with
                 | Error error ->
                   Error (authoritative_transition_error error)
                 | Ok (Database.Authoritative_deferred defer) ->
                   Ok
                     (sync_result
                        ~event:
                          (Sync.Authoritative_batch_deferred
                             { request; defer })
                        ())
                 | Ok (Authoritative_applied commit) ->
                   (match Database.inspect_sync session.database with
                    | Error error -> Error (sync_read_error error)
                    | Ok sync ->
                      Ok
                        (sync_result
                           ~event:
                             (Sync.Authoritative_batch_applied
                                { request; commit; sync })
                           ())))))))
;;

let run_request t (type a) (request : a Core.runner_request)
  : (a, Core.effect_error) result
  =
  match request with
  | Core.Execute_request { database; read } ->
    (match Hashtbl.find_opt t.databases (Core.database_handle_id database) with
     | None -> Error (effect_error "The overlay database is unavailable.")
     | Some session -> Ok(execute_typed_read t session read))
  | Close_database database -> close_database_by_id t (Core.database_handle_id database)
  | Handle_sync_worker_effect worker_effect -> handle_sync_worker_effect t worker_effect
;;

let request_operation : type a. a Core.runner_request -> string = function
  | Core.Execute_request _ -> "workerOperation"
  | Close_database _ -> "closeDatabase"
  | Handle_sync_worker_effect worker_effect -> (match worker_effect with
    | Sync.Inspect_mirror _ -> "inspectMirror" | Attach_graph _ -> "attachGraph"
    | Inspect_sync _ -> "inspectSync" | Activate_snapshot _ -> "activateSnapshot"
    | Apply_authoritative_batch _ -> "applyAuthoritative"
    | Apply_outbox_transition _ -> "applyOutbox" | Detach_graph _ -> "closeDatabase"
    | Reset_managed_account _ -> "resetAccount" | Delete_mirror _ -> "deleteMirror")
;;

let request_exception request error =
  let operation = request_operation request in
  let detail = exception_failure ~operation ~reason:"resourceFailed" error in
  diagnostic_error ~operation ~reason:"resourceFailed"
    ~source:(Logseq_db_types.Failure_diagnostic.encode detail) ()
;;

let post_worker_result : type a. t -> Core.ticket -> a Core.runner_request
  -> (a, Core.effect_error) result -> unit = fun t ticket request result ->
  let completion = match request with
    | Core.Execute_request _ -> Core.Execute_request_completed (ticket, result)
    | Close_database _ -> Core.Close_database_completed (ticket, result)
    | Handle_sync_worker_effect _ -> Core.Sync_worker_effect_completed (ticket, result) in
  t.post (Core.Runner_completed completion)
;;

let complete t ?writer (Core.Request (ticket, request)) =
  Fun.protect ~finally:(fun()->Option.iter(finish_writer t)writer)(fun()->
    let result = try run_request t request with
      | Eio.Cancel.Cancelled _ as cancelled -> raise cancelled
      | error -> Error (request_exception request error) in
    post_worker_result t ticket request result)
;;
let worker_operation_scope t (Core.Request(_,request)) =
  match request with
  |Core.Execute_request{database;_}->Option.map(fun session->session.graph_scope,false)
      (Hashtbl.find_opt t.databases(Core.database_handle_id database))
  |Close_database database->Option.map(fun session->session.graph_scope,true)
      (Hashtbl.find_opt t.databases(Core.database_handle_id database))
  |Handle_sync_worker_effect worker_effect->
    (match worker_effect with
     |Sync.Inspect_mirror request|Attach_graph request->Some(request.scope,false)
     |Activate_snapshot request->Some(Sync.snapshot_activation_scope request,false)
     |Inspect_sync scope->Some(scope,false)
     |Apply_outbox_transition request->Some(request.scope,false)
     |Apply_authoritative_batch request->Some(request.scope.graph,false)
     |Detach_graph scope->Some(scope,true)
     |Reset_managed_account _|Delete_mirror _->None)
;;
let submit_worker t (Core.Request(ticket,request) as packed) =
  let fork ?writer () =
    let started = ref false in
    try t.dependencies.runtime.fork ~sw:t.sw (fun () ->
      started := true; complete t ?writer packed)
    with error ->
      if !started then raise error;
      Option.iter (finish_writer t) writer;
      match error with
      | Eio.Cancel.Cancelled _ -> raise error
      | _ -> post_worker_result t ticket request (Error (request_exception request error)) in
  match worker_operation_scope t packed with
  | None -> fork ()
  | Some(scope,cleanup) -> match reserve_writer ~cleanup t scope with
    | Ok writer -> fork ~writer ()
    | Error message -> post_worker_result t ticket request (Error (effect_error message))
;;

let rec upload_failure = function
  | Sync.Asset_with_cause (failure, _) -> upload_failure failure
  | Asset_network -> Upload.Network
  | Asset_authentication | Asset_locked -> Authentication
  | Asset_missing_source | Asset_not_found -> Missing_source
  | Asset_size_rejected -> Size_rejected
  | Asset_revoked_access -> Revoked_access
  | Asset_checksum_mismatch | Asset_storage_full | Asset_cancelled
  | Asset_invalid_content _ -> Invalid_content
;;

let run_upload t (context : Sync.asset_context) instruction =
  let current ticket = (not t.stopped) && t.upload_current ticket
    && not(Core.Writer_fence.fenced t.writer_fence context.scope) in
  let on_diagnostic ticket detail =
    if current ticket then queue_notice_diagnostic t context.scope
      (Upload_notice ticket.Upload.operation) ticket.id detail in
  let database ticket f =
    if not (current ticket)
    then Error Upload.Invalid_content
    else (
      match attached_session t ticket.Upload.scope with
      | None ->
        on_diagnostic ticket (failure_detail ~operation:"assetUpload" ~reason:"databaseClosed" ());
        Error Upload.Invalid_content
      | Some session -> f session.database)
  in
  let finish ticket result success =
    if current ticket
    then (
      if Result.is_ok result then clear_notice_diagnostic t context.scope (Upload_notice ticket.Upload.operation);
      t.post
        (Core.Upload_completed
           ( ticket
           , match result with
             | Ok () -> success
             | Error error -> Upload.Failed error )))
  in
  let changed () = t.post (Core.Sync_event Sync.Local_outbox_changed) in
  match instruction with
  | Upload.Cancel_operation ticket -> clear_notice_diagnostic ~ticket_id:ticket.id t context.scope (Upload_notice ticket.operation)
  | Release_staging intent ->
    let detail = ref None in
    let on_failure failure = detail := Some (asset_failure_detail ~operation:"assetRelease" failure) in
    let on_diagnostic value = detail := Some value in
    (match
       let can_release =
         if intent.Logseq_db_types.Asset_upload_intent.phase = Cancelled
         then Ok ()
         else (
           match
             asset_call
               t
               ~scope:context.scope
               (Sync.Check_asset_cache (intent.asset, intent.version))
           with
           | Ok (Sync.Asset_cached (Some handle)) ->
             asset_unit ~on_failure ~on_diagnostic t ~scope:context.scope (Sync.Release_asset_file handle)
           | _ ->
             asset_unit ~on_failure ~on_diagnostic
               t
               ~scope:context.scope
               (Sync.Publish_staged_asset
                  { asset = intent.asset
                  ; version = intent.version
                  ; file = intent.staged_file
                  }))
       in
       Result.bind can_release (fun () ->
         asset_unit ~on_failure ~on_diagnostic t ~scope:context.scope (Sync.Release_staged_file intent.staged_file))
     with
     | Ok () -> ()
     | Error source ->
       let detail = Option.value !detail ~default:(failure_detail ~source ~operation:"assetRelease" ~reason:"cleanupFailed" ()) in
       if Logseq_db_types.Failure_diagnostic.reason detail <> "cancelled" then
         publish_failure (report_current_graph t context.scope) detail;
       report_warning "journal: operation=releaseUploadStaging code=cleanupPending\n" )
  | Persist (ticket, intent, expected) ->
    if current ticket then finish ticket (save_upload t intent expected) Upload.Persisted
  | Inspect (ticket, intent) ->
    if current ticket
    then (
      let result = database ticket (fun db -> Upload_database.inspect ~on_diagnostic:(on_diagnostic ticket) db intent) in
      if current ticket
      then
        t.post
          (Core.Upload_completed
             ( ticket
             , match result with
               | Ok observation -> Upload.Inspected observation
               | Error error -> Upload.Failed error )))
  | Apply_local (ticket, intent) ->
    if current ticket
    then (
      let result = database ticket (fun db -> Upload_database.apply_local ~on_diagnostic:(on_diagnostic ticket) db intent) in
      (match result with
       | Ok () -> changed ()
       | Error _ -> ());
      finish ticket result Upload.Local_applied)
  | Apply_metadata (ticket, intent) ->
    if current ticket
    then (
      let result = database ticket (fun db -> Upload_database.apply_metadata ~on_diagnostic:(on_diagnostic ticket) db intent) in
      (match result with
       | Ok () -> changed ()
       | Error _ -> ());
      finish ticket result Upload.Metadata_applied)
  | Put (ticket, intent) ->
    if current ticket
    then (
      let detail = ref None in
      finish
        ticket
        (match
           asset_call
             ~on_diagnostic:(fun value -> detail := Some value)
             t
             ~scope:context.scope
             (Sync.Put_asset_file
                { asset = intent.asset
                ; version = intent.version
                ; file = intent.staged_file
                ; maximum_plaintext_bytes = 200 * 1024 * 1024
                })
         with
         | Ok Sync.Asset_unit -> Ok ()
         | Ok _ ->
           on_diagnostic ticket (failure_detail ~operation:"assetUpload" ~reason:"invalidContent" ());
           Error Upload.Invalid_content
         | Error failure ->
           if current ticket && Sync.asset_failure_kind failure <> Sync.Asset_cancelled then
             on_diagnostic ticket (Option.value !detail
               ~default:(asset_failure_detail ~operation:"assetUpload" failure));
           Error (upload_failure failure))
        Upload.Put_succeeded)
  | Await_publication (ticket, intent) ->
    let rec await () =
      if current ticket
      then (
        match database ticket (fun db -> Upload_database.inspect ~on_diagnostic:(on_diagnostic ticket) db intent) with
        | Ok Upload.Publication_acknowledged ->
          finish ticket (Ok ()) Upload.Publication_acked
        | Ok (Local_present | Metadata_present) ->
          t.dependencies.runtime.sleep 0.5;
          await ()
        | Ok (Absent | Entity_cancelled) ->
          on_diagnostic ticket (failure_detail ~operation:"assetUpload" ~reason:"missingPrecondition" ());
          finish ticket (Error Upload.Invalid_content) Upload.Publication_acked
        | Error error -> finish ticket (Error error) Upload.Publication_acked)
    in
    await ()
;;

let submit_upload t (context : Sync.asset_context) instruction =
  match instruction with
  | Upload.Cancel_operation ticket ->
    clear_notice_diagnostic ~ticket_id:ticket.id t context.scope (Upload_notice ticket.operation);
    Option.iter
      (fun resolver -> ignore (Eio.Promise.try_resolve resolver () : bool))
      (Hashtbl.find_opt t.upload_operations ticket)
  | Release_staging _ ->
    t.dependencies.runtime.fork ~sw:t.sw (fun () -> run_upload t context instruction)
  | Persist (ticket, _, _)
  | Inspect (ticket, _)
  | Apply_local (ticket, _)
  | Put (ticket, _)
  | Apply_metadata (ticket, _)
  | Await_publication (ticket, _) ->
    if t.upload_current ticket && not (Hashtbl.mem t.upload_operations ticket)
    then (
      match reserve_writer t context.scope with
      |Error _->t.post(Core.Upload_completed(ticket,Upload.Failed Upload.Invalid_content))
      |Ok job->
        clear_notice_diagnostic t context.scope (Upload_notice ticket.operation);
        let cancelled, resolve = Eio.Promise.create () in
        Hashtbl.add t.upload_operations ticket resolve;
        (try t.dependencies.runtime.fork ~sw:t.sw (fun () ->
          Fun.protect
            ~finally:(fun () -> Hashtbl.remove t.upload_operations ticket;finish_writer t job)
            (fun () -> Eio.Fiber.first
               (fun () -> run_upload t context instruction)
               (fun () -> Eio.Promise.await cancelled)))
         with error->Hashtbl.remove t.upload_operations ticket;finish_writer t job;raise error))
;;

let rec transfer_failure = function
  | Sync.Asset_with_cause (failure, _) -> transfer_failure failure
  | Sync.Asset_network -> Logseq_sync_pure_reducer.Asset_transfer.Network
  | Asset_not_found | Asset_missing_source -> Not_found
  | Asset_checksum_mismatch -> Checksum_mismatch
  | Asset_authentication | Asset_revoked_access -> Authentication
  | Asset_locked -> Locked
  | Asset_storage_full -> Storage_full
  | Asset_size_rejected -> Invalid_content "Asset size exceeds the limit"
  | Asset_cancelled -> Invalid_content "Asset operation was cancelled"
  | Asset_invalid_content message -> Invalid_content message
;;

let local_import t ~(scope : Sync.graph_scope) ~asset ~checksum ~current =
  with_staging_lock t (fun () ->
    let ( let* ) = Result.bind in
    let* () = reconcile_staging t scope ~current in
    match Hashtbl.find_opt t.local_imports (scope, asset, checksum) with
    | None -> Ok None
    | Some operation ->
      let* intent =
        with_upload_store t (fun db ->
          Logseq_db_storage.Asset_upload_store.read db ~operation)
      in
      Ok
        (Option.bind intent (fun (i : Logseq_db_types.Asset_upload_intent.t) ->
           if
             current ()
             && (not t.stopped)
             && i.origin = Uri.to_string scope.account.managed_sync_origin
             && i.account = scope.account.user_id
             && i.graph = scope.graph_id
             && i.asset = asset
             && i.version.checksum = checksum
             && i.phase <> Logseq_db_types.Asset_upload_intent.Cancelled
           then Some i
           else None)))
;;

let lookup_local_asset t ~scope ~asset ~checksum ~current ~diagnostic call =
  match local_import t ~scope ~asset ~checksum ~current with
  | Error source ->
    if current () then report_source_failure t scope "assetMetadata" "persistenceFailed" source;
    Error Sync.Asset_cancelled
  | Ok None -> Ok (Sync.Asset_cached None)
  | Ok (Some intent) ->
    (match call (Sync.Check_asset_cache (asset, intent.version)) with
     | Ok (Sync.Asset_cached (Some _) as value) -> Ok value
     | Error _ as error -> error
     | Ok _ ->
       (match call (Sync.Retain_staged_file intent.staged_file) with
        | Ok (Sync.Asset_retained (Some (lease, _))) ->
          let published =
            call
              (Sync.Publish_staged_asset
                 { asset; version = intent.version; file = intent.staged_file })
          in
          let published_diagnostic = !diagnostic in
          (match published with
           | Error failure when Sync.asset_failure_kind failure = Sync.Asset_storage_full ->
             Ok (Sync.Asset_cached (Some lease))
           | _ ->
             (match call (Sync.Release_asset_file lease) with
              | Error failure when current () -> report_asset_failure t scope "assetRelease" failure
              | Ok _ | Error _ -> ());
             diagnostic := published_diagnostic;
             (match published with
              | Ok Sync.Asset_unit ->
                call (Sync.Check_asset_cache (asset, intent.version))
              | Error failure when (match Sync.asset_failure_kind failure with
                  | Sync.Asset_missing_source | Asset_checksum_mismatch -> true
                  | _ -> false) -> Ok (Sync.Asset_cached None)
              | Error _ as error -> error
              | Ok _ ->
                Error (Sync.Asset_invalid_content "Unexpected publication completion")))
        | Ok _ -> Ok (Sync.Asset_cached None)
        | Error _ as error -> error))
;;

let release_asset_file_result t ~scope ~handle ~report_failure =
  if t.stopped then Error "The Worker stopped before resource release." else
  let detail=ref None in
  match asset_call ~on_diagnostic:(fun value->detail:=Some value) t ~scope (Sync.Release_asset_file handle) with
  | Ok Sync.Asset_unit -> Ok()
  | Error failure ->
    if report_failure then report_asset_failure ?detail:!detail t scope "assetRelease" failure;
    Error(asset_failure_message failure)
  | Ok _ ->
    if report_failure then report_source_failure t scope "assetRelease" "invalidContent" "Unexpected asset completion";
    Error "Unexpected asset release completion"
;;
let release_asset_file_checked t ~scope ~handle=release_asset_file_result t ~scope ~handle ~report_failure:true

let unsettled_orphan_retains t = Orphan_cleanup.count t.orphan_cleanup

let step_orphan_cleanup t event =
  let transition = Orphan_cleanup.step t.orphan_cleanup event in
  t.orphan_cleanup <- transition.next;
  transition.effects
;;

let request_orphan_release t release =
  let effects = step_orphan_cleanup t Request_release in
  List.iter (fun (Orphan_cleanup.Release work) -> release work) effects;
  effects <> []
;;

let release_orphan_work t (work : Orphan_cleanup.release) =
  let resource = work.resource in
  let result=try Eio.Cancel.protect(fun()->
    release_asset_file_result t ~scope:resource.scope ~handle:resource.handle
      ~report_failure:work.report_failure)
    with error ->
      let detail=exception_failure ~operation:"assetRelease" ~reason:"cleanupFailed" error in
      if work.report_failure then
        publish_failure (report_current_graph t resource.scope) detail;
      Error (Logseq_db_types.Failure_diagnostic.message detail) in
  ignore (step_orphan_cleanup t (Release_completed (resource, work.attempt, result)));
  let key=resource.scope,resource.handle in
  let waiters=Option.value(Hashtbl.find_opt t.resource_release_waiters key)~default:[] in
  Hashtbl.remove t.resource_release_waiters key;
  List.iter(fun resolve->ignore(Eio.Promise.try_resolve resolve():bool))waiters;
  if result=Ok() then Hashtbl.remove t.resource_cleanup_owners(resource.scope,resource.handle)
;;

let abandon_asset_file_internal ?cleanup_job t ~scope ~handle =
  let first_release=Option.map(fun _->
    let finished,resolve=Eio.Promise.create() in
    let key=scope,handle in
    Hashtbl.replace t.resource_release_waiters key
      (resolve::Option.value(Hashtbl.find_opt t.resource_release_waiters key)~default:[]);
    finished)cleanup_job in
  Option.iter(fun job->Hashtbl.replace t.resource_cleanup_owners(scope,handle)job)cleanup_job;
  ignore (step_orphan_cleanup t (Track { scope; handle }));
  if not t.orphan_cleanup_running && not t.stopped then (
    t.orphan_cleanup_running<-true;
    ignore (request_orphan_release t (release_orphan_work t));
    if unsettled_orphan_retains t=0 then t.orphan_cleanup_running<-false else
      t.dependencies.runtime.fork ~sw:t.sw (fun()->
        Fun.protect ~finally:(fun()->t.orphan_cleanup_running<-false)(fun()->
          let release_after_delay (work : Orphan_cleanup.release) =
            t.dependencies.runtime.sleep work.retry_delay;
            if not t.stopped then release_orphan_work t work in
          let rec retry () =
            if not t.stopped && request_orphan_release t release_after_delay then retry () in
          retry())));
  (* A second release can queue behind an in-flight release. Its cleanup job
     ends after its own real first attempt, so a host fence cannot mistake
     ordinary queued IO for a failed physical release. Failures stay retained. *)
  Option.iter(fun finished->Eio.Fiber.first
    (fun()->Eio.Promise.await finished)
    (fun()->Eio.Promise.await(fst t.asset_cleanup_stopped)))first_release
;;


let abandon_asset_file t ~scope ~handle=abandon_asset_file_internal t ~scope ~handle

let asset_cleanup_snapshot t ~scope =
  let jobs=Hashtbl.fold(fun _ job values->
    if job.cleanup_scope=scope then Rrbvec.push_back values job else values)
    t.asset_cleanup_jobs Rrbvec.empty in
  let jobs=Hashtbl.fold(fun(resource_scope,_) job values->
    if resource_scope=scope then Rrbvec.push_back values job else values)
    t.resource_cleanup_owners jobs in
  {snapshot_scope=scope;snapshot_jobs=jobs}
let await_asset_cleanup t snapshot =
  let rec join seen job=
    if Cleanup_ids.mem job.cleanup_id seen then seen else (
      Eio.Promise.await job.finished;
      Rrbvec.fold_left join(Cleanup_ids.add job.cleanup_id seen)job.children) in
  Eio.Fiber.first
    (fun()->
      let joined=Rrbvec.fold_left join Cleanup_ids.empty snapshot.snapshot_jobs in
      let pending=Hashtbl.fold(fun(scope,_) owner pending->
        pending || (scope=snapshot.snapshot_scope && Cleanup_ids.mem owner.cleanup_id joined))t.resource_cleanup_owners false in
      if t.stopped then Error "The Worker stopped before attachment settlement."
      else if pending then Error "Attachment cleanup has an unsettled physical release. Retry after storage recovers."
      else Ok())
    (fun()->Eio.Promise.await(fst t.asset_cleanup_stopped);
      Error "The Worker stopped before attachment settlement.")
;;
let asset_callback_barrier t =
  if t.next_asset_barrier=Int64.max_int then failwith "Asset callback barrier counter exhausted";
  t.next_asset_barrier<-Int64.succ t.next_asset_barrier;
  let token=t.next_asset_barrier in
  let promise,resolve=Eio.Promise.create() in
  Hashtbl.add t.asset_cleanup_barriers token resolve;
  t.post(Core.Asset_cleanup_barrier token);
  Fun.protect ~finally:(fun()->Hashtbl.remove t.asset_cleanup_barriers token)(fun()->
    Eio.Fiber.first
      (fun()->Eio.Promise.await promise)
      (fun()->Eio.Promise.await(fst t.asset_cleanup_stopped)))
;;
let await_sync_io t ~scope =
  if t.stopped then Error "The Worker stopped before Sync I/O settlement."
  else if t.next_asset_barrier=Int64.max_int then Error "I/O fence counter exhausted." else
  let promise,resolve=Eio.Promise.create() in
  t.next_asset_barrier<-Int64.succ t.next_asset_barrier;
  let id=t.next_asset_barrier in
  Hashtbl.add t.sync_io_waiters id(scope,resolve);
  Fun.protect ~finally:(fun()->Hashtbl.remove t.sync_io_waiters id)(fun()->
    t.post(Core.Sync_event(Sync.IO_fence_requested(id,scope)));
    Eio.Fiber.first
      (fun()->let result=Eio.Promise.await promise in
        if t.stopped then Error "The Worker stopped before Sync I/O settlement." else result)
      (fun()->Eio.Promise.await(fst t.asset_cleanup_stopped);
        Error "The Worker stopped before Sync I/O settlement."))
;;

let quiesce_writers t ~scope =
  let module Fence = Core.Writer_fence in
  match step_writer_fence t (Fence.Freeze scope) with
  | [ Fence.Freeze_result (Error _) ] -> Error "Writer fence capacity is full."
  | [ Fence.Freeze_result (Ok fence) ] ->
    let rec join ()=
      let jobs=Hashtbl.fold(fun _ job jobs->
        if Core.Writer_fence.same_incarnation job.writer_scope scope
        then Rrbvec.push_back jobs job else jobs)t.writer_jobs Rrbvec.empty in
      Rrbvec.iter(fun job->Eio.Promise.await job.writer_finished)jobs;
      (* A completion can emit a deferred Detach. Cleanup admission remains open
         behind the data fence; join its physical task and callback too. *)
      asset_callback_barrier t;
      if t.stopped then Error "The Worker stopped before writer settlement."
      else if Core.Writer_fence.drained t.writer_fence fence then Ok()
      else join () in
    Eio.Fiber.first
      (fun()->Result.bind(join())(fun()->
        let children=asset_call t ~scope Sync.Await_asset_operations in
        asset_callback_barrier t;
        match children with
        |Ok Sync.Asset_unit->join()
        |Ok _->Error "Unexpected scoped asset settlement."
        |Error _->Error "Scoped asset child I/O did not settle."))
      (fun()->Eio.Promise.await(fst t.asset_cleanup_stopped);
        Error "The Worker stopped before writer settlement.")
  | _ -> assert false
;;

let physical_host_scopes t =
  let scopes=Hashtbl.fold(fun scope () scopes->Rrbvec.push_back scopes scope)t.resource_scopes Rrbvec.empty in
  Hashtbl.fold(fun _ session scopes->Rrbvec.push_back scopes session.graph_scope)t.databases scopes
;;

let settle_host_scope t ~(scope:Sync.graph_scope) =
  Result.bind(quiesce_writers t ~scope)(fun()->
    let io_scope={ (Sync.effect_scope_of_graph scope) with
      presentation_generation=None;lifecycle_generation=None;connection_generation=None } in
    Result.bind(await_sync_io t ~scope:io_scope)(fun()->
      let databases=Hashtbl.fold(fun id session ids->
        if Core.Writer_fence.same_incarnation session.graph_scope scope then id::ids else ids)t.databases [] in
      let closed=List.fold_left(fun result id->Result.bind result(fun()->
        Result.map_error (fun _->"A physical graph database close remains unsettled.")
          (close_database_by_id ~scope t id)))(Ok())databases in
      Result.bind closed(fun()->
        asset_callback_barrier t;
        Result.bind(await_asset_cleanup t (asset_cleanup_snapshot t ~scope))(fun()->
          Result.bind(asset_unit t ~scope Sync.Close_asset_scope)(fun()->
            if t.stopped then Error "The Worker stopped before host scope settlement."
            else (Hashtbl.filter_map_inplace(fun actual value->
              if Core.Writer_fence.same_incarnation actual scope then None else Some value)t.resource_scopes;
              Ok()))))))
;;

let retire_account t ~account=
  Result.bind (cleanup_account_uploads t account) (fun () ->
    t.dependencies.sync_runner.retire_account ~account)
;;

let start_asset_cleanup_job ?parent ?(prepare=(fun _->())) t ~scope work =
  if t.next_asset_cleanup=Int64.max_int then failwith "Asset cleanup counter exhausted";
  t.next_asset_cleanup<-Int64.succ t.next_asset_cleanup;
  let serial=t.next_asset_cleanup in
  let finished,resolve=Eio.Promise.create() in
  let job={cleanup_id=serial;cleanup_scope=scope;finished;children=Rrbvec.empty} in
  Hashtbl.add t.asset_cleanup_jobs serial job;
  Option.iter(fun parent->parent.children<-Rrbvec.push_back parent.children job)parent;
  prepare job;
  t.dependencies.runtime.fork ~sw:t.sw(fun()->
    work job;
    ignore(Eio.Promise.try_resolve resolve():bool);
    Hashtbl.remove t.asset_cleanup_jobs serial)
;;
let asset_cleanup_parent t scope handle=
  Option.bind(Hashtbl.find_opt t.asset_result_sources(scope,handle))(fun ticket->
    Hashtbl.find_opt t.cancelled_asset_jobs ticket)
;;

let run_asset t (context : Sync.asset_context) instruction =
  let module Transfer = Logseq_sync_pure_reducer.Asset_transfer in
  let perform ticket action success =
    let scope =
      match ticket with
      | Transfer.Lookup ticket -> ticket.scope
      | Download ticket -> ticket.scope
    in
    let valid () = (not t.stopped) && scope = context.scope && t.asset_current ticket in
    if valid () && not (Hashtbl.mem t.asset_operations ticket)
    then (
      let asset = match ticket with Transfer.Lookup ticket -> ticket.asset | Download ticket -> ticket.asset in
      let ticket_id = match ticket with Transfer.Lookup ticket -> ticket.id | Download ticket -> ticket.id in
      clear_notice_diagnostic t context.scope (Download_notice asset);
      Hashtbl.add t.asset_operations ticket "";
      t.dependencies.runtime.fork ~sw:t.sw (fun () ->
        Fun.protect
          ~finally:(fun () -> Hashtbl.remove t.asset_operations ticket)
          (fun () ->
             let detail = ref None in
             let result =
               if not (valid ())
               then Error Sync.Asset_cancelled
               else
                 let call action =
                   detail := None;
                   asset_call ~on_diagnostic:(fun value -> detail := Some value)
                     ~started:(fun operation -> Hashtbl.replace t.asset_operations ticket operation)
                     t ~scope:context.scope action in
                 action detail call
             in
             (match result with
              | Ok(Sync.Asset_cached(Some handle)|Asset_downloaded handle)->
                Hashtbl.replace t.asset_result_sources(context.scope,handle)ticket
              | _->());
             if valid ()
             then (
               let asset = match ticket with Transfer.Lookup ticket -> ticket.asset | Download ticket -> ticket.asset in
               (match result with
                | Error Sync.Asset_cancelled | Ok _ -> clear_notice_diagnostic t context.scope (Download_notice asset)
                | Error failure -> queue_notice_diagnostic t context.scope (Download_notice asset) ticket_id
                  (Option.value !detail ~default:(asset_failure_detail ~operation:"assetDownload" failure)));
               t.post
                 (Core.Asset_completed
                    ( context.scope
                    , success
                        (match result with
                         | Ok value -> Ok value
                         | Error failure -> Error (transfer_failure failure)) )))
             else (
               match result with
               | Ok (Sync.Asset_cached (Some handle) | Asset_downloaded handle) ->
                 let parent=asset_cleanup_parent t context.scope handle in
                 Hashtbl.remove t.asset_result_sources(context.scope,handle);
                 start_asset_cleanup_job ?parent t ~scope:context.scope(fun job->
                   abandon_asset_file_internal ~cleanup_job:job t ~scope:context.scope ~handle)
               | Ok _ | Error _ -> ()))))
  in
  match instruction with
  | Transfer.Check_cache ticket ->
    let work = Transfer.Lookup ticket in
    perform
      work
      (fun diagnostic call ->
         let local checksum =
           lookup_local_asset
             t
             ~scope:context.scope
             ~asset:ticket.asset
             ~checksum
             ~current:(fun () -> t.asset_current work)
             ~diagnostic
             call
         in
         match ticket.source with
         | Transfer.Local_checksum checksum -> local checksum
         | Remote_version version -> call (Sync.Check_asset_cache (ticket.asset, version))
         | Local_and_remote { current_checksum; remote_version } ->
           (match local current_checksum with
            | Ok (Sync.Asset_cached None) ->
              call (Sync.Check_asset_cache (ticket.asset, remote_version))
            | result -> result))
      (fun result ->
         Transfer.Cache_checked
           ( ticket
           , Result.bind result (function
               | Sync.Asset_cached handle -> Ok handle
               | _ -> Error (Transfer.Invalid_content "Unexpected cache completion")) ))
  | Fetch ticket ->
    perform
      (Transfer.Download ticket)
      (fun _diagnostic call ->
         call
           (Sync.Fetch_asset
              { asset = ticket.asset
              ; version = ticket.version
              ; maximum_plaintext_bytes = 200 * 1024 * 1024
              }))
      (fun result ->
         Transfer.Downloaded
           ( ticket
           , Result.bind result (function
               | Sync.Asset_downloaded handle -> Ok handle
               | _ -> Error (Transfer.Invalid_content "Unexpected download completion"))
           ))
  | Cancel ticket ->
    let asset,id=match ticket with Transfer.Lookup ticket->ticket.asset,ticket.id|Download ticket->ticket.asset,ticket.id in
    clear_notice_diagnostic ~ticket_id:id t context.scope(Download_notice asset);
    start_asset_cleanup_job ~prepare:(fun job->Hashtbl.replace t.cancelled_asset_jobs ticket job)
      t ~scope:context.scope(fun job->
      Fun.protect ~finally:(fun()->match Hashtbl.find_opt t.cancelled_asset_jobs ticket with
        | Some active when active.cleanup_id=job.cleanup_id->Hashtbl.remove t.cancelled_asset_jobs ticket
        | _->())(fun()->
      Option.iter(fun operation->if operation<>"" then send_asset t ~scope:context.scope(Sync.Cancel_asset_operation operation))
        (Hashtbl.find_opt t.asset_operations ticket);
      let rec joined()=if not t.stopped && Hashtbl.mem t.asset_operations ticket then (t.dependencies.runtime.sleep 0.001;joined()) in
      joined();
      asset_callback_barrier t))
  | Release_handle handle ->
    let parent=asset_cleanup_parent t context.scope handle in
    Hashtbl.remove t.asset_result_sources(context.scope,handle);
    start_asset_cleanup_job ?parent t ~scope:context.scope(fun job->
      abandon_asset_file_internal ~cleanup_job:job t ~scope:context.scope ~handle)
  | Retry_after { id; seconds } ->
    t.dependencies.runtime.fork ~sw:t.sw (fun () ->
      match asset_call t ~scope:context.scope (Sync.Asset_retry_after seconds) with
      | Ok Sync.Asset_retry_elapsed when not t.stopped ->
        t.post (Core.Asset_completed (context.scope, Transfer.Retry_elapsed id))
      | Error Sync.Asset_cancelled -> ()
      | (Ok _ | Error _) as result ->
        (match t.latest_snapshot with
         | Some snapshot when not t.stopped
             && snapshot.startup.account_generation=context.scope.account.account_generation
             && snapshot.startup.graph_generation=context.scope.graph_generation ->
           (match result with
            | Error failure -> report_asset_failure t context.scope "assetDownload" failure
            | Ok _ -> publish_failure (report_current_graph t context.scope)
                (failure_detail ~operation:"assetDownload" ~reason:"invalidContent" ()));
           t.dependencies.publish (Core.Diagnostic "asset.retryTimer")
         | _ -> ()))
  | Notify _ | Backpressure _ | Capacity_available -> ()
;;

let submit t = function
  | Core.Sync_io_fence_reached(id,scope,result)->
    (match Hashtbl.find_opt t.sync_io_waiters id with
     |Some(expected,resolve) when expected=scope->ignore(Eio.Promise.try_resolve resolve result:bool)
     |_->())
  | Core.Deliver_protected_result output ->
    (match
       Hashtbl.find_opt
         t.protected_waiters
         output.Sync.protected_request.protected_operation
     with
     | Some waiter when waiter.protected_request = output.protected_request ->
       ignore (Eio.Promise.try_resolve waiter.protected_resolve output : bool)
     | Some _ | None -> ())
  | Core.Deliver_asset_result output ->
    (match Hashtbl.find_opt t.asset_waiters output.Sync.request.operation with
     | Some waiter when waiter.request = output.request && waiter.delivered = None ->
       waiter.delivered <- Some output;
       if not (Eio.Promise.try_resolve waiter.resolve output) then reclaim_waiter t waiter
     | Some waiter when waiter.request = output.request -> ()
     | Some _ | None -> reclaim_asset_output t output)
  | Core.Read_uploads ticket ->
    if (not t.stopped) && t.recovery_current ticket then (
      match reserve_writer t ticket.scope with
      |Error message->t.post(Core.Uploads_loaded(ticket,Error message))
      |Ok job->
        (try t.dependencies.runtime.fork ~sw:t.sw(fun()->
          Fun.protect ~finally:(fun()->finish_writer t job)(fun()->
            if not t.stopped && t.recovery_current ticket then (
              let current()=t.recovery_current ticket && not(Core.Writer_fence.fenced t.writer_fence ticket.scope) in
              let result=with_staging_lock t(fun()->
                Result.bind(reconcile_staging t ticket.scope ~current)(fun()->
                  with_upload_store t(fun db->Logseq_db_storage.Asset_upload_store.list db
                    ~origin:(Uri.to_string ticket.scope.account.managed_sync_origin)
                    ~account:ticket.scope.account.user_id ~graph:ticket.scope.graph_id
                    ~after:ticket.after ~limit:ticket.limit))) in
              if not t.stopped && t.recovery_current ticket then t.post(Core.Uploads_loaded(ticket,result)))))
         with error->finish_writer t job;raise error))
  | Core.Run_upload (context, instruction) ->
    if not t.stopped then submit_upload t context instruction
  | Core.Run_asset (context, instruction) ->
    if not t.stopped then run_asset t context instruction
  | Close_asset_scope scope ->
    t.notice_diagnostics <- List.filter (fun item -> item.scope<>scope) t.notice_diagnostics;
    send_asset t ~scope Sync.Close_asset_scope
  | Core.Asset_cleanup_barrier_reached token->
    Option.iter(fun resolve->
      Hashtbl.remove t.asset_cleanup_barriers token;
      ignore(Eio.Promise.try_resolve resolve():bool))
      (Hashtbl.find_opt t.asset_cleanup_barriers token)
  | Core.Run_worker (Core.Request (_, Core.Handle_sync_worker_effect (Sync.Delete_mirror deletion)) as request) ->
    if deletion_authorized t deletion then t.deletion_owner <- Some deletion;
    if not t.stopped then submit_worker t request
  | Core.Run_worker request ->
    if not t.stopped
    then submit_worker t request
  | Run_sync (Sync.Request (ticket, Sync.Delete_account_secrets account) as sync_effect)
    ->
    if not t.stopped
    then (
      match
        (* This is the serial consumer: never await a staging owner whose asset
           completion must return through this same consumer. *)
        cleanup_account_uploads ~wait:false t account
      with
      | Ok () -> t.dependencies.sync_runner.submit sync_effect
      | Error message ->
        t.post
          (Core.Sync_event
             (Sync.Runner_completed
                (Sync.Completion (ticket, Error (Sync.Effect_failed message))))))
  | Run_sync ((Sync.Asset_io _ | Sync.Asset_cleanup_io _) as sync_effect) ->
    t.dependencies.sync_runner.submit sync_effect
  | Run_sync sync_effect ->
    if not t.stopped then t.dependencies.sync_runner.submit sync_effect
  | Publish (Core.Sync_output (Sync.Session_state_changed (scope,state)) as output) ->
    if state.snapshot.selected_graph=Some scope.graph_id then Hashtbl.replace t.session_snapshots scope state.snapshot
    else Hashtbl.remove t.session_snapshots scope;
    if not t.stopped then t.dependencies.publish output
  | Publish (Core.Sync_output (Sync.State_changed state) as output) ->
    if not (Option.fold ~none:false ~some:(fun old -> old.Sync.catalog == state.snapshot.catalog) t.latest_snapshot)
    then t.authorized_graphs <- List.fold_left (fun ids (graph : Sync.graph) ->
      Authorized_graphs.add (Graph.Uuid.to_string graph.graph_id) ids) Authorized_graphs.empty state.snapshot.catalog;
    t.latest_snapshot <- Some state.snapshot;
    Hashtbl.filter_map_inplace (fun (scope:Sync.graph_scope) own ->
      if scope.account.account_generation=state.snapshot.startup.account_generation
        && List.mem scope.graph_id state.snapshot.resident_graphs then Some own else None) t.session_snapshots;
    t.notice_diagnostics <- List.filter (fun item -> current_graph_scope t item.scope) t.notice_diagnostics;
    if not (Option.fold ~none:false ~some:(deletion_authorized t) t.deletion_owner)
    then t.deletion_owner <- None;
    if not t.stopped then t.dependencies.publish output
  | Publish (Core.Asset_notice (scope, notice) as output) -> publish_asset_notice t scope notice output
  | Publish output -> if not t.stopped then t.dependencies.publish output
;;

let await_reply t ~id ~read ~post =
  let promise, resolve = Eio.Promise.create () in
  let key = Core.request_id_to_int64 id in
  Eio.Mutex.use_rw ~protect:true t.waiter_lock (fun () ->
    Hashtbl.replace t.waiters key { read; resolve });
  Fun.protect
    ~finally:(fun () ->
      Eio.Cancel.protect (fun () ->
        Eio.Mutex.use_rw ~protect:true t.waiter_lock (fun () -> Hashtbl.remove t.waiters key)))
    (fun () ->
      post ();
      Eio.Promise.await promise)
;;

let submit t instruction =
  match instruction with
  | Core.Publish (Reply (id, response)) ->
    let key = Core.request_id_to_int64 id in
    Eio.Mutex.use_rw ~protect:true t.waiter_lock (fun () ->
      match Hashtbl.find_opt t.waiters key with
      | None -> ()
      | Some waiter ->
        Hashtbl.remove t.waiters key;
        Eio.Promise.resolve waiter.resolve response)
  | instruction -> submit t instruction
;;

let shutdown t =
  if not t.stopped
  then (
    t.post (Core.Sync_event Sync.Shutdown);
    t.stopped <- true;
    ignore(Eio.Promise.try_resolve(snd t.asset_cleanup_stopped)():bool);
    t.notice_diagnostics <- [];
    Hashtbl.iter
      (fun _ resolve -> ignore (Eio.Promise.try_resolve resolve () : bool))
      t.upload_operations;
    ignore (close_attached t);
    Hashtbl.iter (fun id _ -> ignore (close_database_by_id t id)) t.databases;
    t.dependencies.sync_runner.shutdown ();
    Eio.Mutex.use_rw ~protect:true t.waiter_lock (fun () ->
      Hashtbl.iter
        (fun _ (waiter : waiter) ->
           let Read.Read_query(budget,query)=waiter.read in
           let response=Read.For_worker.answer budget query (Error(Read.Service_failed "The Worker stopped.")) in
           Eio.Promise.resolve waiter.resolve response)
        t.waiters;
      Hashtbl.clear t.waiters))
;;

let retain_asset_file t ~scope ~handle =
  if t.stopped || Core.Writer_fence.fenced t.writer_fence scope
    || not(Core.Orphan_cleanup.acquisition_open t.orphan_cleanup) then None else
  let detail = ref None in
  match asset_call ~on_diagnostic:(fun value -> detail := Some value) t ~scope (Sync.Retain_asset_file handle) with
  | Ok (Sync.Asset_retained file) -> file
  | Error Sync.Asset_cancelled -> None
  | Error failure -> report_asset_failure ?detail:!detail t scope "assetPreview" failure; None
  | Ok _ -> report_source_failure t scope "assetPreview" "invalidContent" "Unexpected asset completion"; None
;;

let release_asset_file t ~scope ~handle =
  let detail = ref None in
  match asset_call ~on_diagnostic:(fun value -> detail := Some value) t ~scope (Sync.Release_asset_file handle) with
  | Ok Sync.Asset_unit | Error Sync.Asset_cancelled -> ()
  | Error failure -> report_asset_failure ?detail:!detail t scope "assetRelease" failure
  | Ok _ -> report_source_failure t scope "assetRelease" "invalidContent" "Unexpected asset completion"
;;

let prepare_import_unlocked
      ~on_diagnostic
      t
      ~(context : Sync.asset_context)
      (request : Logseq_db_types.Asset_import.t)
      ~current
  =
  let module I = Logseq_db_types.Asset_upload_intent in
  let module A = Logseq_db_types.Asset_descriptor in
  let ( let* ) = Result.bind in
  let source_error reason result = Result.map_error (fun source ->
    on_diagnostic (failure_detail ~source ~operation:"assetMetadata" ~reason ()); source) result in
  let prepare version size staged_file =
    I.prepare
      ~replace_reference:request.replace_reference
      ~operation_id:request.operation
      ~origin:(Uri.to_string context.scope.account.managed_sync_origin)
      ~account:context.scope.account.user_id
      ~graph:context.scope.graph_id
      ~asset:request.asset
      ~target:request.target
      ~local_mutation:request.local_mutation
      ~metadata_mutation:request.metadata_mutation
      ~title:request.title
      ~version
      ~size
      ~staged_file
  in
  let* version = source_error "invalidRequest" (A.version ~checksum:(String.make 64 '0') ~file_type:request.file_type) in
  let* _ = source_error "invalidRequest" (prepare version 0L "validation.bin") in
  let namespace=Logseq_db_worker_contract.Worker_pure_mutation.namespace_for_owner
    ~origin:context.scope.account.managed_sync_origin ~user:context.scope.account.user_id ~graph:context.scope.graph_id in
  let input_owner:Logseq_db_storage.Asset_upload_store.Inputs.owner={namespace;
    origin=Uri.to_string context.scope.account.managed_sync_origin;account=context.scope.account.user_id;graph=context.scope.graph_id} in
  let* complete_input=Logseq_db_types.Asset_import.Pure_intent.create ~namespace request
    |> Result.map_error(fun _->"Invalid complete import input") |> source_error "invalidRequest" in
  if (not (current ())) || t.stopped
  then Error "The selected graph is no longer active"
  else if not(Core.Orphan_cleanup.acquisition_open t.orphan_cleanup)
  then Error "Attachment cleanup is pending. Retry after cleanup succeeds."
  else
    let* reserved=source_error "persistenceFailed" (Eio.Cancel.protect(fun()->
      with_upload_store t(fun db->Logseq_db_storage.Asset_upload_store.Inputs.reserve db ~owner:input_owner ~input:complete_input))) in
    let* () = source_error "restoreFailed" (reconcile_staging t context.scope ~current) in
    let* existing =
      source_error "persistenceFailed" (with_upload_store t (fun db ->
        Logseq_db_storage.Asset_upload_store.read db ~operation:request.operation))
    in
    match existing,reserved.prepared with
    | None,Some _->source_error "restoreFailed" (Error "The original input was Prepared but its local upload checkpoint is unavailable; it cannot be replayed")
    | Some _,None->source_error "restoreFailed" (Error "The upload checkpoint has no atomic original input proof")
    | Some intent,Some _
      when intent.origin = Uri.to_string context.scope.account.managed_sync_origin
           && intent.account = context.scope.account.user_id
           && intent.graph = context.scope.graph_id
           && intent.asset = request.asset
           && intent.target = request.target
           && intent.title = request.title
           && intent.version.file_type = request.file_type
           && intent.local_mutation = request.local_mutation
           && intent.replace_reference = request.replace_reference
           && intent.metadata_mutation = request.metadata_mutation -> Ok intent
    | Some _,Some _ -> source_error "identityConflict" (Error "This import identity is already in use")
    | None,None ->
      let detail = ref None in
      let* file, checksum, size =
        match
          asset_call
            ~on_diagnostic:(fun value -> detail := Some value)
            t
            ~scope:context.scope
            (Sync.Stage_asset_file
               { operation = request.operation
               ; file_type = request.file_type
               ; source_file = request.source_file
               })
        with
        | Ok (Sync.Asset_staged { file; checksum; size }) -> Ok (file, checksum, size)
        | Error failure ->
          if Sync.asset_failure_kind failure <> Sync.Asset_cancelled then
            on_diagnostic (Option.value !detail ~default:(asset_failure_detail ~operation:"assetMetadata" failure));
          Error (asset_failure_message failure)
        | Ok _ -> source_error "invalidContent" (Error "Unexpected staging completion")
      in
      let persistence_attempted = ref false in
      let result =
        let* version = source_error "invalidRequest" (A.version ~checksum ~file_type:request.file_type) in
        let* intent = source_error "invalidRequest" (prepare version size file) in
        if (not (current ())) || t.stopped
        then Error "The selected graph is no longer active"
        else (
          persistence_attempted := true;
          let* () =
            source_error "persistenceFailed" (Eio.Cancel.protect (fun () ->
              with_upload_store t (fun db ->
                Logseq_db_storage.Asset_upload_store.Inputs.commit_prepared db ~owner:input_owner ~input:complete_input intent |> Result.map(fun _->()))))
          in
          Ok intent)
      in
      (match result with
       | Ok _ -> ()
       | Error _ when not !persistence_attempted ->
         Eio.Cancel.protect (fun () ->
           ignore (asset_unit
             ~on_failure:(fun failure -> if current () then report_asset_failure t context.scope "assetRelease" failure)
             t ~scope:context.scope (Sync.Release_staged_file file)))
       | Error _ -> ());
      result
;;

let prepare_import_unfenced t ~(context : Sync.asset_context) request ~current =
  with_staging_lock t (fun () ->
    let on_diagnostic detail = if current () then
      publish_failure (report_current_graph t context.scope) detail in
    Result.map
      (fun (intent : Logseq_db_types.Asset_upload_intent.t) ->
         Hashtbl.replace
           t.local_imports
           (context.scope, intent.asset, intent.version.checksum)
           intent.operation_id;
         if intent.phase <> Logseq_db_types.Asset_upload_intent.Cancelled && current ()
         then
           (let detail = ref None in
            match asset_call ~on_diagnostic:(fun value -> detail := Some value)
                t
                ~scope:context.Sync.scope
                (Sync.Publish_staged_asset
                   { asset = intent.asset
                   ; version = intent.version
                   ; file = intent.staged_file
                   }) with
            | Ok Sync.Asset_unit | Error Sync.Asset_cancelled -> ()
            | Error failure -> if current () then report_asset_failure ?detail:!detail t context.scope "assetPreview" failure
            | Ok _ -> if current () then report_source_failure t context.scope "assetPreview" "invalidContent" "Unexpected asset completion");
         intent)
      (prepare_import_unlocked ~on_diagnostic t ~context request ~current))
;;

let prepare_import t ~(context:Sync.asset_context) request ~current =
  with_writer t context.scope(fun()->prepare_import_unfenced t ~context request ~current)
;;

let retain_imported_file t ~(scope : Sync.graph_scope) ~operation =
  if t.stopped || Core.Writer_fence.fenced t.writer_fence scope
    || not(Core.Orphan_cleanup.acquisition_open t.orphan_cleanup)
  then None
  else (
    match
      with_upload_store t (fun db ->
        Logseq_db_storage.Asset_upload_store.read db ~operation)
    with
    | Ok (Some intent)
      when intent.origin = Uri.to_string scope.account.managed_sync_origin
           && intent.account = scope.account.user_id
           && intent.graph = scope.graph_id
           && intent.phase <> Logseq_db_types.Asset_upload_intent.Cancelled ->
      (let detail = ref None in
       match asset_call ~on_diagnostic:(fun value -> detail := Some value) t ~scope (Sync.Retain_staged_file intent.staged_file) with
       | Ok (Sync.Asset_retained file) -> file
       | Error Sync.Asset_cancelled -> None
       | Error failure -> report_asset_failure ?detail:!detail t scope "assetPreview" failure; None
       | Ok _ -> report_source_failure t scope "assetPreview" "invalidContent" "Unexpected asset completion"; None)
    | Ok _ -> None
    | Error source -> report_source_failure t scope "assetMetadata" "persistenceFailed" source; None)
;;

let import_input_owner (scope:Sync.graph_scope) : Logseq_db_storage.Asset_upload_store.Inputs.owner =
  {namespace=Logseq_db_worker_contract.Worker_pure_mutation.namespace_for_owner
     ~origin:scope.account.managed_sync_origin ~user:scope.account.user_id ~graph:scope.graph_id;
   origin=Uri.to_string scope.account.managed_sync_origin;account=scope.account.user_id;graph=scope.graph_id}
;;

let with_upload_store_readonly t ~absent action =
  let path=Filename.concat t.dependencies.config.application_support_directory "asset-upload-intents.sqlite" in
  try
    let exists=try ignore(Unix.stat path);true with Unix.Unix_error(Unix.ENOENT,_,_)->false in
    if not exists then Ok absent else
    let db=Sqlite3.db_open ~mode:`READONLY path in
    let result=try action db with exn->Error(Printexc.to_string exn) in
    if Sqlite3.db_close db then result else Error "The source recovery SQLite handle could not close"
  with exn->Error(Printexc.to_string exn)
;;

let import_input_wire (row:Logseq_db_storage.Asset_upload_store.Inputs.record) : Logseq_db_types.Asset_import.Recovery.item =
  {sequence=row.sequence;input=Logseq_db_types.Asset_import.Pure_intent.encode row.input;
    prepared=row.evidence;acknowledged=row.acknowledged}
;;

let recover_import_inputs t ~scope ~after ~maximum_items ~maximum_bytes ~current =
  let module R=Logseq_db_types.Asset_import.Recovery in
  if t.stopped || not(current()) then Error "Import source recovery authority retired" else
  if maximum_items<1 || maximum_items>R.maximum_items || maximum_bytes<R.maximum_page_overhead
     || maximum_bytes>R.maximum_bytes || Option.exists(fun after->after<0L)after
  then Error "Invalid import source recovery bounds" else
  let owner=import_input_owner scope in
  let result=with_upload_store_readonly t ~absent:R.{items=[];next=None}(fun db->
    Result.map(fun(page:Logseq_db_storage.Asset_upload_store.Inputs.page)->
      R.{items=List.map import_input_wire page.items;next=page.next})
      (Logseq_db_storage.Asset_upload_store.Inputs.pending db ~owner ~after ~maximum_items ~maximum_bytes)) in
  if t.stopped || not(current()) then Error "Import source recovery authority retired" else
  Result.bind result(fun page->if R.page_encoded_bytes page>maximum_bytes
    then Error "Import source recovery exceeded its encoded byte budget" else Ok page)
;;

let decode_import_input ~scope input=
  let owner=import_input_owner scope in
  Result.map(fun input->owner,input)
    (Logseq_db_types.Asset_import.Pure_intent.restore ~namespace:owner.namespace input
      |> Result.map_error(fun _->"Invalid complete original import input or logical namespace"))
;;

let confirm_import_input t ~scope ~input ~current =
  if t.stopped || not(current()) then Error "Import source confirmation authority retired" else
  Result.bind(decode_import_input ~scope input)(fun(owner,intent)->
    let result=with_upload_store_readonly t ~absent:None(fun db->
      Result.bind(Logseq_db_storage.Asset_upload_store.Inputs.read db ~owner
        ~operation:(Logseq_db_types.Asset_import.Pure_intent.operation intent))(function
        |None->Ok None
        |Some row when Logseq_db_types.Asset_import.Pure_intent.encode row.input=input->Ok(Some(import_input_wire row))
        |Some _->Error "The stored import operation belongs to different complete input bytes")) in
    if t.stopped || not(current()) then Error "Import source confirmation authority retired" else result)
;;

let acknowledge_import_input t ~scope ~input ~prepared ~current =
  if t.stopped || not(current()) then Error "Import source acknowledgement authority retired" else
  if String.length prepared=0 || String.length prepared>8192 then Error "Invalid original Prepared proof size" else
  Result.bind(decode_import_input ~scope input)(fun(owner,intent)->
    with_writer t scope(fun()->with_staging_lock t(fun()->
      if t.stopped || not(current()) then Error "Import source acknowledgement authority retired" else
      Eio.Cancel.protect(fun()->with_upload_store t(fun db->
        Logseq_db_storage.Asset_upload_store.Inputs.acknowledge db ~owner ~input:intent ~evidence:prepared)))))
;;
