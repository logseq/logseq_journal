module T = Logseq_db_worker_test_support.Test_support
module ID = Journal_worker_ids
module Service = Logseq_db_worker_lui.Logseq_db_worker_lui_service
module Runner = Logseq_sync_effect_runner.Effect_runner
module Worker = Logseq_db_worker_lui.Journal_worker
module Worker_runtime = Logseq_db_worker_lui.Journal_worker_runtime

let crypto =
  Runner.crypto
    ~encrypt_aes_gcm:(fun ~key:_ ~plaintext:_ -> Error "unavailable")
    ~decrypt_aes_gcm:(fun ~key:_ ~iv:_ ~ciphertext:_ -> Error "unavailable")
  |> Result.get_ok
;;

let secrets =
  Runner.secrets
    ~unlock_private_key:
      (fun
        ~managed_sync_origin:_ ~user_id:_ ~password:_ ~private_key_package:_ ->
      Error "unavailable")
    ~unlock_graph_key:(fun ~managed_sync_origin:_ ~user_id:_ ~encrypted_graph_key:_ ->
      Error "unavailable")
    ~load_wrapped_graph_key:(fun ~managed_sync_origin:_ ~user_id:_ ~graph_id:_ ->
      Error (Runner.Wrapped_graph_key_unavailable "unavailable"))
    ~verify_and_save_wrapped_graph_key:
      (fun
        ~managed_sync_origin:_ ~user_id:_ ~graph_id:_ ~encrypted_graph_key:_ ->
      Error "unavailable")
    ~delete_account_secrets:(fun ~managed_sync_origin:_ ~user_id:_ -> Ok ())
  |> Result.get_ok
;;

let dependencies =
  Service.dependencies
    ~overlay:(T.overlay_dependencies ())
    ~tls_authenticator:(Runner.system_tls_authenticator () |> Result.get_ok)
    ~secrets
    ~crypto
;;

let accepted = function
  | Worker.Accepted request_id -> request_id
  | Full | Not_ready | Stopping -> T.fail "worker request was not accepted"
;;

let await_response client request_id =
  let rec loop () =
    match Worker.For_testing.drain_events client ~max_events:64 |> List.find_map(function
      |Worker.Response{request_id=actual;outcome;_}when ID.Worker.Request_id.equal request_id actual->Some outcome
      |_->None)with
    |Some(Worker.Completed response)->response
    |Some(Failed message)->T.fail "expected completed response: %s" message
    |Some Cancelled->T.fail "expected response was canceled"
    |Some Shutdown->T.fail "Worker stopped before expected response"
    |None->Worker.For_testing.await_output client;loop() in
  loop()
;;

let with_client config run =
  let service = Service.create ~dependencies in
  let client =
    Worker_runtime.start ~runtime_epoch:(ID.Runtime.Epoch.of_int64 2_000L) service config
    |> Result.fold ~ok:Fun.id ~error:(fun message -> T.fail "%s" message)
  in
  Fun.protect ~finally:(fun () -> Worker_runtime.stop client) (fun () -> run client)
;;

let test_coordination_registration () =
  T.with_managed (fun fixture ->
    let config={fixture.config with response_budget_bytes=4096} in
    with_client config (fun client ->
    let updates=ref [] in
    let drain () =
      let events=Worker.For_testing.drain_events client ~max_events:64 in
      List.iter (function Worker.Push {payload=Service.Coordination_updates batch;_}->
        updates:=List.rev_append batch !updates | _ -> ()) events;
      events in
    let send request=
      let id=Worker.send client request |> accepted in
      let rec receive () =
        match drain () |> List.find_map (function
          | Worker.Response {request_id;outcome;_} when ID.Worker.Request_id.equal id request_id -> Some outcome
          | _ -> None) with
        | Some (Completed response) -> response
        | Some _ -> T.fail "coordination command did not complete"
        | None -> Worker.For_testing.await_output client;receive () in
      receive () in
    let baseline id = match send (Service.Register_coordination id) with
      | Service.Coordination_registered baseline -> baseline
      | _ -> T.fail "registration did not return a baseline" in
    let first=baseline 10L in
    T.require (first.registration=10L && first.baseline.state.residents=[])
      "empty baseline must be authoritative without an invented Open DB";
    T.require (first.limits.response_budget_bytes=config.response_budget_bytes)
      "baseline must retain effective configured response budget";
    let same=baseline 10L in
    T.require (same.baseline.version=first.baseline.version) "duplicate registration changed version";
    ignore(send (Service.Client_command (Restore_local_account {user_id="baseline-synthetic"})));
    let changed ()=List.exists (function Service.Coordination_snapshot next ->
      next.registration=10L && next.baseline.version>first.baseline.version
        && Option.is_some next.baseline.state.sync.account | _ -> false) !updates in
    let deadline=Unix.gettimeofday () +. 2. in
    while not(changed ()) && Unix.gettimeofday ()<deadline do
      ignore(drain ());Thread.delay 0.001
    done;
    T.require (changed ()) "registered state change was lost between sample and notification";
    (match send (Service.Release_coordination 10L) with
     | Coordination_released 10L -> () | _ -> T.fail "missing exact unregister ACK");
    (match send (Service.Release_coordination 20L) with
     | Coordination_released 20L -> () | _ -> T.fail "missing pre-registration release ACK");
    let id=Worker.send client (Service.Register_coordination 20L) |> accepted in
    let rec refusal () =
      match Worker.For_testing.drain_events client ~max_events:64 |> List.find_map (function
        | Worker.Response {request_id;outcome;_} when ID.Worker.Request_id.equal id request_id -> Some outcome
        | _ -> None) with
      | Some (Failed _) -> ()
      | Some _ -> T.fail "released registration was resurrected"
      | None -> Worker.For_testing.await_output client;refusal () in
    refusal ();
    let next=baseline 21L in
    T.require (next.registration=21L) "new binding was not admitted";
    ignore(send (Service.Release_coordination 10L));
    T.require ((baseline 21L).registration=21L) "old unregister retired a newer binding"))
;;

let test_host_handoff_real_service_single_use () =
  let module H=Logseq_db_worker_pure_reducer.Core.Host_handoff in
  T.with_managed(fun fixture->with_client fixture.config(fun client->
    let send request=await_response client(Worker.send client request |> accepted) in
    ignore(send(Service.Client_command(Restore_local_account{user_id="host-synthetic"})));
    let baseline=match send(Service.Register_coordination 71L)with
      |Coordination_registered value->value|_->T.fail "host baseline" in
    let owner=Option.get baseline.baseline.state.sync.account in
    let plan:Logseq_db_worker.host_plan={version=baseline.baseline.version;
      id=Logseq_db_types.Graph_types.Uuid.of_string "00000000-0000-4000-8000-000000079071" |> Result.get_ok;
      registration=71L;owner;change=H.Stop_connection;expected=Rrbvec.empty} in
    let receipt=match send(Service.Coordination_prepare_host_change plan)with
      |Coordination_host_prepared receipt->receipt|_->T.fail "missing actual host receipt" in
    T.require ((H.receipt_request receipt).id=plan.id) "actual receipt changed its handoff identity";
    (match send(Service.Coordination_confirm_host_change receipt)with
     |Coordination_host_confirmed(actual,false)->T.require(actual=receipt)"readback changed original receipt"
     |_->T.fail "unused actual permission did not read back false");
    (match send(Service.Coordination_apply_host_change receipt)with
     |Coordination_host_applied id->T.require(id=plan.id)"actual consumed ACK changed identity"
     |_->T.fail "missing actual consume ACK");
    for _=1 to 2 do
      (match send(Service.Coordination_confirm_host_change receipt)with
       |Coordination_host_confirmed(actual,true)->T.require(actual=receipt)"readback changed consumed receipt"
       |_->T.fail "actual consumed permission did not read back true")
    done;
    let id=Worker.send client(Service.Coordination_apply_host_change receipt) |> accepted in
    let rec terminal ()=match Worker.For_testing.drain_events client ~max_events:64 |> List.find_map(function
      |Worker.Response{request_id;outcome;_}when ID.Worker.Request_id.equal id request_id->Some outcome|_->None)with
      |Some(Worker.Failed _)->()|Some _->T.fail "same host permit consumed twice"
      |None->Worker.For_testing.await_output client;terminal() in terminal()))
;;

let test_managed_worker_starts_without_query_authority () =
  T.with_managed(fun fixture->with_client fixture.config(fun client->
    let id=Worker.send client Service.Get_graph_state |>accepted in
    (match await_response client id with
     |Service.Graph_state{phase=Logseq_db_worker.Graph_closed;graph_id=None;_}->()
     |_->T.fail "managed worker opened a graph before account selection");
    let id=Worker.send client(Service.Register_coordination 19L)|>accepted in
    match await_response client id with
    |Service.Coordination_registered baseline->
      T.require(baseline.baseline.state.sync.account=None && baseline.baseline.state.residents=[])
        "cold bootstrap invented execution authority before account selection"
    |_->T.fail "managed worker did not publish its authoritative cold baseline"))
;;

let test_managed_client_command_is_accepted () =
  T.with_managed (fun fixture ->
    with_client fixture.config (fun client ->
      let id =
        Worker.send
          client
          (Service.Client_command (Restore_local_account { user_id = "fixture-user" }))
        |> accepted
      in
      match await_response client id with
      | Service.Client_command_completed -> ()
      | _ -> T.fail "managed client command returned the wrong response"))
;;

let synthetic_unlock_prompt graph_id =
  let module C = Logseq_sync_pure_reducer.Core in
  let limits = C.limits ~maximum_response_bytes:Logseq_db_types.Limits.maximum_response_bytes
    ~maximum_artifact_bytes:1048576 ~submission_batch_size:32 |> Result.get_ok in
  let initial = C.config ~managed_sync_origin:(Uri.of_string "https://example.invalid") ~limits
    |> Result.get_ok |> C.initial |> Result.get_ok in
  let permitted = C.step initial (C.Sign_in_requested
    { account_generation = 0; presentation_generation = 0 }) in
  let auth = C.step permitted.next (C.Account_authenticated { user_id = Some "synthetic-user" }) in
  let graph : C.graph = { graph_id; name = "Private Journal"; encrypted = true
    ; schema = { major = 65; minor = 33; exact = true } } in
  let catalog = List.find_map (function
    | C.Run (C.Request (ticket, C.Fetch_catalog _)) -> Some (C.step auth.next
        (C.Runner_completed (C.Completion (ticket, Ok [graph]))))
    | _ -> None) auth.effects |> Option.get in
  let selected = C.step catalog.next (C.Graph_selected graph_id) in
  let mirror = List.find_map (function C.Delegate (C.Inspect_mirror request) -> Some request
    | _ -> None) selected.effects |> Option.get in
  let local = C.step selected.next (C.Mirror_inspected (C.Mirror_available mirror)) in
  let prepare = List.find_map (function
    | C.Run (C.Request (ticket, C.Load_and_unlock_graph_key _)) -> Some (C.step local.next
        (C.Runner_completed (C.Completion (ticket, Error (C.Effect_failed "synthetic missing key")))))
    | _ -> None) local.effects |> Option.get in
  let wrapped = List.find_map (function
    | C.Run (C.Request (ticket, C.Fetch_e2ee_graph_key _)) -> Some (C.step prepare.next
        (C.Runner_completed (C.Completion (ticket, Ok "synthetic-wrapped"))))
    | _ -> None) prepare.effects |> Option.get in
  List.find_map (function
    | C.Run (C.Request (ticket, C.Fetch_e2ee_user_keys _)) -> Some (C.step wrapped.next
        (C.Runner_completed (C.Completion (ticket, Ok "synthetic-package"))))
    | _ -> None) wrapped.effects |> Option.get
;;

let test_unlock_ignored_logging () =
  let path = Filename.temp_file "journal-unlock-worker-log-" "" in
  let saved = Unix.dup Unix.stderr in
  let output = Unix.openfile path [Unix.O_WRONLY; Unix.O_TRUNC] 0o600 in
  let previous = Sys.getenv_opt "JOURNAL_UNLOCK_DIAGNOSTICS" in
  Unix.putenv "JOURNAL_UNLOCK_DIAGNOSTICS" "1";
  Unix.dup2 output Unix.stderr;
  let read () = flush stderr; In_channel.with_open_bin path In_channel.input_all in
  let contains text value =
    let n = String.length value in
    let rec loop i = i + n <= String.length text
      && (String.sub text i n = value || loop (i + 1)) in loop 0
  in
  Fun.protect ~finally:(fun () ->
    flush stderr; Unix.dup2 saved Unix.stderr; Unix.close saved; Unix.close output;
    Unix.putenv "JOURNAL_UNLOCK_DIAGNOSTICS" (Option.value previous ~default:"");
    Sys.remove path)
    (fun () ->
      T.with_managed (fun fixture ->
        with_client fixture.config (fun client ->
          let id = Worker.send client (Service.Client_command
            (Submit_e2ee_password
              (Logseq_sync_pure_reducer.Core.unlock_challenge
                (Logseq_sync_pure_reducer.Core.state
                  (synthetic_unlock_prompt (Logseq_db_types.Graph_types.Uuid.of_string
                    "00000000-0000-0000-0000-000000000901" |> Result.get_ok)).next).snapshot.unlock
                |> Option.get, "LOG_SECRET_PASSWORD"))) |> accepted in
          (match await_response client id with
           | Service.Client_command_completed -> ()
           | _ -> T.fail "password queue acknowledgement changed");
          let deadline = Unix.gettimeofday () +. 2. in
          while not (contains (read ()) "decision=ignored") && Unix.gettimeofday () < deadline do
            Unix.sleepf 0.002
          done));
      let logs = read () in
      List.iter (fun value -> T.require (contains logs value) "missing unlock observation: %s" value)
        [ "source=queue"; "request_id="; "source=core"; "decision=ignored"
        ; "challenge_advertised=false" ];
      T.require (not (contains logs "LOG_SECRET_PASSWORD")) "worker diagnostics leaked the password")
;;

module Mailbox = Logseq_db_worker_lui.Journal_bounded_mailbox.Coalesced
module Transfer = Logseq_sync_pure_reducer.Asset_transfer

let asset_scope generation : Service.asset_scope =
  { account =
      { managed_sync_origin = Uri.of_string "https://api.logseq.io"
      ; user_id = "fixture-user"
      ; account_generation = 1
      ; presentation_generation = 1
      ; lifecycle_generation = 1L
      }
  ; graph_id =
      Logseq_db_types.Graph_types.Uuid.of_string "00000000-0000-4000-8000-999999999999"
      |> Result.get_ok
  ; graph_generation = generation
  }
;;

let asset_uuid suffix =
  Logseq_db_types.Graph_types.Uuid.of_string
    (Printf.sprintf "00000000-0000-4000-8000-%012d" suffix)
  |> Result.get_ok
;;

let test_release_requires_physical_ack () =
  T.with_managed(fun fixture->with_client fixture.config(fun client->
    let request_id=Worker.send client
      (Service.Release_asset_file{scope=asset_scope 1;handle="synthetic-unowned-lease"}) |> accepted in
    let rec terminal () =
      match Worker.For_testing.drain_events client ~max_events:64 |> List.find_map(function
        | Worker.Response{request_id=actual;outcome;_}
          when ID.Worker.Request_id.equal request_id actual -> Some outcome
        | _->None) with
      | Some outcome->outcome
      | None->Worker.For_testing.await_output client;terminal() in
    T.require (match terminal() with Worker.Failed _->true|_->false)
      "retired scope cannot fabricate a successful physical release ACK"))
;;

let test_discarded_asset_result_keeps_actual_lease_owner () =
  let scope=asset_scope 1 in
  let actual=Service.Asset_file(Some("retained-lease","/synthetic/preview")) in
  T.require(Service.discarded_asset_retain
    (Acquire_asset_file{scope;handle="lookup-handle"})actual=Some(scope,"retained-lease"))
    "discard cleanup used the lookup capability instead of the acquired lease";
  let operation=asset_uuid 99 in
  T.require(Service.discarded_asset_retain(Acquire_imported_file{scope;operation})actual=Some(scope,"retained-lease"))
    "imported acquisition lost its exact lease owner";
  let source:Logseq_db_types.Asset_import.t={operation;asset=asset_uuid 98;replace_reference=None;
    target=asset_uuid 97;local_mutation=asset_uuid 96;metadata_mutation=asset_uuid 95;
    source_file="/synthetic/source";title="source";file_type="text/plain"; journal_day=None } in
  let asset=Logseq_db_types.Asset_descriptor.create ~uuid:source.asset ~source:(Managed None)
    ~current_checksum:None ~size:None ~dimensions:None |> Result.get_ok in
  let receipt:Logseq_db_worker.import_receipt={operation;graph_generation=scope.graph_generation;
    scope;target=source.target;asset;file_type=source.file_type;preview=Some("import-preview-lease","/synthetic/preview")} in
  T.require(Service.discarded_asset_retain(Import_asset{graph_generation=scope.graph_generation;source})
    (Asset_imported(Ok receipt))=Some(scope,"import-preview-lease"))
    "discarded import preview did not transfer the actual result lease";
  T.require(Service.discarded_asset_retain(Acquire_asset_file{scope;handle="lookup-handle"})(Asset_file None)=None)
    "missing resource fabricated a cleanup capability";
  T.require(Service.discarded_asset_retain(Import_asset{graph_generation=scope.graph_generation;source})
    (Asset_imported(Error "failed"))=None) "failed import fabricated a cleanup capability"
;;

let notice_descriptor asset =
  Logseq_db_types.Asset_descriptor.create ~uuid:asset ~source:(Managed None)
    ~current_checksum:None ~size:None ~dimensions:None |> Result.get_ok
;;

let availability scope consumer asset state =
  Service.Asset_notice
    (scope, Asset_availability { consumer; asset; descriptor=notice_descriptor asset; availability = state })
;;

let collect_asset_burst pushes =
  let mailbox = Mailbox.create ~capacity:6 in
  List.iter
    (fun push ->
       ignore
         (Mailbox.push
            ~merge:(Service.coalesce_push ~topic:(ID.Worker.Push_topic.of_int 5))
            mailbox
            ~topic:5
            push))
    pushes;
  Mailbox.drain mailbox ~max_items:6
  |> List.concat_map (fun (_, push) -> Service.asset_notices push)
;;

let test_ready_survives_acceptance () =
  let scope = asset_scope 1 in
  let ready = availability scope "visible" (asset_uuid 1) (Ready "cached") in
  let accepted = Service.Asset_notice (scope, Asset_demand_accepted "visible") in
  T.require
    (collect_asset_burst [ ready; accepted ]
     = [ ( scope
         , Asset_availability
             { consumer = "visible"; asset = asset_uuid 1; descriptor=notice_descriptor(asset_uuid 1); availability = Ready "cached" }
         )
       ; scope, Asset_demand_accepted "visible"
       ])
    "Ready must survive demand acceptance in the same asset topic"
;;

let test_assets_consumers_and_scopes_survive () =
  let scope = asset_scope 1 in
  let next_scope = asset_scope 2 in
  let pushes =
    [ availability scope "a" (asset_uuid 1) (Ready "first")
    ; availability scope "a" (asset_uuid 2) (Ready "second")
    ; availability scope "b" (asset_uuid 1) (Ready "shared")
    ; availability next_scope "a" (asset_uuid 1) (Ready "new-graph")
    ; Service.Asset_notice (scope, Asset_capacity_available)
    ]
  in
  T.require
    (List.length (collect_asset_burst pushes) = 5)
    "Distinct assets, consumers, graph scopes and capacity must not overwrite each other"
;;

let test_retry_keeps_latest_fact_in_arrival_order () =
  let scope = asset_scope 1 in
  let asset = asset_uuid 1 in
  let failed =
    Transfer.Failed { failure = Not_found; attempts = 1; retry_scheduled = false }
  in
  let collected =
    collect_asset_burst
      [ availability scope "a" asset failed
      ; Service.Asset_notice (scope, Asset_backpressure "a")
      ; availability scope "a" asset Queued
      ; availability scope "a" asset (Ready "retried")
      ; Service.Asset_notice (scope, Asset_demand_accepted "a")
      ]
  in
  T.require
    (collected
     = [ ( scope
         , Asset_availability { consumer = "a"; asset; descriptor=notice_descriptor asset; availability = Ready "retried" } )
       ; scope, Asset_demand_accepted "a"
       ])
    "Retry should replace only the same fact, keeping Ready and latest admission ordered"
;;

let test_uploads_do_not_erase_downloads () =
  let scope = asset_scope 1 in
  let upload operation status =
    Service.Asset_notice
      ( scope
      , Upload_status
          { operation = asset_uuid operation
          ; asset = asset_uuid 1
          ; target = asset_uuid 3
          ; title = "Fixture upload"
          ; status
          ; local_committed = false
          } )
  in
  let result =
    collect_asset_burst
      [ availability scope "a" (asset_uuid 1) (Ready "download")
      ; upload 10 Preparing
      ; upload 11 Sending
      ; upload 10 Uploaded
      ]
  in
  T.require
    (List.length result = 3)
    "Upload operations and download availability must retain independent latest facts"
;;

let test_pending_asset_facts_have_hard_bound () =
  let scope = asset_scope 1 in
  let pushes =
    List.init 4097 (fun index ->
      availability scope (string_of_int index) (asset_uuid 1) Queued)
  in
  let exhausted =
    try
      ignore (collect_asset_burst pushes);
      false
    with
    | Failure message -> message = "Worker pending asset fact limit exceeded"
  in
  T.require
    exhausted
    "Asset burst overflow must fail explicitly instead of dropping facts"
;;

let test_snapshot_topics_still_replace () =
  let mailbox = Mailbox.create ~capacity:1 in
  ignore (Mailbox.push mailbox ~topic:0 1);
  ignore (Mailbox.push mailbox ~topic:0 2);
  T.require
    (Mailbox.drain mailbox ~max_items:1 = [ 0, 2 ])
    "Ordinary snapshot topics should retain their latest value"
;;

let test_retry_without_foreground () =
  let module Background = Logseq_db_worker_lui.Journal_background in
  let module Cognito = Logseq_db_worker_lui.Journal_cognito_session in
  let origin = "https://api.logseq.io" in
  let graph_id = (asset_scope 1).graph_id in
  let owner =
    let unsupported = Error (Cognito.Failure `Null) in
    Cognito.create ~now:Unix.gettimeofday
      { configuration = (fun () -> Ok { issuer = origin; client_id = "fixture"; redirect_uri = "app:test" })
      ; load = (fun () -> Ok (Some {|{"idToken":"id","accessToken":"access","refreshToken":"refresh","userID":"fixture-user","issuer":"https://api.logseq.io","clientID":"fixture","expiresAt":4000000000}|}))
      ; save = (fun _ -> unsupported); clear = (fun () -> Ok ())
      ; retire_legacy = (fun () -> Ok ()); changed = ignore
      ; request = (fun _ _ -> unsupported)
      ; verify_rs256 = (fun ~modulus:_ ~exponent:_ ~message:_ ~signature:_ -> unsupported)
      }
  in
  let publish context generation local_access failure applied_server_t =
    let scope = asset_scope generation in
    let snapshot : Service.snapshot =
      { sync_phase = Offline; catalog = []; selected_graph = Some graph_id
      ; resident_graphs = [graph_id]; resident_scopes = [scope]; applied_server_t
      ; timeline_presentation_pending = true; local_deletion = None
      ; unlock = Unlock_inactive; last_error = None; last_error_attention = None
      ; startup =
          { authenticated = false; local_access; network_phase = Local_only
          ; catalog_loading = false; awaiting_selection = false; restoring_local = false
          ; bootstrapping = false; awaiting_e2ee_password = false; failure
          ; account_generation = 1; graph_generation = generation; presentation_generation = 1
          }
      }
    in
    Worker.Request_context.emit context ~topic:Service.manager_topic
      (Service.Client_state_changed { snapshot; diagnostics = { groups = [] } })
  in
  let service =
    Worker.Service.create ~push_topic_count:11 ~concurrency:Serial
      ~init:(fun _ _ -> Ok ())
      ~handle:(fun context () request ->
        let ready failure = publish context 2 Local_available failure
            (Some Logseq_db_types.Server_cursor.zero) in
        (match request with
         | Service.Client_command (Restore_local_account _) ->
           publish context 1 (Local_unavailable Local_restore_failed) (Some During_local_restore) None
         | Client_command (Begin_online_recovery _) -> ready None
         | Client_command (Background_granted { task; _ }) ->
           ready (Some (if task.task_id = 2L then During_catalog else During_bootstrap));
           Worker.Request_context.emit context ~topic:Service.background_topic
             (Service.Background_finished (Rrbvec.singleton (task, Logseq_sync_pure_reducer.Core.System_expired)))
         | _ -> ());
        Ok Service.Client_command_completed)
      ~shutdown:ignore ()
  in
  T.with_managed (fun fixture ->
    let background = Background.start ~service ~config:fixture.config ~cognito:owner
        ~load_binding:(fun () -> Ok (Some ("fixture-user", origin))) ~wakeup:ignore () |> Result.get_ok in
    let run task_id reason =
      T.require (Background.deliver background ~task_id) "delivery refused";
      let deadline = Unix.gettimeofday () +. 5. in
      let rec await () =
        Background.pump background;
        match Background.take_outcome background with
        | Some outcome -> outcome
        | None when Unix.gettimeofday () < deadline -> Unix.sleepf 0.001; await ()
        | None -> T.fail "background task %Ld stalled" task_id
      in
      let outcome = await () in
      T.require (outcome.next_wake = After_seconds 300) "lost retry after task %Ld" task_id;
      T.require (outcome.task_id = task_id && outcome.reason = reason)
        "task %Ld did not reach the expected recovery stage" task_id
    in
    Fun.protect ~finally:(fun () -> Background.stop background) (fun () ->
      run 1L Local_restore_failed;
      run 2L System_expired;
      run 3L System_expired;
      run 4L System_expired))
;;

let test_background_completions_survive_coalescing () =
  let module Sync = Logseq_sync_pure_reducer.Core in
  let first : Sync.background_task =
    { task_id = 1L; graph = asset_scope 1; lifecycle_generation = 2L }
  in
  let second = { first with task_id = 2L } in
  let completed = first, Sync.Completed in
  let expired = second, Sync.System_expired in
  let mailbox = Mailbox.create ~capacity:1 in
  List.iter (fun completion ->
    ignore (Mailbox.push mailbox ~topic:0
      ~merge:(Service.coalesce_push ~topic:Service.background_topic)
      (Service.Background_finished (Rrbvec.singleton completion))))
    [completed; expired];
  match Mailbox.drain mailbox ~max_items:1 with
  | [_, Service.Background_finished results] ->
    T.require (Rrbvec.to_list results = [completed; expired])
      "Both background completions must retain their task identity and result"
  | _ -> T.fail "expected pending background completions"
;;

let control_wait label predicate =
  let deadline = Unix.gettimeofday () +. 2. in
  while (not (predicate ())) && Unix.gettimeofday () < deadline do
    Unix.sleepf 0.001
  done;
  T.require (predicate ()) label
;;

let test_discarded_success_is_settled ?(slow = false) ending () =
  let started = Atomic.make false
  and release = Atomic.make false in
  let live = Atomic.make 0
  and discarded = Atomic.make 0
  and settled = Atomic.make 0 in
  let cleanup_started = Atomic.make false
  and cleanup_release = Atomic.make (not slow)
  and shutdown_called = Atomic.make false in
  let service =
    Worker.Service.create
      ~push_topic_count:1
      ~concurrency:Serial
      ~init:(fun context () -> Ok (Worker.Session_context.clock context))
      ~handle:(fun context _ value ->
        if ending = `Finalizer_failure
        then
          Eio.Switch.on_release (Worker.Request_context.switch context) (fun () ->
            failwith "synthetic resource finalizer failure");
        Eio.Cancel.protect (fun () ->
          Atomic.incr live;
          Atomic.set started true;
          while not (Atomic.get release) do
            Eio.Time.Mono.sleep (Worker.Request_context.clock context) 0.001
          done;
          Ok value))
      ~discard_response:(fun clock ~request_id:_ request response ->
        Atomic.set cleanup_started true;
        while not (Atomic.get cleanup_release) do
          Eio.Time.Mono.sleep clock 0.001
        done;
        T.require (request = response) "discard cleanup changed produced result";
        Atomic.incr discarded;
        Atomic.decr live)
      ~request_settled:(fun _ ~request_id:_ _ ->
        T.require (Atomic.get discarded = if ending = `Complete || ending = `Creator_failure then 0 else 1)
          "creator completion overtook actual discard cleanup";
        if ending=`Creator_failure then failwith "synthetic creator ledger failure";
        Atomic.incr settled)
      ~shutdown:(fun _ ->
        Atomic.set shutdown_called true;
        Atomic.set live 0)
      ()
  in
  let client =
    Worker_runtime.start ~runtime_epoch:(ID.Runtime.Epoch.of_int64 2190L) service ()
    |> Result.get_ok
  in
  Fun.protect
    ~finally:(fun () ->
      Atomic.set release true;
      Atomic.set cleanup_release true;
      Worker_runtime.stop client)
    (fun () ->
       let id = Worker.send client 7 |> accepted in
       control_wait "protected resource operation started" (fun () -> Atomic.get started);
       (match ending with
        | `Cancel -> Worker.cancel client ~request_id:id
        | `Stop -> Worker.Private.request_stop client
        | `Complete | `Finalizer_failure | `Creator_failure -> ());
       Atomic.set release true;
       if slow
       then (
         control_wait "discard cleanup has started" (fun () -> Atomic.get cleanup_started);
         T.require
           (not (Atomic.get shutdown_called))
           "Service shutdown overtook yielding discard cleanup";
         T.require (Atomic.get settled=0) "creator was marked settled during physical discard cleanup";
         T.require
           (not
              (List.exists
                 (function
                   | Worker.Response _ | Terminal _ -> true
                   | _ -> false)
                 (Worker.For_testing.drain_events client ~max_events:64)))
           "terminal became visible before yielding discard cleanup settled";
         Atomic.set cleanup_release true);
       let terminal = ref None in
       control_wait "resource operation reaches one visible terminal" (fun () ->
         List.iter
           (function
             | Worker.Response { request_id; outcome; _ } when request_id = id ->
               T.require (!terminal = None) "resource terminal published twice";
               terminal := Some outcome;
               T.require (Atomic.get settled=(if ending=`Creator_failure then 0 else 1))
                 "accepted creator did not settle exactly once before its terminal";
               T.require
                 (Atomic.get discarded = if ending = `Complete then 0 else 1)
                 "successful discarded result was not settled before terminal publication"
             | _ -> ())
           (Worker.For_testing.drain_events client ~max_events:64);
         Option.is_some !terminal);
       T.require
         (match ending, !terminal with
          | `Cancel, Some Worker.Cancelled
          | `Stop, Some Shutdown
          | `Complete, Some (Completed 7)
          | (`Finalizer_failure | `Creator_failure), Some (Failed _) -> true
          | _ -> false)
         "cleanup changed cancellation/stop/normal delivery semantics";
       T.require
         (ending <> `Complete || Atomic.get live = 1)
         "delivered resource was released as an orphan")
;;

let test_queued_creators_settle_without_starting () =
  let entered=Atomic.make false and release=Atomic.make false in
  let handled=Atomic.make 0 and settled=Array.init 4(fun _->Atomic.make 0) in
  let service=Worker.Service.create ~push_topic_count:1 ~concurrency:Serial
    ~init:(fun _ ()->Ok())
    ~handle:(fun _ () value->
      Atomic.incr handled;Atomic.set entered true;
      while not(Atomic.get release) do Domain.cpu_relax() done;
      Ok value)
    ~request_settled:(fun () ~request_id:_ value->Atomic.incr settled.(value))
    ~shutdown:(fun ()->()) () in
  let client=Worker_runtime.start ~runtime_epoch:(ID.Runtime.Epoch.of_int64 2191L) service () |> Result.get_ok in
  Fun.protect ~finally:(fun()->Atomic.set release true;Worker_runtime.stop client)(fun()->
    ignore(Worker.send client 1 |> accepted);
    control_wait "first creator entered" (fun()->Atomic.get entered);
    let cancelled=Worker.send client 2 |> accepted in
    Worker.cancel client ~request_id:cancelled;
    ignore(Worker.send client 3 |> accepted);
    Worker.Private.request_stop client;
    Atomic.set release true;
    control_wait "all accepted creators settled" (fun()->
      Array.for_all(fun n->Atomic.get n=1)(Array.sub settled 1 3));
    T.require(Atomic.get handled=1) "queued cancelled/stopped creator was executed")
;;

type control_request =
  | Data of int
  | Reply of Worker.control_ticket * int
  | Latest of int
  | Crash of Worker.control_ticket

let control_fixture ?(fail_init = false) ?(crash = fun () -> failwith "controlled control failure") () =
  let ticket = Atomic.make None in
  let replies = Atomic.make 0
  and latest = Atomic.make (-1) in
  let control_count = Atomic.make 0 in
  let service =
    Worker.Service.create
      ~push_topic_count:1
      ~control_topic_count:2
      ~concurrency:(Worker.Service.Concurrent { max_in_flight = 2 })
      ~classify_control:(function
        | Reply (ticket, _) | Crash ticket -> Some (Worker.Reply ticket)
        | Latest value ->
          Some
            (Worker.Latest { topic = 1; key = string_of_int value; invalidates = None })
        | Data _ -> None)
      ~init:(fun context () ->
        Atomic.set ticket (Worker.Session_context.issue_control context ~topic:0);
        if fail_init then Error "controlled startup error" else Ok (Eio.Promise.create ()))
      ~handle:(fun _ (gate, _) -> function
         | Data value ->
           Eio.Promise.await gate;
           Ok value
         | Latest value ->
           T.require
             (Atomic.get latest >= value)
             "data waits for its latest control version";
           Ok value
         | Reply _ | Crash _ -> Error "control must use the control API")
      ~handle_control:(fun (_, resolve) -> function
         | Reply (_, _) ->
           Atomic.incr replies;
           Atomic.incr control_count;
           ignore (Eio.Promise.try_resolve resolve () : bool)
         | Latest value ->
           Atomic.set latest value;
           Atomic.incr control_count
         | Crash _ -> crash ()
         | Data _ -> invalid_arg "data is not a short control")
      ~shutdown:(fun (_, resolve) -> ignore (Eio.Promise.try_resolve resolve () : bool))
      ()
  in
  service, ticket, replies, latest, control_count
;;

let with_control_fixture ?crash run =
  let service, ticket, replies, latest, control_count = control_fixture ?crash () in
  let client =
    Worker_runtime.start ~runtime_epoch:(ID.Runtime.Epoch.of_int64 2200L) service ()
    |> Result.get_ok
  in
  Fun.protect
    ~finally:(fun () -> Worker_runtime.stop client)
    (fun () -> run client (Option.get (Atomic.get ticket)) replies latest control_count)
;;

let data_capacity = 128

let test_control_bypasses_full_data_and_waiting_handlers () =
  with_control_fixture (fun client ticket replies _ _ ->
    let ids = List.init data_capacity (fun i -> Worker.send client (Data i) |> accepted) in
    control_wait "all data permits are occupied" (fun () ->
      let metrics = Worker.Private.metrics (Worker.Private.pack_client client) in
      metrics.active_handlers = 2 && metrics.waiting_request_fibers = data_capacity - 2);
    T.require
      (Worker.send client (Data data_capacity) = Worker.Full)
      "data backpressure remains Full";
    T.require
      (Worker.send_control client (Reply (ticket, 1)) = Worker.Control_accepted)
      "reply bypasses all data capacity";
    control_wait "reply executes without a data permit" (fun () -> Atomic.get replies = 1);
    for _ = 1 to 10000 do
      T.require
        (Worker.send_control client (Reply (ticket, 2)) = Worker.Control_duplicate)
        "duplicate reply is not queued"
    done;
    T.require
      (Worker.For_testing.pending_control_count client <= 2)
      "control storage is bounded";
    control_wait "all data responds without draining first" (fun () ->
      Worker.For_testing.pending_output_count client = data_capacity);
    T.require
      (Worker.send client (Data (data_capacity + 1)) = Worker.Full)
      "control did not steal or enlarge data reservations";
    let events = Worker.For_testing.drain_events client ~max_events:data_capacity in
    let completed =
      List.filter_map
        (function
          | Worker.Response { request_id; outcome = Completed value; _ } ->
            Some (request_id, value)
          | _ -> None)
        events
    in
    T.require (List.length completed = data_capacity) "every accepted data request completes once";
    List.iteri
      (fun i id ->
         T.require (List.mem (id, i) completed) "ordinary response identities survive")
      ids;
    T.require (Atomic.get replies = 1) "first answer wins")
;;

let test_control_client_epoch_and_stop () =
  let old_ticket = ref None
  and old_client = ref None in
  with_control_fixture (fun client ticket _ _ _ ->
    old_ticket := Some ticket;
    old_client := Some client);
  T.require
    (Worker.send_control (Option.get !old_client) (Reply (Option.get !old_ticket, 1))
     = Worker.Control_stopping)
    "old stopped session cannot accept control";
  with_control_fixture (fun client ticket replies _ _ ->
    T.require
      (Worker.send_control client (Reply (Option.get !old_ticket, 1))
       = Worker.Control_stale)
      "same runtime epoch does not transfer a capability";
    T.require
      (Worker.send_control client (Reply (ticket, 1)) = Worker.Control_accepted)
      "fresh session accepts its own reply";
    control_wait "fresh reply applied" (fun () -> Atomic.get replies = 1);
    Worker.Private.request_stop client;
    T.require
      (Worker.For_testing.pending_control_count client = 0)
      "stop clears all retained controls";
    T.require
      (Worker.send_control client (Latest 5) = Worker.Control_stopping)
      "stop has priority over control traffic")
;;

let test_control_preserves_encoded_failure () =
  let module D = Logseq_db_types.Failure_diagnostic in
  let module Codec = Logseq_db_storage.Logseq_sqlite_codec in
  List.iter (fun (codec_error, related) ->
    let detail = Codec.diagnostic_error codec_error |> D.decode |> Option.get in
    T.require (D.source_class detail = "unknown") "regression requires a classified reason without a source";
    let detail = if related then D.with_related detail
      (D.create ~operation:"closeDatabase" ~reason:"closeFailed" ~source:"database is locked" ())
      else detail in
    with_control_fixture ~crash:(fun () -> invalid_arg (D.encode detail))
      (fun client ticket _ _ _ ->
        T.require (Worker.send_control client (Crash ticket) = Worker.Control_accepted)
          "encoded failure callback accepted";
        let terminal = ref false in
        control_wait "encoded failure reaches terminal" (fun () ->
          List.iter (function
            | Worker.Terminal {error;_} ->
              T.require (error = D.message detail)
                "terminal must retain codec reason and related failure despite unknown source";
              terminal := true
            | _ -> ()) (Worker.For_testing.drain_events client ~max_events:64);
          !terminal)))
    [Codec.Unsupported_tag "PRIVATE_SYNTHETIC_TAG", false;
     Codec.Malformed_transit "PRIVATE_SYNTHETIC_PAYLOAD", true]
;;

let test_control_cancel_and_failure () =
  with_control_fixture (fun client ticket _ _ _ ->
    let cancelled = Worker.send client (Data 1) |> accepted in
    let blocked = Worker.send client (Data 2) |> accepted in
    control_wait "both handlers wait" (fun () ->
      (Worker.Private.metrics (Worker.Private.pack_client client)).active_handlers = 2);
    Worker.cancel client ~request_id:cancelled;
    let outcomes = ref [] in
    control_wait "cancel bypasses handler saturation" (fun () ->
      outcomes := Worker.For_testing.drain_events client ~max_events:64 @ !outcomes;
      List.exists
        (function
          | Worker.Response { request_id; outcome = Cancelled; _ } ->
            request_id = cancelled
          | _ -> false)
        !outcomes);
    T.require
      (Worker.send_control client (Reply (ticket, 1)) = Worker.Control_accepted)
      "control survives a data cancellation";
    control_wait "other data completes" (fun () ->
      outcomes := Worker.For_testing.drain_events client ~max_events:64 @ !outcomes;
      List.exists
        (function
          | Worker.Response { request_id; outcome = Completed 2; _ } ->
            request_id = blocked
          | _ -> false)
        !outcomes));
  with_control_fixture (fun client ticket _ _ _ ->
    ignore (Worker.send client (Data 1) |> accepted);
    T.require
      (Worker.send_control client (Crash ticket) = Worker.Control_accepted)
      "control exception is exercised";
    let terminal = ref false in
    control_wait "control exception reaches terminal" (fun () ->
      List.iter
        (function
          | Worker.Terminal {error;_} ->
            T.require (error = "workerOperation: Resource could not be opened. Cause: An operation raised Failure.")
              "control exception must preserve its safe category without its raw payload";
            terminal := true
          | _ -> ())
        (Worker.For_testing.drain_events client ~max_events:64);
      !terminal);
    T.require
      (Worker.For_testing.pending_control_count client = 0)
      "terminal clears control payloads");
  let service, _, _, _, _ = control_fixture ~fail_init:true () in
  let client, _ =
    Worker.Private.prepare
      ~runtime_epoch:(ID.Runtime.Epoch.of_int64 2201L)
      ~worker_generation:(ID.Worker.Generation.of_int64 1L)
      service
      ()
  in
  T.require
    (Worker.send_control client (Latest 1) = Worker.Control_not_ready)
    "starting state admits no control";
  Worker.Private.request_stop client;
  T.require
    (Worker.For_testing.pending_control_count client = 0)
    "startup cancellation has no retained payload";
  T.require
    (Result.is_error
       (Worker_runtime.start ~runtime_epoch:(ID.Runtime.Epoch.of_int64 2202L) service ()))
    "startup failure returns an error"
;;

let test_control_pressure_is_bounded_and_fair () =
  with_control_fixture (fun client ticket _ latest count ->
    ignore (Worker.send_control client (Reply (ticket, 1)));
    let completed = ref 0
    and accepted_data = ref 0 in
    for i = 1 to 5000 do
      ignore (Worker.send_control client (Latest i));
      let request = if i mod 8 = 0 then Latest i else Data i in
      (match Worker.send client request with
       | Accepted _ -> incr accepted_data
       | Full -> ()
       | _ -> T.fail "worker unexpectedly stopped");
      List.iter
        (function
          | Worker.Response { outcome = Completed _; _ } -> incr completed
          | _ -> ())
        (Worker.For_testing.drain_events client ~max_events:64);
      T.require
        (Worker.For_testing.pending_control_count client <= 2)
        "fixed control capacity under producer pressure";
      if i mod 32 = 0 then Unix.sleepf 0.0001
    done;
    T.require (!completed > 0) "data makes progress while control production continues";
    control_wait "final latest control state is applied" (fun () ->
      Atomic.get latest = 5000);
    control_wait "all accepted data drains" (fun () ->
      List.iter
        (function
          | Worker.Response { outcome = Completed _; _ } -> incr completed
          | _ -> ())
        (Worker.For_testing.drain_events client ~max_events:64);
      !completed = !accepted_data);
    T.require (Atomic.get count <= 5001) "no extra or duplicated control execution")
;;

let test_control_barrier ~ending () =
  let applied = Atomic.make (-1)
  and handled = Atomic.make []
  and ready = Atomic.make false
  and start = Atomic.make false
  and paused = Atomic.make false
  and resume = Atomic.make false
  and finished = Atomic.make false in
  let service =
    Worker.Service.create
      ~push_topic_count:1
      ~control_topic_count:5
      ~concurrency:Worker.Service.Serial
      ~classify_control:(function
        | Latest value ->
          Some (Worker.Latest { topic = value; key = "state"; invalidates = None })
        | Data _ | Reply _ | Crash _ -> None)
      ~init:(fun _ () -> Ok ())
      ~handle:(fun _ () -> function
         | Latest value | Data value ->
           Atomic.set handled (value :: Atomic.get handled);
           Ok value
         | _ -> Error "unexpected request")
      ~handle_control:(fun () -> function
         | Latest 4 when ending = `Failure -> failwith "barrier control failure"
         | Latest value -> Atomic.set applied value
         | _ -> failwith "unexpected control")
      ~shutdown:(fun () -> ())
      ()
  in
  let client, startup =
    Worker.Private.prepare
      ~runtime_epoch:(ID.Runtime.Epoch.of_int64 2250L)
      ~worker_generation:(ID.Worker.Generation.of_int64 1L)
      service
      ()
  in
  let worker =
    Domain.spawn (fun () ->
      let result =
        Logseq_db_worker_lui.Journal_worker_eio_backend.run (fun environment ->
          Eio.Switch.run (fun session_switch ->
            Worker.Private.run_session
              startup
              ~environment
              ~session_switch
              ~on_startup:(fun result ->
                T.require (Result.is_ok result) "barrier service started";
                Atomic.set ready true;
                control_wait "release barrier startup" (fun () -> Atomic.get start))
              ~on_idle_wait:(fun () -> ())
              ~on_yield:(fun () ->
                if
                  ending <> `Complete
                  && Atomic.get applied = 3
                  && (Worker.Private.metrics (Worker.Private.pack_client client))
                       .active_handlers
                     = 1
                then (
                  Atomic.set paused true;
                  control_wait "release barrier scheduler pause" (fun () ->
                    Atomic.get resume)))))
      in
      Atomic.set finished true;
      result)
  in
  Fun.protect
    ~finally:(fun () ->
      Atomic.set start true;
      Atomic.set resume true;
      Worker.Private.request_stop client;
      ignore (Domain.join worker))
    (fun () ->
       control_wait "barrier host ready" (fun () -> Atomic.get ready);
       for topic = 0 to 3 do
         T.require
           (Worker.send_control client (Latest topic) = Worker.Control_accepted)
           "preceding controls accepted"
       done;
       let first = Worker.send client (Latest 4) |> accepted in
       let second = Worker.send client (Data 5) |> accepted in
       Atomic.set start true;
       if ending <> `Complete
       then (
         control_wait "serial permit waits for control version" (fun () ->
           Atomic.get paused);
         T.require (Atomic.get handled = []) "no data handler bypasses the barrier";
         (match ending with
          | `Cancel -> Worker.cancel client ~request_id:first
          | `Stop -> Worker.Private.request_stop client
          | `Failure | `Complete -> ());
         Atomic.set resume true);
       let events = ref [] in
       control_wait "barrier produces both terminal request outcomes" (fun () ->
         events := Worker.For_testing.drain_events client ~max_events:64 @ !events;
         List.length
           (List.filter
              (function
                | Worker.Response _ -> true
                | _ -> false)
              !events)
         = 2);
       let has id outcome =
         List.exists
           (function
             | Worker.Response { request_id; outcome = actual; _ } ->
               request_id = id && actual = outcome
             | _ -> false)
           !events
       in
       match ending with
       | `Complete ->
         T.require
           (Atomic.get handled = [ 5; 4 ])
           "serial data order survives control wait";
         T.require
           (has first (Worker.Completed 4) && has second (Worker.Completed 5))
           "both data requests complete"
       | `Cancel ->
         T.require
           (has first Worker.Cancelled && has second (Worker.Completed 5))
           "cancel releases the serial permit and later data progresses";
         T.require (Atomic.get handled = [ 5 ]) "cancelled barrier never invokes handler"
       | `Stop | `Failure ->
         T.require
           (has first Worker.Shutdown && has second Worker.Shutdown)
           "shutdown releases both waiting data requests";
         T.require (Atomic.get handled = []) "shutdown never invokes a data handler";
         if ending = `Failure
         then
           control_wait "barrier failure reaches terminal" (fun () ->
             events := Worker.For_testing.drain_events client ~max_events:64 @ !events;
             List.exists
               (function
                 | Worker.Terminal _ -> true
                 | _ -> false)
               !events);
         control_wait "barrier session exits" (fun () -> Atomic.get finished);
         T.require
           ((Worker.Private.metrics (Worker.Private.pack_client client)).active_handlers
            = 0)
           "shutdown releases handler permits";
         T.require
           (Worker.For_testing.pending_control_count client = 0)
           "barrier shutdown clears control state")
;;

let with_review_host service ~on_control_taken run =
  let client, startup =
    Worker.Private.prepare
      ~runtime_epoch:(ID.Runtime.Epoch.of_int64 2400L)
      ~worker_generation:(ID.Worker.Generation.of_int64 1L)
      service
      ()
  in
  let ready = Atomic.make false
  and start = Atomic.make false in
  let worker =
    Domain.spawn (fun () ->
      Logseq_db_worker_lui.Journal_worker_eio_backend.run (fun environment ->
        Eio.Switch.run (fun session_switch ->
          Worker.Private.run_session
            ~on_control_taken:(fun () -> on_control_taken client)
            startup
            ~environment
            ~session_switch
            ~on_startup:(fun result ->
              T.require (Result.is_ok result) "review host ready";
              Atomic.set ready true;
              control_wait "release review startup" (fun () -> Atomic.get start))
            ~on_idle_wait:(fun () -> ())
            ~on_yield:(fun () -> ()))))
  in
  Fun.protect
    ~finally:(fun () ->
      Atomic.set start true;
      Worker.Private.request_stop client;
      ignore (Domain.join worker))
    (fun () ->
       control_wait "review startup observed" (fun () -> Atomic.get ready);
       run client (fun () -> Atomic.set start true))
;;

let test_extracted_reply_revalidation ~change () =
  let context = Atomic.make None
  and ticket = Atomic.make None in
  let paused = Atomic.make false
  and resume = Atomic.make false
  and replies = Atomic.make 0
  and auths = Atomic.make 0 in
  let service =
    Worker.Service.create
      ~push_topic_count:1
      ~control_topic_count:2
      ~concurrency:Worker.Service.Serial
      ~classify_control:(function
        | Reply (ticket, _) -> Some (Worker.Reply ticket)
        | Latest value ->
          Some
            (Worker.Latest { topic = 1; key = string_of_int value; invalidates = Some 0 })
        | _ -> None)
      ~init:(fun ctx () ->
        Atomic.set context (Some ctx);
        Atomic.set ticket (Worker.Session_context.issue_control ctx ~topic:0);
        Ok ())
      ~handle:(fun _ () -> function
         | Data value -> Ok value
         | _ -> Error "unexpected data")
      ~handle_control:(fun () -> function
         | Reply _ -> Atomic.incr replies
         | Latest _ -> Atomic.incr auths
         | _ -> failwith "unexpected control")
      ~shutdown:(fun () -> ())
      ()
  in
  Fun.protect
    ~finally:(fun () -> Atomic.set resume true)
    (fun () ->
       with_review_host
         service
         ~on_control_taken:(fun _ ->
           if not (Atomic.get paused)
           then (
             Atomic.set paused true;
             control_wait "release extracted reply" (fun () -> Atomic.get resume)))
         (fun client start ->
            T.require
              (Worker.send_control client (Reply (Option.get (Atomic.get ticket), 1))
               = Worker.Control_accepted)
              "first reply accepted";
            start ();
            control_wait "reply extracted before claim" (fun () -> Atomic.get paused);
            (match change with
             | `Auth ->
               T.require
                 (Worker.send_control client (Latest 1) = Worker.Control_accepted)
                 "authentication revokes extracted reply"
             | `Stop -> Worker.Private.request_stop client
             | `Replacement ->
               T.require
                 (Option.is_some
                    (Worker.Session_context.issue_control
                       (Option.get (Atomic.get context))
                       ~topic:0))
                 "new ticket replaces extracted reply");
            Atomic.set resume true;
            if change = `Auth
            then control_wait "auth applied" (fun () -> Atomic.get auths = 1)
            else if change = `Replacement
            then ignore (Worker.send client (Data 1) |> accepted |> await_response client);
            Worker.Private.request_stop client;
            Worker.Private.await_stopped client;
            T.require
              (Atomic.get replies = 0)
              "revoked extracted reply never invokes callback"))
;;

let test_all_invalidators_block_reply ?(second_topic = 2) ~newer () =
  let context = Atomic.make None
  and callbacks = Atomic.make 0
  and premature = Atomic.make false
  and fresh = Atomic.make false in
  let client_ref = Atomic.make None in
  let service =
    Worker.Service.create
      ~push_topic_count:1
      ~control_topic_count:(second_topic + 1)
      ~concurrency:Worker.Service.Serial
      ~classify_control:(function
        | Latest value ->
          Some
            (Worker.Latest
               { topic = (if value = 2 then second_topic else 1)
               ; key = string_of_int value
               ; invalidates = Some 0
               })
        | _ -> None)
      ~init:(fun ctx () ->
        Atomic.set context (Some ctx);
        ignore (Worker.Session_context.issue_control ctx ~topic:0);
        Ok ())
      ~handle:(fun _ () _ ->
        Atomic.set
          fresh
          (Option.is_some
             (Worker.Session_context.issue_control
                (Option.get (Atomic.get context))
                ~topic:0));
        Ok 1)
      ~handle_control:(fun () -> function
         | Latest value ->
           if value = 1 && newer
           then
             T.require
               (Worker.send_control (Option.get (Atomic.get client_ref)) (Latest 11)
                = Worker.Control_accepted)
               "newer version stages during old callback";
           if value = 2 || value = 11
           then
             if
               Option.is_some
                 (Worker.Session_context.issue_control
                    (Option.get (Atomic.get context))
                    ~topic:0)
             then Atomic.set premature true;
           Atomic.incr callbacks
         | _ -> failwith "unexpected control")
      ~shutdown:(fun () -> ())
      ()
  in
  with_review_host
    service
    ~on_control_taken:(fun _ -> ())
    (fun client start ->
       Atomic.set client_ref (Some client);
       T.require
         (Worker.send_control client (Latest 2) = Worker.Control_accepted)
         "second topic stages first";
       T.require
         (Worker.send_control client (Latest 1) = Worker.Control_accepted)
         "first topic stages last";
       start ();
       control_wait "all invalidators applied" (fun () ->
         Atomic.get callbacks = if newer then 3 else 2);
       T.require
         (not (Atomic.get premature))
         "every pending invalidator blocks issuing a reply";
       ignore (Worker.send client (Data 0) |> accepted |> await_response client);
       T.require
         (Atomic.get fresh)
         "all invalidators finish and fresh ticket is available")
;;

let test_real_auth_control ~transition () =
  T.with_managed (fun fixture ->
    let service = Service.create ~dependencies in
    let client, startup =
      Worker.Private.prepare
        ~runtime_epoch:(ID.Runtime.Epoch.of_int64 2300L)
        ~worker_generation:(ID.Worker.Generation.of_int64 1L)
        service
        fixture.config
    in
    let ready = Atomic.make false
    and pause = Atomic.make false
    and paused = Atomic.make false in
    let worker =
      Domain.spawn (fun () ->
        Logseq_db_worker_lui.Journal_worker_eio_backend.run (fun environment ->
          Eio.Switch.run (fun session_switch ->
            Worker.Private.run_session
              startup
              ~environment
              ~session_switch
              ~on_startup:(fun result ->
                T.require (Result.is_ok result) "real service started";
                Atomic.set ready true)
              ~on_idle_wait:(fun () ->
                if Atomic.get pause
                then (
                  Atomic.set paused true;
                  control_wait "test scheduler pause released" (fun () ->
                    not (Atomic.get pause));
                  Atomic.set paused false))
              ~on_yield:(fun () -> ()))))
    in
    Fun.protect
      ~finally:(fun () ->
        Atomic.set pause false;
        Worker.Private.request_stop client;
        ignore (Domain.join worker))
      (fun () ->
         control_wait "host sees ready" (fun () -> Atomic.get ready);
         ignore
           (Worker.send
              client
              (Service.Client_command (Restore_local_account { user_id = "auth-A" }))
            |> accepted);
         let challenge = ref None
         and errors = ref []
         and authenticated = ref true
         and current_startup = ref None
         and account_generation = ref 0
         and cancelled = ref [] in
         let drain () =
           List.iter
             (function
               | Worker.Push { payload = Service.Need_id_token request; _ } ->
                 challenge := Some request
               | Worker.Push { payload = Service.Client_state_changed state; _ } ->
                 current_startup := Some state.snapshot.startup;
                 authenticated := state.snapshot.startup.authenticated;
                 account_generation := state.snapshot.startup.account_generation;
                 Option.iter
                   (fun message -> errors := message :: !errors)
                   state.snapshot.last_error
               | Worker.Response { request_id; outcome = Cancelled; _ } ->
                 cancelled := request_id :: !cancelled
               | _ -> ())
             (Worker.For_testing.drain_events client ~max_events:(data_capacity + 1))
         in
         let permit_online () =
           let startup : Service.startup_facts = Option.get !current_startup in
           ignore (Worker.send client (Service.Client_command (Request_sign_in
             {account_generation=startup.account_generation; presentation_generation=startup.presentation_generation})) |> accepted)
         in
         let reconcile () = ignore (Worker.send client (Service.Client_command
           (Reconcile_authenticated_user {user_id=Some "auth-A"})) |> accepted) in
         control_wait "local startup scope available" (fun () -> drain (); !account_generation > 0);
         permit_online ();
         reconcile ();
         control_wait "real current token flight" (fun () ->
           drain ();
           Option.is_some !challenge);
         let request = Option.get !challenge in
         let initial_account_generation = !account_generation in
         Atomic.set pause true;
         ignore (Worker.send client Service.Get_graph_state |> accepted);
         control_wait "coordinator is paused before changes" (fun () -> Atomic.get paused);
         let cancelled_auth = ref None in
         (match transition with
          | `Late_restore ->
            ignore
              (Worker.send
                 client
                 (Service.Client_command (Restore_local_account { user_id = "auth-A" }))
               |> accepted)
          | `Cancelled_auth ->
            let id =
              Worker.send
                client
                (Service.Client_command (Reconcile_authenticated_user { user_id = None }))
              |> accepted
            in
            cancelled_auth := Some id;
            Worker.cancel client ~request_id:id
          | `Same ->
            ignore
              (Worker.send
                 client
                 (Service.Client_command
                    (Reconcile_authenticated_user { user_id = Some "auth-A" }))
               |> accepted);
            T.require
              (Service.answer_token client request (Ok "synthetic-invalid-token")
               = Worker.Control_accepted)
              "same user retains the real challenge"
          | `Aba ->
            ignore
              (Worker.send
                 client
                 (Service.Client_command
                    (Reconcile_authenticated_user { user_id = Some "auth-B" }))
               |> accepted);
            ignore
              (Worker.send
                 client
                 (Service.Client_command
                    (Reconcile_authenticated_user { user_id = Some "auth-A" }))
               |> accepted);
            T.require
              (Service.answer_token client request (Ok "synthetic-invalid-token")
               = Worker.Control_stale)
              "A-B-A revoked the old reply"
          | `Queued_reply ->
            T.require
              (Service.answer_token client request (Ok "synthetic-invalid-token")
               = Worker.Control_accepted)
              "old reply is queued first";
            ignore
              (Worker.send
                 client
                 (Service.Client_command (Reconcile_authenticated_user { user_id = None }))
               |> accepted);
            T.require
              (Service.answer_token client request (Error "late") = Worker.Control_stale)
              "signout revokes even a queued reply"
          | `Full_signout | `Full_auth_after_signout ->
            if transition = `Full_auth_after_signout
            then
              ignore
                (Worker.send
                   client
                   (Service.Client_command
                      (Reconcile_authenticated_user { user_id = None }))
                 |> accepted);
            let full = ref false
            and admissions = ref 0 in
            while (not !full) && !admissions <= data_capacity do
              match Worker.send client Service.Get_graph_state with
              | Worker.Accepted _ -> incr admissions
              | Worker.Full -> full := true
              | _ -> T.fail "fixture stopped while filling ordinary reservations"
            done;
            T.require !full "ordinary response reservations are full";
            let user_id = if transition = `Full_signout then None else Some "auth-A" in
            T.require
              (Worker.send
                 client
                 (Service.Client_command (Reconcile_authenticated_user { user_id }))
               = Worker.Full)
              "latest auth has no ordinary data admission"
          | `Worker_owned ->
            ignore
              (Worker.send
                 client
                 (Service.Client_command (Reconcile_authenticated_user { user_id = None }))
               |> accepted);
            T.require
              (Service.answer_token client request (Error "late") = Worker.Control_stale)
              "unanswered challenge is revoked by identity change");
         T.require
           (Worker.For_testing.pending_control_count client <= 2)
           "real service has two bounded topics";
         Atomic.set pause false;
         if transition = `Late_restore then (
           control_wait "local reset closes network permission" (fun () ->
             drain (); !account_generation > initial_account_generation && not !authenticated);
           permit_online ();
           reconcile ());
         let retry_permitted = ref false in
         (match transition with
          | `Late_restore ->
            control_wait "SDK auth is reasserted after late local restoration" (fun () ->
              drain ();
              !account_generation > initial_account_generation && !authenticated)
          | `Same ->
            control_wait "same-user answer reaches the real cache" (fun () ->
              drain ();
              List.mem "ID token response is invalid." !errors)
          | `Aba | `Full_auth_after_signout ->
            control_wait
              "A-B-A creates a new flight instead of joining the revoked one"
              (fun () ->
                 drain ();
                 if transition = `Full_auth_after_signout && not !authenticated && not !retry_permitted then (
                   retry_permitted := true; permit_online (); reconcile ());
                 match !challenge with
                 | Some fresh ->
                   Service.token_request_id fresh <> Service.token_request_id request
                 | None -> false)
          | `Queued_reply | `Worker_owned | `Full_signout | `Cancelled_auth ->
            control_wait "real account invalidation reaches Core" (fun () ->
              drain ();
              not !authenticated));
         Option.iter
           (fun id ->
              control_wait "cancelled auth waiter retires" (fun () ->
                drain ();
                List.mem id !cancelled))
           !cancelled_auth;
         if transition <> `Same
         then
           T.require
             (not (List.mem "ID token response is invalid." !errors))
             "revoked token was never applied"))
;;

let test_local_copy_presence mode () =
  let module Core = Logseq_sync_pure_reducer.Core in
  let module G = Logseq_db_types.Graph_types in
  T.with_managed (fun fixture ->
    let root = fixture.config.Logseq_db_worker.Config.application_support_directory in
    let graph_id = G.Uuid.of_string "94000000-0000-4000-8000-000000000101" |> Result.get_ok in
    let graph : Core.graph = { graph_id; name = "Synthetic presence"; encrypted = false
      ; schema = { major = 65; minor = 33; exact = true } } in
    let user = "synthetic-presence-user" in
    let directory = Filename.concat root "logseq-db-worker" in
    Unix.mkdir directory 0o700;
    let catalogs = Filename.concat directory "sync-catalogs" in
    Unix.mkdir catalogs 0o700;
    let identity = user ^ "\000https://api.logseq.io" in
    let name = Digestif.SHA256.digest_string identity |> Digestif.SHA256.to_hex in
    let cache = Core.catalog_cache ~user_id:user ~graphs:[graph] ~selected_graph:None in
    Out_channel.with_open_bin (Filename.concat catalogs (name ^ ".json"))
      (fun output -> output_string output (Core.encode_catalog_cache cache));
    if List.mem mode ["downloaded"; "corrupt"; "delete"; "busy"; "handoff"] then (
      let mirrors = Filename.concat directory "synced-graphs" in
      Unix.mkdir mirrors 0o700;
      let mirror = Filename.concat mirrors (G.Uuid.to_string graph_id) in
      Unix.mkdir mirror 0o700;
      let sqlite = Sqlite3.db_open (Filename.concat mirror "db.sqlite") in
      Fun.protect ~finally:(fun () -> ignore (Sqlite3.db_close sqlite)) (fun () ->
        Sqlite3.Rc.check (Sqlite3.exec sqlite "CREATE TABLE overlay_mutations (record TEXT); INSERT INTO overlay_mutations VALUES ('not decoded by presence')");
        if mode <> "corrupt" then (
          let checkpoint = Logseq_db_types.Sync_checkpoint.create ~graph_id
              ~schema:{ major = 65; minor = 33 }
              ~applied_server_t:(Logseq_db_types.Server_cursor.of_int64 0L |> Result.get_ok)
              ~checksum:"0123456789abcdef" |> Result.get_ok in
          Logseq_db_storage.Sync_checkpoint_store.initialize_database sqlite checkpoint |> Result.get_ok)));
    let mirror_directory = Filename.concat (Filename.concat directory "synced-graphs") (G.Uuid.to_string graph_id) in

    with_client fixture.config (fun client ->
      ignore (Worker.send client (Service.Client_command (Restore_local_account {user_id=user})) |> accepted);
      let local = ref None in
      control_wait "local catalog available before explicit permission" (fun () ->
        Worker.For_testing.drain_events client ~max_events:64 |> List.iter (function
          | Worker.Push {payload=Service.Client_state_changed state; _} when state.snapshot.catalog <> [] ->
            local := Some state.snapshot.startup
          | _ -> ());
        Option.is_some !local);
      let startup : Service.startup_facts = Option.get !local in
      ignore (Worker.send client (Service.Client_command (Request_sign_in
        {account_generation=startup.account_generation; presentation_generation=startup.presentation_generation})) |> accepted);
      ignore (Worker.send client (Service.Client_command (Reconcile_authenticated_user { user_id = Some user })) |> accepted);
      let observed = ref None in
      control_wait "synthetic catalog available" (fun () ->
        Worker.For_testing.drain_events client ~max_events:64 |> List.iter (function
          | Worker.Push { payload = Service.Client_state_changed state; _ }
            when state.snapshot.startup.authenticated && state.snapshot.catalog <> [] ->
            observed := Some state.snapshot
          | _ -> ());
        Option.is_some !observed);
      let snapshot = Option.get !observed in
      let request : Service.local_copy_request =
        { graph_id = (if mode = "unauthorized" then G.Uuid.of_string "94000000-0000-4000-8000-000000000102" |> Result.get_ok else graph_id)
        ; account_generation = snapshot.startup.account_generation + (if mode = "stale" then 1 else 0) } in
      let id = Worker.send client (Service.Inspect_local_copy request) |> accepted in
      match await_response client id with
      | Service.Local_copy_inspected (actual, result) ->
        T.require (actual = request) "presence result retains exact identity";
        (match mode, result with
         | "absent", Ok Service.Not_downloaded
         | ("downloaded" | "corrupt" | "delete" | "busy" | "handoff"), Ok Service.Downloaded -> ()
         | ("stale" | "unauthorized"), Error _ -> ()
         | _ -> T.fail "unexpected presence result for %s" mode);
        if mode="handoff" then (
          let module H=Logseq_db_worker_pure_reducer.Core.Host_handoff in
          let send request=await_response client(Worker.send client request |> accepted) in
          let baseline=match send(Service.Register_coordination 72L)with
            |Service.Coordination_registered value->value|_->T.fail "missing removal baseline" in
          let plan:Logseq_db_worker.host_plan={version=baseline.baseline.version;
            id=G.Uuid.of_string "94000000-0000-4000-8000-000000079072" |> Result.get_ok;
            registration=72L;owner=Option.get baseline.baseline.state.sync.account;
            change=H.Remove_graph(graph_id,H.Force);expected=Rrbvec.of_list(List.map fst baseline.baseline.state.residents)} in
          let receipt=match send(Service.Coordination_prepare_host_change plan)with
            |Service.Coordination_host_prepared value->value|_->T.fail "missing prepared copy receipt" in
          T.require(Option.is_some(H.receipt_copy_generation receipt))"removal receipt lacks the actual held copy generation";
          T.require(Sys.file_exists mirror_directory)"preparing permission removed its copy";
          (match send(Service.Delete_local_copy request)with
           |Service.Local_copy_deleted(_,Error _)->()|_->T.fail "legacy deletion bypassed the held host owner");
          (match send(Service.Coordination_apply_host_change receipt)with
           |Service.Coordination_host_applied id->T.require(id=plan.id)"removal ACK changed handoff identity"
           |_->T.fail "actual prepared copy did not commit");
          T.require(not(Sys.file_exists mirror_directory))"consumed removal did not retire the physical namespace";
          Unix.mkdir mirror_directory 0o700;
          let replacement=Filename.concat mirror_directory "replacement-fixture" in
          Out_channel.with_open_bin replacement(fun output->output_string output "new synthetic incarnation");
          let id=Worker.send client(Service.Coordination_apply_host_change receipt) |> accepted in
          let rec terminal ()=match Worker.For_testing.drain_events client ~max_events:64 |> List.find_map(function
            |Worker.Response{request_id;outcome;_}when ID.Worker.Request_id.equal id request_id->Some outcome|_->None)with
            |Some(Worker.Failed _)->()|Some _->T.fail "old removal permission consumed twice"
            |None->Worker.For_testing.await_output client;terminal() in terminal();
          T.require(Sys.file_exists replacement)"old permission removed a replacement namespace")
        else if List.mem mode ["delete"; "busy"] then (
          let lock = if mode <> "busy" then None else (
            let db = Sqlite3.db_open (Filename.concat mirror_directory ".logseq-overlay-owner.sqlite") in
            Sqlite3.Rc.check (Sqlite3.exec db "CREATE TABLE owner_primitive (protocol INTEGER NOT NULL); BEGIN IMMEDIATE");
            Some db) in
          let remove () =
            let id = Worker.send client (Service.Delete_local_copy request) |> accepted in
            match await_response client id with
            | Service.Local_copy_deleted (actual, result) ->
              T.require (actual = request) "delete result retains exact request"; result
            | _ -> T.fail "delete returned another response" in
          let result = remove () in
          T.require (Result.is_ok result = (mode = "delete")) "delete success matches ownership";
          T.require (Sys.file_exists (Filename.concat mirror_directory "db.sqlite") = (mode <> "delete"))
            "failure preserves the local mirror";
          Option.iter (fun db ->
            Sqlite3.Rc.check (Sqlite3.exec db "ROLLBACK"); ignore (Sqlite3.db_close db);
            T.require (Result.is_ok (remove ())) "busy deletion can be retried") lock)
      | _ -> T.fail "presence request returned another response"))
;;

let test_restore_error_reaches_diagnostics () =
  let module Core = Logseq_sync_pure_reducer.Core in
  let module G = Logseq_db_types.Graph_types in
  T.with_managed (fun fixture ->
    let root = fixture.config.Logseq_db_worker.Config.application_support_directory in
    let graph_id = G.Uuid.of_string "94000000-0000-4000-8000-000000000909" |> Result.get_ok in
    let graph : Core.graph = { graph_id; name="sensitive-synthetic-title"; encrypted=false
      ; schema={major=65;minor=33;exact=true} } in
    let user = "diagnostic-synthetic-user" in
    let worker = Filename.concat root "logseq-db-worker" in
    Unix.mkdir worker 0o700;
    let catalogs = Filename.concat worker "sync-catalogs" in
    Unix.mkdir catalogs 0o700;
    let name = Digestif.SHA256.digest_string (user ^ "\000https://api.logseq.io") |> Digestif.SHA256.to_hex in
    let cache = Core.catalog_cache ~user_id:user ~graphs:[graph] ~selected_graph:(Some graph_id) in
    Out_channel.with_open_bin (Filename.concat catalogs (name ^ ".json"))
      (fun out -> output_string out (Core.encode_catalog_cache cache));
    let mirrors = Filename.concat worker "synced-graphs" in
    Unix.mkdir mirrors 0o700;
    let mirror = Filename.concat mirrors (G.Uuid.to_string graph_id) in
    Unix.mkdir mirror 0o700;
    Out_channel.with_open_bin (Filename.concat mirror "db.sqlite")
      (fun out -> output_string out "sensitive-synthetic-broken-sqlite");
    with_client fixture.config (fun client ->
      ignore (Worker.send client (Service.Client_command (Restore_local_account {user_id=user})) |> accepted);
      let found = ref None in
      let drain () = Worker.For_testing.drain_events client ~max_events:64 |> List.iter (function
        | Worker.Push {payload=Service.Client_state_changed state;_} ->
          if List.exists (fun (g:Service.diagnostic_group) -> g.title="Worker errors" && g.entries<>[]) state.diagnostics.groups
          then found:=Some state
        | _ -> ()) in
      control_wait "restore failure reaches production Diagnostics push" (fun () -> drain (); Option.is_some !found);
      let state = Option.get !found in
      let rows = List.concat_map (fun (g:Service.diagnostic_group) -> g.entries) state.diagnostics.groups in
      let text = String.concat "\n" (List.concat_map (fun (k,v)->[k;v]) rows) in
      let contains needle =
        let rec loop i = i+String.length needle<=String.length text &&
          (String.sub text i (String.length needle)=needle || loop (i+1)) in loop 0 in
      T.require (contains "inspectMirror") "diagnostic retains fixed operation";
      List.iter (fun sensitive -> T.require (not (contains sensitive)) "diagnostic excludes sensitive source")
        [root;user;graph.name;"sensitive-synthetic-broken-sqlite"];
      ignore (Worker.send client (Service.Client_command (Restore_local_account {user_id="another-synthetic-user"})) |> accepted);
      let cleared = ref false in
      control_wait "account replacement clears old diagnostic scope" (fun () ->
        Worker.For_testing.drain_events client ~max_events:64 |> List.iter (function
          | Worker.Push {payload=Service.Client_state_changed next;_}
            when next.snapshot.startup.account_generation<>state.snapshot.startup.account_generation ->
            cleared := not (List.exists (fun (g:Service.diagnostic_group)->g.title="Worker errors" && g.entries<>[]) next.diagnostics.groups)
          | _ -> ()); !cleared)))
;;

let test_authoritative_diagnostic_rows () =
  List.iter (fun (category, expected) ->
    let operation, phase, message = Service.diagnostic_report
      ("worker.applyAuthoritative." ^ category) in
    T.require (operation="applyAuthoritative" && phase="sync") "authoritative row retains its operation";
    T.require (message=expected) "authoritative row erased category %s" category)
    [ "authoritativeDatabaseClosed", "Authoritative database is closed."
    ; "authoritativeSyncTokenConflict", "Authoritative sync version changed."
    ; "authoritativeCursorDiscontinuous", "Authoritative transaction cursors are not continuous."
    ; "authoritativeDecodeFailed", "Authoritative transaction format is unsupported." ];
  let unsafe = "worker.applyAuthoritative.PRIVATE_SYNTHETIC_PAYLOAD" in
  T.require (Service.diagnostic_report unsafe = Service.diagnostic_report "unknown")
    "unknown signal must never display caller content"
;;

let test_authoritative_detail_rows () =
  let prefix =
    "worker.applyAuthoritative.authoritativeDecodeFailed:authoritative-decode:v1:"
  in
  let carrier =
    "{\"stage\":\"decode\",\"reason\":\"entity-shape\",\"transaction\":1,\"operationIndex\":2,\"arity\":4,\"operation\":\"add\",\"attribute\":\"custom\",\"field\":\"entity\",\"type\":\"null\"}"
  in
  let op, phase, message = Service.diagnostic_report (prefix ^ carrier) in
  let contains text needle =
    let rec loop i =
      i + String.length needle <= String.length text
      && (String.sub text i (String.length needle) = needle || loop (i + 1))
    in
    loop 0
  in
  T.require (op = "applyAuthoritative" && phase = "sync") "detail row preserves operation";
  List.iter
    (fun part -> T.require (contains message part) "detail row omitted %s" part)
    [ "stage=decode"
    ; "reason=entity-shape"
    ; "transaction=1"
    ; "operationIndex=2"
    ; "attribute=custom"
    ; "type=null"
    ];
  List.iter
    (fun malicious ->
       let _, _, message = Service.diagnostic_report (prefix ^ malicious) in
       T.require
         (not (contains message "PRIVATE_SYNTHETIC_PAYLOAD"))
         "unsafe diagnostic echoed data";
       T.require
         (not (contains message "stage=decode"))
         "invalid detail was partly accepted")
    [ "PRIVATE_SYNTHETIC_PAYLOAD"
    ; "{\"stage\":\"decode\",\"reason\":\"PRIVATE_SYNTHETIC_PAYLOAD\"}"
    ; "{\"stage\":\"decode\",\"reason\":\"entity-shape\",\"attribute\":\"PRIVATE_SYNTHETIC_PAYLOAD\"}"
    ; "{\"stage\":\"decode\",\"reason\":\"entity-shape\",\"transaction\":-1}"
    ; "{\"stage\":\"decode\",\"reason\":\"entity-shape\",\"operationIndex\":0}"
    ; "{\"stage\":\"decode\",\"reason\":\"entity-shape\",\"arity\":1000000001}"
    ; "{\"stage\":\"decode\",\"stage\":\"prepare\",\"reason\":\"entity-shape\"}"
    ; "{\"stage\":\"decode\",\"reason\":\"entity-shape\",\"raw\":\"PRIVATE_SYNTHETIC_PAYLOAD\"}"
    ; "{\"stage\":\"decode\",\"reason\":\"entity-shape\",\"type\":\"PRIVATE_SYNTHETIC_PAYLOAD\"}"
    ; "{\"stage\":\"application\",\"reason\":\"application-exception\",\"operationIndex\":1}"
    ; "{\"stage\":\"decode\",\"reason\":\"entity-shape\",\"transaction\":true}"
    ; String.make 2048 'x'
    ];
  let _, _, legacy =
    Service.diagnostic_report
      "worker.applyAuthoritative.authoritativeDecodeFailed:PRIVATE_SYNTHETIC_PAYLOAD"
  in
  T.require (not (contains legacy "PRIVATE_SYNTHETIC_PAYLOAD")) "legacy raw string leaked"
;;

let test_asset_failure_rows () =
  let module A=Logseq_sync_pure_reducer.Asset_transfer in
  let module U=Logseq_db_worker_pure_reducer.Asset_upload in
  let module D=Logseq_db_types.Failure_diagnostic in
  let uuid=Logseq_db_types.Graph_types.Uuid.of_string "94000000-0000-4000-8000-000000000799" |> Result.get_ok in
  let download ?(retry=false) failure = Service.Asset_availability
    {consumer="PRIVATE_SYNTHETIC_PAYLOAD";asset=uuid;descriptor=notice_descriptor uuid;
     availability=A.Failed{failure;attempts=2;retry_scheduled=retry}} in
  let upload failure = Service.Upload_status{operation=uuid;asset=uuid;target=uuid;
    title="PRIVATE_SYNTHETIC_PAYLOAD";status=U.Failed_upload failure;local_committed=false} in
  let cases=List.map(fun(failure,reason)->download failure,"assetDownload",reason)
    A.[Network,"networkFailed";Not_found,"notFound";Checksum_mismatch,"checksumMismatch";
       Authentication,"authenticationFailed";Locked,"locked";Storage_full,"storageFull";
       Invalid_content "Failure(\"PRIVATE_SYNTHETIC_PAYLOAD\")","invalidContent"]
    @ List.map(fun(failure,reason)->upload failure,"assetUpload",reason)
      U.[Network,"networkFailed";Authentication,"authenticationFailed";Missing_source,"missingSource";
         Size_rejected,"sizeRejected";Revoked_access,"revokedAccess";Invalid_content,"invalidContent";
         Persistence_failed "Sys_error(\"/private/PRIVATE_SYNTHETIC_PAYLOAD\")","persistenceFailed"] in
  List.iter(fun(notice,operation,reason)->
    let signal=Service.diagnostic_asset_notice notice |> Option.get in
    let prefix=D.signal_prefix in
    T.require(String.starts_with ~prefix signal) "asset typed failure was erased";
    let detail=D.decode(String.sub signal (String.length prefix) (String.length signal-String.length prefix)) |> Option.get in
    T.require(D.operation detail=operation && D.reason detail=reason) "asset cause classification changed";
    let _,_,message=Service.diagnostic_report signal in
    T.require(message=D.message detail) "asset failure did not reach ledger";
    T.require(not(String.contains message '/')) "asset source path leaked") cases;
  T.require(Service.diagnostic_asset_notice(download ~retry:true A.Network)=None) "retry should stay quiet";
  T.require(Service.diagnostic_asset_notice(Service.Asset_capacity_available)=None) "capacity is not an error"
;;

let test_safe_worker_failure_rows () =
  let module D = Logseq_db_types.Failure_diagnostic in
  let diagnostic =
    D.of_source
      ~operation:"applyOutbox"
      ~reason:"transitionInvalid"
      "covered acceptance has no durable origin evidence"
  in
  let op, phase, message =
    Service.diagnostic_report (D.signal_prefix ^ D.encode diagnostic)
  in
  T.require (op = "applyOutbox" && phase = "sync") "worker detail retained its operation";
  T.require (message = D.message diagnostic) "worker detail was discarded";
  let _, _, unsafe =
    Service.diagnostic_report
      (D.signal_prefix ^ {|worker-failure:v1:{"operation":"PRIVATE_SYNTHETIC_PAYLOAD"}|})
  in
  T.require (unsafe <> "PRIVATE_SYNTHETIC_PAYLOAD") "unknown worker detail leaked"
;;

let test_authoritative_integrity_rows () =
  let prefix = "worker.applyAuthoritative.authoritativeIntegrityFailure:" in
  let carrier = "authoritative-integrity:v1:" in
  let source =
    carrier
    ^ {|{"stage":"integrity","reason":"payload-mismatch","checkpoint":"9223372036854775806","through":"9223372036854775807","expectedCursor":"9223372036854775807","tBefore":"9223372036854775806","ordinal":0,"count":1,"expectedDatoms":9,"actualDatoms":8,"outboxState":"accepted","mutation":"insert-blocks"}|}
  in
  let _, phase, message = Service.diagnostic_report (prefix ^ source) in
  let contains text needle =
    let rec loop i =
      i + String.length needle <= String.length text
      && (String.sub text i (String.length needle) = needle || loop (i + 1))
    in
    loop 0
  in
  T.require (phase = "sync") "integrity retains sync phase";
  List.iter
    (fun part -> T.require (contains message part) "integrity row omitted %s" part)
    [ "reason=payload-mismatch"
    ; "checkpoint=9223372036854775806"
    ; "expectedCursor=9223372036854775807"
    ; "tBefore=9223372036854775806"
    ; "expectedDatoms=9"
    ; "actualDatoms=8"
    ; "outboxState=accepted"
    ; "mutation=insert-blocks"
    ];
  List.iter
    (fun kind ->
       let module D = Logseq_db_types.Authoritative_diagnostic in
       let detail =
         D.integrity ~reason:"expected-simulation-failed"
           ~context:[ "exception", kind; "actualDatoms", "1" ] ()
       in
       let _, _, message = Service.diagnostic_report (prefix ^ D.encode detail) in
       T.require
         (contains message ("exception=" ^ kind))
         "simulation failure lost its safe exception cause";
       T.require
         (Option.map D.message (D.decode (D.encode detail)) = Some (D.message detail))
         "simulation cause failed bounded diagnostic roundtrip")
    [ "invalid-argument"; "failure"; "not-found"; "other" ];
  List.iter (fun cause ->
    let module D = Logseq_db_types.Authoritative_diagnostic in
    let detail = D.integrity ~reason:"expected-simulation-failed"
      ~context:["simulationCause",cause] () in
    let _, _, message = Service.diagnostic_report (prefix ^ D.encode detail) in
    T.require (contains message ("simulationCause=" ^ cause))
      "simulation lost concrete safe cause";
    T.require (Option.map D.message (D.decode (D.encode detail)) = Some (D.message detail))
      "concrete simulation cause failed roundtrip")
    ["lookup-ref-missing";"lookup-ref-not-unique";"cas-mismatch";"unique-constraint";
     "nil-value";"value-type-mismatch";"tuple-arity";"tuple-write";"unknown"];
  List.iter
    (fun bad ->
       let _, _, message = Service.diagnostic_report (prefix ^ carrier ^ bad) in
       T.require
         (not (contains message "PRIVATE_SYNTHETIC_PAYLOAD"))
         "integrity leaked source";
       T.require
         (not (contains message "reason=payload-mismatch"))
         "invalid integrity partly accepted")
    [ {|{"stage":"integrity","reason":"payload-mismatch","raw":"PRIVATE_SYNTHETIC_PAYLOAD"}|}
    ; {|{"stage":"integrity","reason":"payload-mismatch","exception":"Failure(PRIVATE_SYNTHETIC_PAYLOAD)"}|}
    ; {|{"stage":"integrity","reason":"payload-mismatch","simulationCause":"PRIVATE_SYNTHETIC_PAYLOAD"}|}
    ; {|{"stage":"integrity","reason":"payload-mismatch","checkpoint":"-1"}|}
    ; {|{"stage":"integrity","reason":"payload-mismatch","checkpoint":"9223372036854775808"}|}
    ; {|{"stage":"integrity","reason":"payload-mismatch","checkpoint":1}|}
    ; {|{"stage":"integrity","reason":"payload-mismatch","mutation":"PRIVATE_SYNTHETIC_PAYLOAD"}|}
    ; {|{"stage":"decode","reason":"payload-mismatch"}|}
    ; {|{"stage":"integrity","reason":"entity-shape"}|}
    ; {|{"stage":"integrity","reason":"payload-mismatch","count":-1}|}
    ; {|{"stage":"integrity","reason":"payload-mismatch","reason":"unknown"}|}
    ; String.make 2048 'x'
    ];
  let _, _, legacy = Service.diagnostic_report (prefix ^ "PRIVATE_SYNTHETIC_PAYLOAD") in
  T.require
    (not (contains legacy "PRIVATE_SYNTHETIC_PAYLOAD"))
    "raw integrity source leaked"
;;

let test_authoritative_detail_budget () =
  let module D = Logseq_db_types.Authoritative_diagnostic in
  let detail =
    D.create
      ~stage:Decode
      ~reason:Decrypted_value_count
      ~transaction:max_int
      ~operation_index:max_int
      ~operation_count:max_int
      ~lookup_refs:max_int
      ~arity:max_int
      ~operation:"db.fn/retractAttribute"
      ~attribute:"db/cardinality"
      ~field:"source-tx"
      ~actual:"big-integer"
      ~exception_kind:"invalid-argument"
      ()
  in
  let encoded = D.encode detail
  and message = D.message detail in
  T.require
    (String.length encoded <= 512 && String.length message <= 512)
    "diagnostic exceeds Error budget";
  T.require
    (Option.map D.message (D.decode encoded) = Some message)
    "largest detail failed roundtrip";
  let _, _, row = Service.diagnostic_report (D.signal_prefix ^ encoded) in
  T.require (row = message) "actual row lost maximum bounded detail"
;;



let test_resident_invalidations_survive_coalescing () =
  let scope=asset_scope 1 and other=asset_scope 2 in
  let push n=Worker_pure_data.Changes_available {generation="generation:v1:1:1";through="change-window:v1:" ^ string_of_int n} in
  let merged=Service.coalesce_push ~topic:Service.invalidation_topic
    (Service.Graph_pushes [scope,push 1]) (Service.Graph_pushes [other,push 2]) in
  T.require (merged=Service.Graph_pushes [scope,push 1;other,push 2]) "hidden graph invalidation was overwritten";
  let latest=Service.coalesce_push ~topic:Service.invalidation_topic merged (Service.Graph_pushes [scope,push 3]) in
  T.require (latest=Service.Graph_pushes [other,push 2;scope,push 3]) "latest update must replace only its exact graph scope";
  let resync=Worker_pure_data.Resync_required {generation="g";reason="retention gap"} in
  let sticky=Service.coalesce_push ~topic:Service.invalidation_topic
    (Service.Graph_pushes[scope,resync])(Service.Graph_pushes[scope,push 4;other,push 5]) in
  T.require(sticky=Service.Graph_pushes[scope,resync;other,push 5])
    "later availability hid the prerequisite resync for its physical owner"
;;
let test_observation_invalidations_are_bounded_latest_facts () =
  let scope = asset_scope 1 in
  let owner : Service.timeline_scope =
    { startup = { account_generation = 1; presentation_generation = 1 }
    ; graph_id = scope.graph_id
    ; graph_generation = 1
    }
  in
  let topic = ID.Worker.Push_topic.of_int 8 in
  let fact registration n epoch =
    Service.Observation_invalidated
      { registration_id = registration
      ; owner
      ; epoch
      ; observation_id =
          Logseq_db_types.Graph_types.Uuid.of_string
            (Printf.sprintf "9d000000-0000-4000-8000-%012d" n)
          |> Result.get_ok
      }
  in
  let push value = Service.Coordination_observations (Rrbvec.singleton value) in
  let merge = Service.coalesce_push ~topic in
  let latest = merge (push (fact 1L 1 4L)) (push (fact 1L 1 2L)) in
  T.require (latest = push (fact 1L 1 4L)) "stale observation epoch replaced newer fact";
  let separate = merge latest (push (fact 2L 1 1L)) in
  T.require
    (match separate with
     | Service.Coordination_observations values -> Rrbvec.length values = 2
     | _ -> false)
    "binding identity was erased during observation coalescing";
  let all = ref (Service.Coordination_observations Rrbvec.empty) in
  for n = 1 to 512 do
    all := merge !all (push (fact 1L n 1L))
  done;
  T.require
    (match !all with
     | Service.Coordination_observations values -> Rrbvec.length values = 512
     | _ -> false)
    "distinct live observations were overwritten";
  let overflow = merge !all (push (fact 1L 513 1L)) in
  let marker = push Service.Observations_resync in
  T.require (overflow = marker) "overflow silently lost observation invalidations";
  T.require
    (merge overflow (push (fact 1L 1 9L)) = marker)
    "later fact erased required observation resync";
  T.require
    (match !all with
     | Service.Coordination_observations values -> Rrbvec.length values = 512
     | _ -> false)
    "coalescing modified an earlier immutable batch"
;;

let sqlite_scalar db sql =
  let stmt = Sqlite3.prepare db sql in
  Fun.protect
    ~finally:(fun () -> ignore (Sqlite3.finalize stmt))
    (fun () ->
       match Sqlite3.step stmt with
       | Sqlite3.Rc.ROW -> Sqlite3.column_int stmt 0
       | _ -> T.fail "fixture scalar query returned no row")
;;

let test_app_migrations_fresh_install_initialization () =
  T.with_managed (fun fixture ->
    let support = fixture.config.application_support_directory in
    let ledger = Filename.concat support "migration.sqlite" in
    let store = Filename.concat support "asset-upload-intents.sqlite" in
    with_client fixture.config (fun client ->
      let id = Worker.send client Service.Get_graph_state |> accepted in
      (match await_response client id with
       | Service.Graph_state _ -> ()
       | _ -> T.fail "worker did not start after app migration initialization");
      T.require (Sys.file_exists ledger) "app initialization did not create migration ledger";
      T.require (not (Sys.file_exists store))
        "fresh app initialization created the absent upload store";
      T.require ((Unix.stat ledger).st_perm land 0o777 = 0o600)
        "migration ledger permissions are not 0600";
      let db = Sqlite3.db_open ~mode:`READONLY ledger in
      Fun.protect
        ~finally:(fun () -> ignore (Sqlite3.db_close db))
        (fun () ->
           T.require (sqlite_scalar db "PRAGMA user_version" = 1)
             "migration ledger is not version 1";
           T.require
             (sqlite_scalar db
                "SELECT count(*) FROM migrations WHERE \
                 name='asset-upload-intents-journal-format-v1'" = 1)
             "app initialization did not record upload migration")))
;;

let test_app_migrations_existing_install_failure_and_retry () =
  T.with_managed (fun fixture ->
    let support = fixture.config.application_support_directory in
    let ledger = Filename.concat support "migration.sqlite" in
    let store = Filename.concat support "asset-upload-intents.sqlite" in
    let legacy =
      Logseq_db_types.Graph_types.Uuid.of_string
        "00000000-0000-4000-8000-000000005001"
      |> Result.get_ok
    in
    let legacy_payload =
      Printf.sprintf
        {|{"format_version":1,"operation_id":"%s","title":"legacy"}|}
        (Logseq_db_types.Graph_types.Uuid.to_string legacy)
    in
    let db = Sqlite3.db_open store in
    ignore (Logseq_db_storage.Asset_upload_store.initialize_database db |> Result.get_ok);
    Sqlite3.Rc.check (Sqlite3.exec db "PRAGMA user_version = 0");
    let stmt =
      Sqlite3.prepare db
        "INSERT INTO asset_upload_intents(operation,origin,account,graph,revision,payload) \
         VALUES(?,?,?,?,?,?)"
    in
    Fun.protect
      ~finally:(fun () -> ignore (Sqlite3.finalize stmt))
      (fun () ->
         Sqlite3.Rc.check
           (Sqlite3.bind_values
              stmt
              [ Sqlite3.Data.TEXT (Logseq_db_types.Graph_types.Uuid.to_string legacy)
              ; Sqlite3.Data.TEXT "https://api.logseq.io"
              ; Sqlite3.Data.TEXT "user-1"
              ; Sqlite3.Data.TEXT "22000000-0000-4000-8000-000000000001"
              ; Sqlite3.Data.INT 1L
              ; Sqlite3.Data.TEXT legacy_payload
              ]);
         Sqlite3.Rc.check (Sqlite3.step stmt));
    ignore (Sqlite3.db_close db);
    let ledger_db = Sqlite3.db_open ledger in
    Fun.protect
      ~finally:(fun () -> ignore (Sqlite3.db_close ledger_db))
      (fun () ->
         Sqlite3.Rc.check
           (Sqlite3.exec ledger_db
              "CREATE TABLE migrations (name TEXT PRIMARY KEY NOT NULL)");
         Sqlite3.Rc.check (Sqlite3.exec ledger_db "PRAGMA user_version = 1");
         Sqlite3.Rc.check
           (Sqlite3.exec ledger_db
              "CREATE TRIGGER deny_migration_record BEFORE INSERT ON migrations BEGIN \
               SELECT RAISE(FAIL, 'synthetic ledger failure'); END"));
    let service = Service.create ~dependencies in
    let failed =
      Worker_runtime.start
        ~runtime_epoch:(ID.Runtime.Epoch.of_int64 5001L)
        service fixture.config
    in
    T.require (Result.is_error failed)
      "app initialization did not propagate migration ledger failure";
    let check_committed_business_write () =
      let db = Sqlite3.db_open ~mode:`READONLY store in
      Fun.protect
        ~finally:(fun () -> ignore (Sqlite3.db_close db))
        (fun () ->
           T.require (sqlite_scalar db "PRAGMA user_version" = 1)
             "business migration marker was not committed";
           T.require (sqlite_scalar db "SELECT count(*) FROM asset_upload_intents" = 0)
             "legacy upload row was not purged")
    in
    check_committed_business_write ();
    T.require ((Unix.stat store).st_perm land 0o777 = 0o600)
      "migrated upload store permissions are not 0600";
    let ledger_db = Sqlite3.db_open ledger in
    Fun.protect
      ~finally:(fun () -> ignore (Sqlite3.db_close ledger_db))
      (fun () ->
         T.require (sqlite_scalar ledger_db "SELECT count(*) FROM migrations" = 0)
           "failed ledger record was stored";
         Sqlite3.Rc.check
           (Sqlite3.exec ledger_db "DROP TRIGGER deny_migration_record"));
    let client =
      Worker_runtime.start
        ~runtime_epoch:(ID.Runtime.Epoch.of_int64 5002L)
        service fixture.config
      |> Result.fold ~ok:Fun.id ~error:(fun message -> T.fail "%s" message)
    in
    Fun.protect
      ~finally:(fun () -> Worker_runtime.stop client)
      (fun () ->
         let id = Worker.send client Service.Get_graph_state |> accepted in
         (match await_response client id with
          | Service.Graph_state _ -> ()
          | _ -> T.fail "worker did not start on migration retry");
         let ledger_db = Sqlite3.db_open ~mode:`READONLY ledger in
         Fun.protect
           ~finally:(fun () -> ignore (Sqlite3.db_close ledger_db))
           (fun () ->
              T.require
                (sqlite_scalar ledger_db
                   "SELECT count(*) FROM migrations WHERE \
                    name='asset-upload-intents-journal-format-v1'" = 1)
                "retry did not record the completed upload migration");
         T.require ((Unix.stat ledger).st_perm land 0o777 = 0o600)
           "retried ledger permissions are not 0600";
         check_committed_business_write ()))
;;

let test_push_delivery_order_across_batches () =
  let service =
    Worker.Service.create
      ~push_topic_count:2
      ~concurrency:Serial
      ~init:(fun context () ->
        Worker.Session_context.emit context ~topic:(ID.Worker.Push_topic.of_int 1) "first";
        Worker.Session_context.emit context ~topic:(ID.Worker.Push_topic.of_int 0) "second";
        Ok ())
      ~handle:(fun _ () () -> Ok ())
      ~shutdown:(fun () -> ())
      ()
  in
  let client =
    Worker_runtime.start ~runtime_epoch:(ID.Runtime.Epoch.of_int64 2200L) service ()
    |> Result.get_ok
  in
  Fun.protect ~finally:(fun () -> Worker_runtime.stop client) (fun () ->
    let first = Worker.For_testing.drain_events client ~max_events:1 in
    let second = Worker.For_testing.drain_events client ~max_events:1 in
    match first, second with
    | [ Worker.Push { payload = "first"; _ } ], [ Worker.Push { payload = "second"; _ } ] ->
      ()
    | _ -> T.fail "Partial drains must deliver both pushes in emission order")
;;

let () =
  T.run
    "lui worker service"
    [ T.case "accepted queued creators settle without handler execution" test_queued_creators_settle_without_starting
    ; T.case "discarded asset result keeps actual retained owner" test_discarded_asset_result_keeps_actual_lease_owner
    ; T.case "release requires scoped physical ACK" test_release_requires_physical_ack
    ; T.case "failed creator fact keeps unpublished result cleanup" (test_discarded_success_is_settled `Creator_failure)
    ; T.case "cancelled successful result is settled before terminal" (test_discarded_success_is_settled `Cancel)
    ; T.case "shutdown successful result is settled before terminal" (test_discarded_success_is_settled `Stop)
    ; T.case "delivered successful result keeps ownership" (test_discarded_success_is_settled `Complete)
    ; T.case "switch-finalizer discarded success is settled" (test_discarded_success_is_settled `Finalizer_failure)
    ; T.case "slow cancel cleanup joins before terminal" (test_discarded_success_is_settled ~slow:true `Cancel)
    ; T.case "slow stop cleanup joins before terminal and shutdown" (test_discarded_success_is_settled ~slow:true `Stop)
    ; T.case "registered baseline and release fences" test_coordination_registration
    ; T.case "real host receipt is single-use" test_host_handoff_real_service_single_use
    ; T.case "resident invalidations preserve all graphs" test_resident_invalidations_survive_coalescing
    ; T.case "observation invalidations bounded latest epochs" test_observation_invalidations_are_bounded_latest_facts
    ; T.case "push delivery order across batches" test_push_delivery_order_across_batches
    ; T.case "typed asset failures reach ledger" test_asset_failure_rows
    ; T.case "safe worker failure rows" test_safe_worker_failure_rows
    ; T.case "authoritative integrity rows" test_authoritative_integrity_rows
    ; T.case "authoritative detail byte budget" test_authoritative_detail_budget
    ; T.case "strict authoritative detail rows" test_authoritative_detail_rows
    ; T.case "authoritative category row allowlist" test_authoritative_diagnostic_rows
    ; T.case "ignored restore failure reaches scoped safe Diagnostics" test_restore_error_reaches_diagnostics
    ; T.case "real one-use removal owns prepared copy" (test_local_copy_presence "handoff")
    ; T.case "local copy confirmed deletion awaits physical removal" (test_local_copy_presence "delete")
    ; T.case "local copy busy failure recovers" (test_local_copy_presence "busy")
    ; T.case "local copy absent metadata" (test_local_copy_presence "absent")
    ; T.case "local copy downloaded without body decoding" (test_local_copy_presence "downloaded")
    ; T.case "local copy stale account is rejected" (test_local_copy_presence "stale")
    ; T.case "local copy unauthorized graph is rejected" (test_local_copy_presence "unauthorized")
    ; T.case "local copy corrupt database still exists" (test_local_copy_presence "corrupt")
    ; T.case
        "control bypasses full data and handler waits"
        test_control_bypasses_full_data_and_waiting_handlers
    ; T.case
        "control capabilities bind client and stop"
        test_control_client_epoch_and_stop
    ; T.case "control encoded codec exception retains reason" test_control_preserves_encoded_failure
    ; T.case "control cancellation startup and exceptions" test_control_cancel_and_failure
    ; T.case
        "bounded control pressure and data fairness"
        test_control_pressure_is_bounded_and_fair
    ; T.case
        "serial control barrier preserves FIFO"
        (test_control_barrier ~ending:`Complete)
    ; T.case
        "control barrier cancellation releases permit"
        (test_control_barrier ~ending:`Cancel)
    ; T.case "control barrier stop releases requests" (test_control_barrier ~ending:`Stop)
    ; T.case
        "control barrier exception shuts down"
        (test_control_barrier ~ending:`Failure)
    ; T.case
        "late local restoration retains observed SDK auth"
        (test_real_auth_control ~transition:`Late_restore)
    ; T.case
        "cancelled auth waiter preserves latest Core intent"
        (test_real_auth_control ~transition:`Cancelled_auth)
    ; T.case
        "Full auth signout still reaches Core"
        (test_real_auth_control ~transition:`Full_signout)
    ; T.case
        "Full latest auth supersedes queued signout"
        (test_real_auth_control ~transition:`Full_auth_after_signout)
    ; T.case
        "auth revokes an extracted reply"
        (test_extracted_reply_revalidation ~change:`Auth)
    ; T.case
        "stop revokes an extracted reply"
        (test_extracted_reply_revalidation ~change:`Stop)
    ; T.case
        "replacement revokes an extracted reply"
        (test_extracted_reply_revalidation ~change:`Replacement)
    ; T.case
        "all invalidators block reply"
        (test_all_invalidators_block_reply ~newer:false)
    ; T.case
        "topic 63 invalidator blocks reply"
        (test_all_invalidators_block_reply ~second_topic:63 ~newer:false)
    ; T.case
        "old invalidator completion retains new block"
        (test_all_invalidators_block_reply ~newer:true)
    ; T.case "real auth A-B-A retires flight" (test_real_auth_control ~transition:`Aba)
    ; T.case "same auth retains flight" (test_real_auth_control ~transition:`Same)
    ; T.case
        "auth retires queued token answer"
        (test_real_auth_control ~transition:`Queued_reply)
    ; T.case
        "auth retires Worker-owned token obligation"
        (test_real_auth_control ~transition:`Worker_owned)
    ; T.case "Ready survives acceptance" test_ready_survives_acceptance
    ; T.case "distinct asset facts survive" test_assets_consumers_and_scopes_survive
    ; T.case
        "retry retains latest ordered facts"
        test_retry_keeps_latest_fact_in_arrival_order
    ; T.case "uploads and downloads are independent" test_uploads_do_not_erase_downloads
    ; T.case "pending asset facts are bounded" test_pending_asset_facts_have_hard_bound
    ; T.case "snapshot topics still replace" test_snapshot_topics_still_replace
    ; T.case "temporary faults retry without foreground" test_retry_without_foreground
    ; T.case "background completions survive coalescing" test_background_completions_survive_coalescing
    ; T.case
        "managed worker starts without query authority"
        test_managed_worker_starts_without_query_authority
    ; T.case "ignored unlock is diagnosed without secrets" test_unlock_ignored_logging
    ; T.case "managed client command is accepted" test_managed_client_command_is_accepted
    ; T.case
        "fresh app initialization runs migrations before worker logic"
        test_app_migrations_fresh_install_initialization
    ; T.case
        "existing app migration failure commits then retries safely"
        test_app_migrations_existing_install_failure_and_retry
    ]
;;
