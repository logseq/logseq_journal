module Core = struct
  include Logseq_db_worker_pure_reducer.Core

  let initial = Test.initial
  let step = Test.step
end

module Sync = Logseq_sync_pure_reducer.Core
module Config = Logseq_db_worker.Config

let uuid value = Logseq_db_types.Graph_types.Uuid.of_string value |> Result.get_ok

module Read=Worker_pure_read
let observation_read (scope:Logseq_sync_pure_reducer.Core.graph_scope) registration query maximum_bytes =
  let module F=Read.For_worker in
  let limits:Worker_pure_data.capability_limits={response_budget_bytes=Worker_pure_data.maximum_response_bytes;
    outbox_max_records=10000;outbox_max_bytes=10485760;change_max_items=256;change_max_bytes=1048576;dispatcher_capacity=256;wire_batch_max_bytes=1048576}in
  let binding=F.binding ~serial:registration ~incarnation:(Read.worker_incarnation
    ~runtime_epoch:(Journal_worker_ids.Runtime.Epoch.of_int64 1L) ~worker_generation:(Journal_worker_ids.Worker.Generation.of_int64 1L))
    ~origin:(Uri.to_string scope.account.managed_sync_origin) ~user:scope.account.user_id in
  let owner:Logseq_sync_pure_reducer.Core.timeline_scope={startup={account_generation=scope.account.account_generation;
    presentation_generation=scope.account.presentation_generation};graph_id=scope.graph_id;graph_generation=scope.graph_generation}in
  let session=F.session ~binding ~graph:scope.graph_id ~account:scope.account.account_generation ~lifecycle:scope.account.lifecycle_generation
    ~generation:scope.graph_generation ~scope:owner ~asset_scope:scope ~limits in
  F.pack_query(F.read_budget ~owner:session ~maximum_items:1 ~maximum_bytes)query
;;

let worker_config () =
  Config.create
    ~application_support_directory:"/tmp/logseq-db-worker-reducer-contract"
    ~target:(Managed_sync { base_url = "https://api.logseq.io" })
    ~compatibility_profile:Logseq_65_33_or_newer
    ~response_budget_bytes:Worker_pure_data.maximum_response_bytes
    ~default_page_size:Worker_pure_data.default_page_size
  |> Result.get_ok
;;

let sync_config () =
  let limits =
    Sync.limits
      ~maximum_response_bytes:Worker_pure_data.maximum_response_bytes
      ~maximum_artifact_bytes:(1024 * 1024 * 1024)
      ~submission_batch_size:32
    |> Result.get_ok
  in
  Sync.config ~managed_sync_origin:(Uri.of_string "https://api.logseq.io") ~limits
  |> Result.get_ok
;;

let raw_initial () =
  Core.config ~worker:(worker_config ()) ~sync:(sync_config ())
  |> Core.initial
  |> Result.get_ok
;;

let startup_scope state : Sync.startup_scope =
  let f=(Core.view state).sync.snapshot.startup in
  {account_generation=f.account_generation;presentation_generation=f.presentation_generation}
;;
let timeline_scope state : Sync.timeline_scope =
  let s=(Core.view state).sync.snapshot in
  {startup=startup_scope state;graph_id=Option.get s.selected_graph;graph_generation=s.startup.graph_generation}
;;
let initial () = let s=raw_initial () in
  (Core.step s (Sync_event (Sync.Sign_in_requested (startup_scope s)))).next
;;

let test_managed_worker_starts_without_local_open () =
  let transition = Core.step (initial ()) Core.Start in
  Alcotest.check Alcotest.int "no local open effects" 0 (List.length transition.effects);
  Alcotest.check
    Alcotest.bool
    "graph starts closed"
    true
    ((Core.view transition.next).graph.phase = Core.Graph_closed)
;;

let test_closed_graph_request_replies_once () =
  let id = Core.request_id_of_int64 1L in
  let transition =
    Core.step (initial ()) (Core.Graph_request { id; read=observation_read ({Sync.account={managed_sync_origin=Uri.of_string "https://api.logseq.io";user_id="user-1";
      account_generation=1;presentation_generation=1;lifecycle_generation=1L};
      graph_id=uuid "10000000-0000-4000-8000-000000000001";graph_generation=1}) 71L Read.Graph_info 16384 })
  in
  let replies =
    List.filter
      (function
        | Core.Publish (Core.Reply (actual, _)) -> Core.equal_request_id actual id
        | Run_worker _
        | Run_sync _
        | Run_asset _
        | Run_upload _
        | Read_uploads _
        | Close_asset_scope _
        | Deliver_asset_result _
        | Deliver_protected_result _
        | Sync_io_fence_reached _
        | Asset_cleanup_barrier_reached _
        | Publish _ -> false)
      transition.effects
  in
  Alcotest.check Alcotest.int "one terminal reply" 1 (List.length replies)
;;

let test_sync_instructions_are_translated_in_order () =
  let transition =
    Core.step
      (initial ())
      (Sync_event (Sync.Restore_local_account { user_id = "user-1" }))
  in
  match List.map Core.instruction_diagnostic transition.effects with
  | [ "publish:sync-output"; run ] ->
    Alcotest.check
      Alcotest.bool
      "load catalog follows state publication"
      true
      (String.starts_with ~prefix:"run-sync:request:" run)
  | values -> Alcotest.failf "unexpected child order: %s" (String.concat ", " values)
;;

let test_replay_is_deterministic () =
  let replay () =
    let transition =
      Core.step
        (initial ())
        (Sync_event (Sync.Restore_local_account { user_id = "user-1" }))
    in
    Core.view transition.next, transition.effects
  in
  let first_view, first_effects = replay () in
  let second_view, second_effects = replay () in
  Alcotest.check Alcotest.bool "view replay" true (Core.equal_view first_view second_view);
  Alcotest.check
    Alcotest.bool
    "effect replay"
    true
    (Core.equal_instructions first_effects second_effects)
;;

let worker_open_graph_transition () =
  let graph : Sync.graph =
    { graph_id = uuid "11111111-1111-4111-8111-111111111111"
    ; name = "Journal"
    ; schema = { major = 1; minor = 0; exact = true }
    ; encrypted = false
    }
  in
  let auth =
    Core.step
      (initial ())
      (Sync_event (Sync.Account_authenticated { user_id = Some "user" }))
  in
  let fetched =
    List.find_map
      (function
        | Core.Run_sync (Sync.Request (ticket, Sync.Fetch_catalog _)) ->
          Some
            (Core.Sync_event
               (Sync.Runner_completed (Sync.Completion (ticket, Ok [ graph ]))))
        | _ -> None)
      auth.effects
    |> Option.get
  in
  let catalog = Core.step auth.next fetched in
  let selected =
    Core.step catalog.next (Sync_event (Sync.Graph_selected graph.graph_id))
  in
  let inspected =
    List.find_map
      (function
        | Core.Run_worker
            (Core.Request
               (ticket, Core.Handle_sync_worker_effect (Sync.Inspect_mirror request))) ->
          Some
            (Core.Runner_completed
               (Core.Sync_worker_effect_completed
                  ( ticket
                  , Ok
                      { Core.event =
                          Some (Sync.Mirror_inspected (Sync.Mirror_available request))
                      ; lifecycle = Core.Lifecycle_unchanged
                      } )))
        | _ -> None)
      selected.effects
    |> Option.get
  in
  let attaching = Core.step selected.next inspected in
  let attached, scope =
    List.find_map
      (function
        | Core.Run_worker
            (Core.Request
               (ticket, Core.Handle_sync_worker_effect (Sync.Attach_graph request))) ->
          let token =
            Logseq_overlay_db.Types.sync_token_of_string "sync-token:v1:worker-delete"
            |> Result.get_ok
          in
          let checkpoint =
            Logseq_overlay_db.Types.Server_cursor.of_int64 0L
            |> Result.map_error (fun `Negative_cursor -> "negative cursor")
            |> Result.get_ok
          in
          let sync =
            Logseq_overlay_db.Types.sync_view ~token ~checkpoint ~submissions:[]
          in
          let opened =
            Core.database_opened ~database_id:"db-delete" ~graph_id:graph.graph_id
          in
          Some
            ( Core.Runner_completed
                (Core.Sync_worker_effect_completed
                   ( ticket
                   , Ok
                       { Core.event =
                           Some (Sync.Graph_attached { scope = request.scope; sync })
                       ; lifecycle =
                           Core.Lifecycle_opened (opened, request.scope.graph_generation)
                       } ))
            , request.scope )
        | _ -> None)
      attaching.effects
    |> Option.get
  in
  let ready = Core.step attaching.next attached in
  ready, scope
;;

let worker_open_graph () =
  let ready, scope = worker_open_graph_transition () in
  ready.Core.next, scope
;;

let test_current_deletion_preserves_work_until_retirement () =
  let ready, scope = worker_open_graph () in
  let read=observation_read scope 71L Read.Graph_info 16384 in
  let executing =
    Core.step ready (Core.Graph_request { id = Core.request_id_of_int64 11L; read })
  in
  let completion =
    List.find_map
      (function
        | Core.Run_worker instruction ->
          Core.complete_execute
            instruction
            (Error
               (Logseq_db_worker.Error.create
                  ~code:Closed_session
                  ~message:"Request finished."
                  ~details:[]
                |> Result.get_ok))
        | _ -> None)
      executing.effects
    |> Option.get
  in
  let inspecting = Core.step executing.next (Sync_event Sync.Local_outbox_changed) in
  let inspection_completion =
    List.find_map
      (function
        | Core.Run_worker
            (Core.Request (ticket, Core.Handle_sync_worker_effect (Sync.Inspect_sync _)))
          ->
          Some
            (Core.Runner_completed
               (Core.Sync_worker_effect_completed
                  ( ticket
                  , Error
                      (Logseq_db_worker.Error.create
                         ~code:Closed_session
                         ~message:"Inspection finished."
                         ~details:[]
                       |> Result.get_ok) )))
        | _ -> None)
      inspecting.effects
    |> Option.get
  in
  let protected =
    Core.step
      inspecting.next
      (Sync_event (Sync.Local_cache_deletion_requested scope.graph_id))
  in
  Alcotest.(check bool)
    "current-copy deletion preserves the open graph and executing work"
    true
    ((Core.view protected.next).graph.phase = Core.Graph_open
     && (Core.view protected.next).sync.snapshot.local_deletion = None
     && protected.effects = []);
  let retiring =
    Core.step protected.next (Sync_event Sync.Graph_picker_requested)
  in
  Alcotest.(check bool)
    "actual graph retirement closes admission immediately"
    true
    ((Core.view retiring.next).graph.phase = Core.Graph_closing);
  let has_close effects =
    List.exists
      (function
        | Core.Run_worker
            (Core.Request (_, Core.Handle_sync_worker_effect (Sync.Detach_graph _))) ->
          true
        | _ -> false)
      effects
  in
  Alcotest.(check bool)
    "close waits for executing work"
    false
    (has_close retiring.effects);
  let rejected =
    Core.step
      retiring.next
      (Core.Graph_request { id = Core.request_id_of_int64 12L; read })
  in
  Alcotest.(check bool)
    "new reading receives a terminal reply and no execution"
    true
    (List.exists
       (function
         | Core.Publish (Core.Reply _) -> true
         | _ -> false)
       rejected.effects
     && not
          (List.exists
             (function
               | Core.Run_worker _ -> true
               | _ -> false)
             rejected.effects));
  let one_finished = Core.step rejected.next completion in
  Alcotest.(check bool)
    "close still waits for sync DB operation"
    false
    (has_close one_finished.effects);
  let drained = Core.step one_finished.next inspection_completion in
  Alcotest.(check bool)
    "all DB completions release one close"
    true
    (has_close drained.effects);
  let duplicate = Core.step drained.next inspection_completion in
  Alcotest.(check bool)
    "duplicate completion cannot release another close"
    true
    (duplicate.effects = []);
  let close_failure =
    List.find_map
      (function
        | Core.Run_worker
            (Core.Request (ticket, Core.Handle_sync_worker_effect (Sync.Detach_graph _)))
          ->
          Some
            (Core.Runner_completed
               (Core.Sync_worker_effect_completed
                  ( ticket
                  , Error
                      (Logseq_db_worker.Error.create
                         ~code:Closed_session
                         ~message:"private close details"
                         ~details:[]
                       |> Result.get_ok) )))
        | _ -> None)
      drained.effects
    |> Option.get
  in
  let failed = Core.step drained.next close_failure in
  Alcotest.(check bool)
    "ordinary retirement failure cannot authorize local deletion"
    true
    ((Core.view failed.next).sync.snapshot.local_deletion
     = None);
  Alcotest.(check bool)
    "close failure never deletes"
    false
    (List.exists
       (function
         | Core.Run_worker
             (Core.Request (_, Core.Handle_sync_worker_effect (Sync.Delete_mirror _))) ->
           true
         | _ -> false)
       failed.effects)
;;

module Asset = Logseq_db_types.Asset_descriptor
module Transfer = Logseq_sync_pure_reducer.Asset_transfer

let asset_demand ?size (scope : Sync.graph_scope) =
  let version =
    Asset.version ~checksum:(String.make 64 'a') ~file_type:"png" |> Result.get_ok
  in
  let asset =
    Asset.create
      ~uuid:scope.Sync.graph_id
      ~source:(Managed (Some version))
      ~current_checksum:None
      ~size
      ~dimensions:None
    |> Result.get_ok
  in
  Core.Asset_requested
    { graph_generation = scope.graph_generation
    ; event =
        Transfer.Replace
          { consumer = "visible"; priority = Foreground; assets = [ asset ] }
    }
;;

let lookup effects =
  List.find_map
    (function
      | Core.Run_asset (_, Transfer.Check_cache ticket) -> Some ticket
      | _ -> None)
    effects
  |> Option.get
;;

let test_asset_demand_lifecycle () =
  let state, scope = worker_open_graph () in
  let requested = Core.step state (asset_demand scope) in
  let ticket = lookup requested.effects in
  Alcotest.(check bool)
    "live ticket"
    true
    (Core.asset_ticket_current requested.next (Transfer.Lookup ticket));
  let completed =
    Core.step
      requested.next
      (Asset_completed (scope, Transfer.Cache_checked (ticket, Ok (Some "handle"))))
  in
  Alcotest.(check bool)
    "consumer sees cached asset"
    true
    (List.exists
       (function
         | Core.Publish
             (Asset_notice (_, Asset_availability { availability = Ready "handle"; _ }))
           -> true
         | _ -> false)
       completed.effects);
  let switched = Core.step completed.next (Sync_event Sync.Graph_picker_requested) in
  Alcotest.(check bool)
    "scope retired"
    false
    (Core.asset_scope_current switched.next scope);
  Alcotest.(check bool)
    "cache session closed"
    true
    (List.mem (Core.Close_asset_scope scope) switched.effects);
  let stale =
    Core.step
      switched.next
      (Asset_completed (scope, Transfer.Cache_checked (ticket, Ok (Some "handle"))))
  in
  Alcotest.(check int) "stale completion invisible" 0 (List.length stale.effects)
;;

let test_asset_failure_is_independent () =
  let state, scope = worker_open_graph () in
  let requested = Core.step state (asset_demand scope) in
  let ticket = lookup requested.effects in
  let failed =
    Core.step
      requested.next
      (Asset_completed
         (scope, Transfer.Cache_checked (ticket, Error (Invalid_content "bad asset"))))
  in
  Alcotest.(check bool)
    "graph sync state unchanged"
    true
    ((Core.view requested.next).sync = (Core.view failed.next).sync);
  let stale =
    Core.step
      state
      (asset_demand { scope with graph_generation = scope.graph_generation + 1 })
  in
  Alcotest.(check int) "foreign demand rejected" 0 (List.length stale.effects)
;;

let asset_instructions effects =
  List.filter_map
    (function
      | Core.Run_asset (_, instruction) -> Some instruction
      | _ -> None)
    effects
;;

let test_asset_manual_retry_policy () =
  let state, scope = worker_open_graph () in
  let size = 25165824L in
  let demanded = Core.step state (asset_demand ~size scope) in
  let local = lookup demanded.effects in
  let missing =
    Core.step
      demanded.next
      (Core.Asset_completed (scope, Transfer.Cache_checked (local, Ok None)))
  in
  let download =
    List.find_map
      (function
        | Transfer.Fetch ticket -> Some ticket
        | _ -> None)
      (asset_instructions missing.effects)
    |> Option.get
  in
  Alcotest.(check (option int64)) "worker schedules with the descriptor size"
    (Some size) download.version.download_size_hint;
  let failed =
    Core.step
      missing.next
      (Core.Asset_completed (scope, Transfer.Downloaded (download, Error Network)))
  in
  Alcotest.(check bool)
    "production never schedules automatic retry"
    false
    (List.exists
       (function
         | Transfer.Retry_after _ | Fetch _ -> true
         | _ -> false)
       (asset_instructions failed.effects));
  let retry =
    Core.step
      failed.next
      (Core.Asset_requested
         { graph_generation = scope.graph_generation; event = Retry scope.graph_id })
  in
  let local = lookup retry.effects in
  Alcotest.(check bool)
    "manual retry does not bypass local lookup"
    false
    (List.exists
       (function
         | Transfer.Fetch _ -> true
         | _ -> false)
       (asset_instructions retry.effects));
  let hit =
    Core.step
      retry.next
      (Core.Asset_completed (scope, Transfer.Cache_checked (local, Ok (Some "recovered"))))
  in
  Alcotest.(check bool)
    "local recovery is Ready with no download"
    true
    (List.exists
       (function
         | Core.Publish
             (Asset_notice (_, Asset_availability { availability = Ready "recovered"; _ }))
           -> true
         | _ -> false)
       hit.effects
     && not
          (List.exists
             (function
               | Transfer.Fetch _ -> true
               | _ -> false)
             (asset_instructions hit.effects)))
;;

let test_asset_manual_retry_is_unlimited () =
  let state, scope = worker_open_graph () in
  let demanded = Core.step state (asset_demand scope) in
  let rec attempt state local remaining =
    let missing =
      Core.step
        state
        (Core.Asset_completed (scope, Transfer.Cache_checked (local, Ok None)))
    in
    let downloads =
      List.filter_map
        (function
          | Transfer.Fetch ticket -> Some ticket
          | _ -> None)
        (asset_instructions missing.effects)
    in
    Alcotest.(check int)
      "each explicit local miss starts exactly one download"
      1
      (List.length downloads);
    let failed =
      Core.step
        missing.next
        (Core.Asset_completed
           (scope, Transfer.Downloaded (List.hd downloads, Error Not_found)))
    in
    Alcotest.(check bool)
      "failed manual attempt has no automatic timer"
      false
      (List.exists
         (function
           | Transfer.Retry_after _ -> true
           | _ -> false)
         (asset_instructions failed.effects));
    if remaining > 0
    then (
      let retry =
        Core.step
          failed.next
          (Core.Asset_requested
             { graph_generation = scope.graph_generation; event = Retry scope.graph_id })
      in
      attempt retry.next (lookup retry.effects) (remaining - 1))
  in
  attempt demanded.next (lookup demanded.effects) 4
;;

let test_asset_execution_completion_is_delivered () =
  let state, scope = worker_open_graph () in
  let request : Sync.asset_request =
    { scope
    ; operation = "worker-bridge:stage"
    ; action =
        Sync.Stage_asset_file
          { operation = uuid "77000000-0000-4000-8000-000000000001"
          ; file_type = "png"
          ; source_file = "picker-reference"
          }
    }
  in
  let requested = Core.step state (Core.Sync_event (Sync.Asset_requested request)) in
  let ticket =
    List.find_map
      (function
        | Core.Run_sync (Sync.Asset_io (ticket, io)) ->
          Alcotest.(check bool)
            "worker preserves asset request"
            true
            (io.context.scope = request.scope && io.action = request.action);
          Some ticket
        | _ -> None)
      requested.effects
    |> Option.get
  in
  Alcotest.(check bool)
    "request does not resolve its own waiter"
    false
    (List.exists
       (function
         | Core.Deliver_asset_result _ -> true
         | _ -> false)
       requested.effects);
  let result =
    Ok
      (Sync.Asset_staged { file = "staging-reference"; checksum = "checksum"; size = 4L })
  in
  let completed =
    Core.step
      requested.next
      (Core.Sync_event (Sync.Runner_completed (Sync.Asset_completion (ticket, result))))
  in
  Alcotest.(check bool)
    "accepted completion resolves worker waiter"
    true
    (match completed.effects with
     | [ Core.Deliver_asset_result output ] ->
       output.request = request && output.result = result
     | _ -> false)
;;

let test_worker_shutdown_forwards_late_resource_cleanup () =
  let state, scope = worker_open_graph () in
  let request : Sync.asset_request =
    { scope
    ; operation = "worker-shutdown:stage"
    ; action =
        Sync.Stage_asset_file
          { operation = uuid "77000000-0000-4000-8000-000000000007"
          ; file_type = "bin"
          ; source_file = "picker-reference"
          }
    }
  in
  let requested = Core.step state (Core.Sync_event (Sync.Asset_requested request)) in
  let ticket =
    List.find_map
      (function
        | Core.Run_sync (Sync.Asset_io (ticket, _)) -> Some ticket
        | _ -> None)
      requested.effects
    |> Option.get
  in
  let stopped = Core.step requested.next Core.Shutdown in
  Alcotest.(check bool)
    "worker shutdown cancels pending requester"
    true
    (List.exists
       (function
         | Core.Deliver_asset_result output ->
           output.request = request && output.result = Error Sync.Asset_cancelled
         | _ -> false)
       stopped.effects);
  let late =
    Core.step
      stopped.next
      (Core.Sync_event
         (Sync.Runner_completed
            (Sync.Asset_completion
               ( ticket
               , Ok
                   (Sync.Asset_staged
                      { file = "late-staging-reference"
                      ; checksum = "checksum"
                      ; size = 4L
                      }) ))))
  in
  Alcotest.(check bool)
    "stopped worker keeps accepting cleanup completions"
    true
    (Core.view late.next).shutdown;
  Alcotest.(check bool)
    "late resource cleanup is forwarded to sync runner"
    true
    (List.exists
       (function
         | Core.Run_sync (Sync.Asset_cleanup_io ticket) ->
           let io = Sync.asset_cleanup_request ticket in
           io.context.scope = scope
           && io.action = Sync.Release_staged_file "late-staging-reference"
         | _ -> false)
       late.effects)
;;

let test_upload_session () =
  let module U = Logseq_db_worker_pure_reducer.Asset_upload in
  let state, scope = worker_open_graph () in
  let id n =
    Logseq_db_types.Graph_types.Uuid.of_string
      (Printf.sprintf "77000000-0000-4000-8000-%012d" n)
    |> Result.get_ok
  in
  let intent =
    Logseq_db_types.Asset_upload_intent.prepare
      ~replace_reference:None
      ~operation_id:(id 1)
      ~origin:(Uri.to_string scope.account.managed_sync_origin)
      ~account:scope.account.user_id
      ~graph:scope.graph_id
      ~asset:(id 2)
      ~version:
        (Logseq_db_types.Asset_descriptor.version
           ~checksum:(String.make 64 'a')
           ~file_type:"png"
         |> Result.get_ok)
      ~title:"Image"
      ~size:4L
      ~staged_file:"source.bin"
      ~target:(id 3)
      ~local_mutation:(id 4)
      ~metadata_mutation:(id 5)
      ~journal_day:None
      ~journal_title:None
    |> Result.get_ok
  in
  let restore = Core.step state (Upload_requested { graph_generation = scope.graph_generation; operation = intent.operation_id; event = U.Restore intent }) in
  let fresh_retry = Core.step restore.next (Upload_requested { graph_generation = scope.graph_generation; operation = intent.operation_id; event = U.Retry }) in
  Alcotest.(check bool) "fresh restore and retry are inert" true
    (fresh_retry.effects = [] && not (Core.upload_local_committed restore.next scope intent.operation_id) && not (Core.upload_retry_pending restore.next scope intent.operation_id));
  let requested =
    Core.step
      state
      (Upload_requested
         { graph_generation = scope.graph_generation
         ; operation = intent.operation_id
         ; event = U.Start intent
         })
  in
  let ticket =
    List.find_map
      (function
        | Core.Run_upload (_, U.Persist (ticket, _, _)) -> Some ticket
        | _ -> None)
      requested.effects
  in
  Alcotest.(check bool) "worker executes durable upload" true (Option.is_some ticket);
  let ticket = Option.get ticket in
  Alcotest.(check bool)
    "exact upload ticket admitted"
    true
    (Core.upload_ticket_current requested.next ticket);
  let completed = Core.step requested.next (Upload_completed (ticket, U.Persisted)) in
  Alcotest.(check bool)
    "local mutation follows durable intent"
    true
    (List.exists
       (function
         | Core.Run_upload (_, U.Apply_local _) -> true
         | _ -> false)
       completed.effects);
  Alcotest.(check bool)
    "durable upload publishes scoped status"
    true
    (List.exists
       (function
         | Core.Publish
             (Asset_notice
                ( actual
                , Upload_status { operation; asset; target; title; status = U.Preparing }
                )) ->
           actual = scope
           && operation = intent.operation_id
           && asset = intent.asset
           && target = intent.target
           && title = intent.title
         | _ -> false)
       completed.effects);
  let duplicate = Core.step completed.next (Upload_completed (ticket, U.Persisted)) in
  Alcotest.(check bool)
    "duplicate completion does not repeat status"
    true
    (not
       (List.exists
          (function
            | Core.Publish (Asset_notice (_, Upload_status _)) -> true
            | _ -> false)
          duplicate.effects));
  let switched = Core.step completed.next (Sync_event Sync.Graph_picker_requested) in
  Alcotest.(check bool)
    "graph switch cancels upload"
    true
    (List.exists
       (function
         | Core.Run_upload (_, U.Cancel_operation _) -> true
         | _ -> false)
       switched.effects);
  let stale = Core.step switched.next (Upload_completed (ticket, U.Persisted)) in
  Alcotest.(check bool) "late upload completion ignored" true (stale.effects = [])
;;

let recovery_instruction transition =
  List.find_map
    (function
      | Core.Read_uploads ticket -> Some ticket
      | _ -> None)
    transition.Core.effects
;;

let test_upload_recovery () =
  let opened, _ = worker_open_graph_transition () in
  Alcotest.(check bool)
    "graph attachment starts recovery"
    true
    (Option.is_some (recovery_instruction opened));
  let ticket = Option.get (recovery_instruction opened) in
  Alcotest.(check int) "bounded recovery page" 16 ticket.limit;
  let empty = Core.step opened.next (Uploads_loaded (ticket, Ok [])) in
  Alcotest.(check bool)
    "empty page finishes recovery"
    true
    (recovery_instruction empty = None);
  let duplicate = Core.step empty.next (Uploads_loaded (ticket, Ok [])) in
  Alcotest.(check bool)
    "duplicate recovery completion ignored"
    true
    (duplicate.effects = []);
  let switched = Core.step opened.next (Sync_event Sync.Graph_picker_requested) in
  let stale = Core.step switched.next (Uploads_loaded (ticket, Error "obsolete")) in
  Alcotest.(check bool) "old graph recovery ignored" true (stale.effects = [])
;;

let recovery_intent (scope : Sync.graph_scope) n =
  let id n =
    Logseq_db_types.Graph_types.Uuid.of_string
      (Printf.sprintf "88000000-0000-4000-8000-%012d" n)
    |> Result.get_ok
  in
  Logseq_db_types.Asset_upload_intent.prepare
    ~replace_reference:None
    ~operation_id:(id n)
    ~origin:(Uri.to_string scope.account.managed_sync_origin)
    ~account:scope.account.user_id
    ~graph:scope.graph_id
    ~asset:(id (n + 100))
    ~version:
      (Asset.version ~checksum:(String.make 64 'a') ~file_type:"png" |> Result.get_ok)
    ~title:"Recovered image"
    ~size:4L
    ~staged_file:"source.bin"
    ~target:(id 1000)
    ~local_mutation:(id (n + 200))
    ~metadata_mutation:(id (n + 300))
    ~journal_day:None
    ~journal_title:None
  |> Result.get_ok
;;

let test_cancel_during_final_upload_save () =
  let module U = Logseq_db_worker_pure_reducer.Asset_upload in
  let opened, scope = worker_open_graph_transition () in
  let recovery = Option.get (recovery_instruction opened) in
  let intent =
    Logseq_db_types.Asset_upload_intent.restore
      (recovery_intent scope 1) ~phase:Metadata_pending ~revision:4
    |> Result.get_ok
  in
  let restored = Core.step opened.next (Uploads_loaded (recovery, Ok [ intent ])) in
  let stale_scope = { scope with graph_generation = scope.graph_generation + 1 } in
  Alcotest.(check bool) "restored local progress is committed only in exact scope" true
    (Core.upload_local_committed restored.next scope intent.operation_id && not (Core.upload_retry_pending restored.next scope intent.operation_id) && not (Core.upload_local_committed restored.next stale_scope intent.operation_id));
  let inspect =
    List.find_map
      (function Core.Run_upload (_, U.Inspect (ticket, _)) -> Some ticket | _ -> None)
      restored.effects
    |> Option.get
  in
  let saving =
    Core.step restored.next (Upload_completed (inspect, U.Inspected Publication_acknowledged))
  in
  let save, candidate =
    List.find_map
      (function
        | Core.Run_upload
            (_, U.Persist (ticket, ({ phase = Complete; revision = 5; _ } as candidate), Some 4)) ->
          Some (ticket, candidate)
        | _ -> None)
      saving.effects
    |> Option.get
  in
  let cancelling =
    Core.step saving.next
      (Upload_requested
         { graph_generation = scope.graph_generation
         ; operation = intent.operation_id
         ; event = U.Cancel
         })
  in
  Alcotest.(check bool) "cancel waits for the final write" true
    (Core.upload_ticket_current cancelling.next save
     && Core.upload_local_committed cancelling.next scope intent.operation_id
     && not (Core.upload_retry_pending cancelling.next scope intent.operation_id)
     && match cancelling.effects with
        | [ Core.Publish (Asset_notice (_, Upload_status { status = U.Cancelling; _ })) ] -> true
        | _ -> false);
  let saved = Core.step cancelling.next (Upload_completed (save, U.Persisted)) in
  Alcotest.(check bool) "completed upload publishes Uploaded and releases staging" true
    (match saved.effects with
     | [ Core.Publish (Asset_notice (owner, Upload_status { operation; status = U.Uploaded; _ }))
       ; Core.Run_upload (_, U.Release_staging released) ] ->
       owner = scope && operation = intent.operation_id && released = candidate
     | _ -> false);
  Alcotest.(check bool) "terminal upload is removed from canonical queries" true
    (not (Core.upload_local_committed saved.next scope intent.operation_id) && not (Core.upload_retry_pending saved.next scope intent.operation_id))
;;

let test_upload_recovery_backpressure () =
  let opened, scope = worker_open_graph_transition () in
  let first = Option.get (recovery_instruction opened) in
  Alcotest.(check bool)
    "open graph admits an explicit import"
    true
    (Option.is_some
       (Core.import_context opened.next ~graph_generation:scope.graph_generation));
  Alcotest.(check bool)
    "stale graph import rejected"
    true
    (Core.import_context opened.next ~graph_generation:(scope.graph_generation + 1) = None);
  let page from = List.init 16 (fun n -> recovery_intent scope (from + n)) in
  let loaded = Core.step opened.next (Uploads_loaded (first, Ok (page 1))) in
  Alcotest.(check int)
    "bounded restored sessions"
    16
    (List.length
       (List.filter
          (function
            | Core.Run_upload (_, Logseq_db_worker_pure_reducer.Asset_upload.Inspect _) ->
              true
            | _ -> false)
          loaded.effects));
  let second = Option.get (recovery_instruction loaded) in
  let full = Core.step loaded.next (Uploads_loaded (second, Ok (page 17))) in
  Alcotest.(check bool)
    "full session queue stops enumeration"
    true
    (recovery_instruction full = None);
  Alcotest.(check bool)
    "full upload queue rejects import before staging"
    true
    (Core.import_context full.next ~graph_generation:scope.graph_generation = None);
  let cancelled =
    Core.step
      full.next
      (Upload_requested
         { graph_generation = scope.graph_generation
         ; operation = (recovery_intent scope 1).operation_id
         ; event = Logseq_db_worker_pure_reducer.Asset_upload.Cancel
         })
  in
  let save =
    List.find_map
      (function
        | Core.Run_upload
            (_, Logseq_db_worker_pure_reducer.Asset_upload.Persist (ticket, _, _)) ->
          Some ticket
        | _ -> None)
      cancelled.effects
    |> Option.get
  in
  let released =
    Core.step
      cancelled.next
      (Upload_completed (save, Logseq_db_worker_pure_reducer.Asset_upload.Persisted))
  in
  Alcotest.(check bool)
    "terminal status is published before retiring its owner"
    true
    (List.exists
       (function
         | Core.Publish
             (Asset_notice
                ( actual
                , Upload_status
                    { status = Logseq_db_worker_pure_reducer.Asset_upload.Cancelled; _ }
                )) -> actual = scope
         | _ -> false)
       released.effects);
  let third = Option.get (recovery_instruction released) in
  Alcotest.(check int) "resume uses only freed capacity" 1 third.limit;
  Alcotest.(check bool)
    "resume preserves enumeration cursor"
    true
    (third.after = Some (recovery_intent scope 32).operation_id)
;;

let test_upload_recovery_invalid_page () =
  let opened, scope = worker_open_graph_transition () in
  let ticket = Option.get (recovery_instruction opened) in
  let intent = recovery_intent scope 1 in
  let result = Core.step opened.next (Uploads_loaded (ticket, Ok [ intent; intent ])) in
  Alcotest.(check bool)
    "duplicate page is rejected before restoring"
    false
    (List.exists
       (function
         | Core.Run_upload _ -> true
         | _ -> false)
       result.effects);
  Alcotest.(check bool)
    "invalid page is observable"
    true
    (List.exists
       (function
         | Core.Publish (Diagnostic _) -> true
         | _ -> false)
       result.effects);
  let module D=Logseq_db_types.Failure_diagnostic in
  let diagnostic=List.find_map(function
    | Core.Publish(Diagnostic signal) when String.starts_with ~prefix:D.signal_prefix signal ->
      D.decode(String.sub signal (String.length D.signal_prefix) (String.length signal-String.length D.signal_prefix))
    | _->None) result.effects in
  Alcotest.(check (option string)) "invalid recovery page keeps its own reason" (Some "invalidContent")
    (Option.map D.reason diagnostic)
;;

let test_upload_recovery_failure () =
  let opened, _ = worker_open_graph_transition () in
  let ticket = Option.get (recovery_instruction opened) in
  let failed = Core.step opened.next (Uploads_loaded (ticket, Error "Failure(\"PRIVATE_SYNTHETIC_PAYLOAD\")")) in
  let module D=Logseq_db_types.Failure_diagnostic in
  let diagnostic=List.find_map(function
    | Core.Publish(Diagnostic signal) when String.starts_with ~prefix:D.signal_prefix signal ->
      D.decode(String.sub signal (String.length D.signal_prefix) (String.length signal-String.length D.signal_prefix))
    | _->None) failed.effects in
  Alcotest.(check (option string)) "recovery backend failure keeps a separate reason" (Some "persistenceFailed")
    (Option.map D.reason diagnostic);
  Alcotest.(check (option string)) "backend exception class retained without arguments" (Some "exception-failure")
    (Option.map D.source_class diagnostic);
  Alcotest.(check bool)
    "recovery failure observable"
    true
    (List.exists
       (function
         | Core.Publish (Diagnostic _) -> true
         | _ -> false)
       failed.effects);
  Alcotest.(check bool)
    "recovery failure cannot spin"
    true
    (recovery_instruction failed = None);
  let retried = Core.step failed.next (Sync_event (Sync.Online_recovery_requested (timeline_scope failed.next))) in
  Alcotest.(check bool)
    "explicit recovery retries failed enumeration"
    true
    (Option.is_some (recovery_instruction retried));
  let fresh = Option.get (recovery_instruction retried) in
  Alcotest.(check bool) "retry receives a fresh serial" true (fresh.serial > ticket.serial);
  let stale = Core.step retried.next (Uploads_loaded (ticket, Ok [])) in
  Alcotest.(check bool)
    "old failed attempt cannot finish retry"
    true
    (Core.upload_recovery_current stale.next fresh)
;;

let snapshot_activation () =
  let graph : Sync.graph =
    { graph_id = uuid "71111111-1111-4111-8111-111111111111"
    ; name = "Synthetic schema fixture"
    ; schema = { major = 65; minor = 29; exact = true }
    ; encrypted = false
    }
  in
  let auth = Core.step (initial ())
      (Sync_event (Sync.Account_authenticated { user_id = Some "synthetic" })) in
  let catalog = List.find_map (function
    | Core.Run_sync (Sync.Request (ticket, Sync.Fetch_catalog _)) ->
      Some (Core.step auth.next (Sync_event
        (Sync.Runner_completed (Sync.Completion (ticket, Ok [graph])))))
    | _ -> None) auth.effects |> Option.get in
  let selected = Core.step catalog.next (Sync_event (Sync.Graph_selected graph.graph_id)) in
  let missing, _scope = List.find_map (function
    | Core.Run_worker (Core.Request (ticket,
        Core.Handle_sync_worker_effect (Sync.Inspect_mirror request))) ->
      Some (Core.step selected.next (Runner_completed
        (Sync_worker_effect_completed (ticket, Ok
          { event = Some (Sync.Mirror_inspected (Mirror_absent request.scope))
          ; lifecycle = Lifecycle_unchanged }))), request.scope)
    | _ -> None) selected.effects |> Option.get in
  let download = List.find_map (function
    | Core.Run_sync (Sync.Request (ticket, Sync.Fetch_snapshot_metadata _)) ->
      Some (Core.step missing.next (Sync_event (Sync.Runner_completed
        (Sync.Completion (ticket, (Sync.decode_snapshot_metadata {|{"ok":true,"t":42,"url":"https://example.invalid/snapshot"}|} |> Result.map_error (fun message -> Sync.Effect_failed message)))))))
    | _ -> None) missing.effects |> Option.get in
  let activation = List.find_map (function
    | Core.Run_sync (Sync.Request (ticket, Sync.Download_snapshot download_request)) ->
      let artifact = Sync.stage_snapshot_download download_request ~path:"/tmp/synthetic-schema.snapshot" ~expected_rows:1 |> Result.get_ok in
      Some (Core.step download.next (Sync_event (Sync.Runner_completed
        (Sync.Completion (ticket, Ok artifact)))))
    | _ -> None) download.effects |> Option.get in
  let error = Logseq_db_worker.Error.create ~code:Closed_session
      ~message:"Graph schema 65.29 is not supported. Journal requires schema 65.33 or later."
      ~details:[] |> Result.get_ok in
  let failure, success = List.find_map (function
    | Core.Run_worker (Core.Request (ticket,
        Core.Handle_sync_worker_effect (Sync.Activate_snapshot request))) ->
      Some (Core.Runner_completed (Sync_worker_effect_completed (ticket, Error error)),
        Core.Runner_completed (Sync_worker_effect_completed (ticket, Ok
          { event = Some (Sync.Snapshot_activated (Sync.snapshot_activation_completed request))
          ; lifecycle = Lifecycle_unchanged })))
    | _ -> None) activation.effects |> Option.get in
  activation, failure, success, Logseq_db_worker.Error.message error
;;

let test_snapshot_failure_is_terminal_and_retryable () =
  let activation, failure, _, message = snapshot_activation () in
  let failed = Core.step activation.next failure in
  let snapshot = (Core.view failed.next).sync.snapshot in
  Alcotest.(check bool) "failure terminates bootstrap" true
    (snapshot.startup.failure = Some Sync.During_bootstrap && snapshot.sync_phase = Sync.Failed);
  Alcotest.(check (option string)) "specific reason retained" (Some message) snapshot.last_error;
  Alcotest.(check bool) "failure published to UI" true
    (List.exists (function Core.Publish (Sync_output (Sync.State_changed state)) ->
      state.snapshot.last_error = Some message | _ -> false) failed.effects);
  let duplicate = Core.step failed.next failure in
  Alcotest.(check bool) "duplicate completion inert" true
    (Core.equal_view (Core.view failed.next) (Core.view duplicate.next) && duplicate.effects = []);
  let retry = Core.step failed.next (Sync_event (Sync.Online_recovery_requested (timeline_scope failed.next))) in
  Alcotest.(check (option string)) "explicit retry clears failure" None
    (Core.view retry.next).sync.snapshot.last_error;
  let late = Core.step retry.next failure in
  Alcotest.(check bool) "old failure cannot poison retry" true
    (Core.equal_view (Core.view retry.next) (Core.view late.next) && late.effects = [])
;;

let test_snapshot_success_and_late_switch_completions () =
  let activation, failure, success, _ = snapshot_activation () in
  let succeeded = Core.step activation.next success in
  let attaching = List.find_map (function
    | Core.Run_worker (Core.Request (ticket,
        Core.Handle_sync_worker_effect (Sync.Inspect_mirror request))) ->
      Some (Core.step succeeded.next (Runner_completed (Sync_worker_effect_completed
        (ticket, Ok { event = Some (Sync.Mirror_inspected (Mirror_available request))
                   ; lifecycle = Lifecycle_unchanged }))))
    | _ -> None) succeeded.effects |> Option.get in
  Alcotest.(check bool) "success proceeds to attachment" true
    (List.exists (function Core.Run_worker (Core.Request (_,
      Core.Handle_sync_worker_effect (Sync.Attach_graph _))) -> true | _ -> false) attaching.effects);
  Alcotest.(check (option string)) "success has no failure" None
    (Core.view succeeded.next).sync.snapshot.last_error;
  let switched = Core.step activation.next (Sync_event Sync.Graph_picker_requested) in
  List.iter (fun completion ->
    let late = Core.step switched.next completion in
    Alcotest.(check bool) "retired graph keeps selected state" true
      ((Core.view switched.next).sync = (Core.view late.next).sync);
    Alcotest.(check bool) "retired graph keeps lifecycle" true
      ((Core.view switched.next).graph = (Core.view late.next).graph);
    let work = List.filter (function
      | Core.Run_worker (Core.Request (_, Core.Handle_sync_worker_effect (Sync.Detach_graph _))) -> false
      | _ -> true) late.effects in
    Alcotest.(check (list string)) "retired graph emits only pending close cleanup" []
      (List.map Core.instruction_diagnostic work))
    [failure; success]
;;

let test_local_restore_worker_failures_are_terminal () =
  let error = Logseq_db_worker_contract.Error.create
    ~code:Logseq_db_worker_contract.Error.Closed_session ~message:"synthetic local IO failure" ~details:[] |> Result.get_ok in
  let make () =
    let restored = Core.step (initial ()) (Sync_event (Sync.Restore_local_account {user_id="local-user"})) in
    let graph : Sync.graph = {graph_id=uuid "11111111-1111-4111-8111-111111111111";
      name="Synthetic";schema={major=1;minor=0;exact=true};encrypted=false} in
    let cache = Sync.catalog_cache ~user_id:"local-user" ~graphs:[graph] ~selected_graph:(Some graph.graph_id) in
    let event = List.find_map (function
      | Core.Run_sync (Sync.Request (ticket, Sync.Load_catalog _)) ->
        Some (Core.Sync_event (Sync.Runner_completed (Sync.Completion(ticket,Ok (Some cache)))))
      | _ -> None) restored.effects |> Option.get in
    Core.step restored.next event in
  List.iter (fun attach ->
    let selected = make () in
    let ticket,request = List.find_map (function
      | Core.Run_worker (Core.Request(ticket,Core.Handle_sync_worker_effect(Sync.Inspect_mirror request))) ->Some(ticket,request)
      | _->None) selected.effects |> Option.get in
    let flight,ticket = if not attach then selected,ticket else
      let attaching = Core.step selected.next (Runner_completed (Sync_worker_effect_completed(ticket,
        Ok {Core.event=Some(Sync.Mirror_inspected(Mirror_available request));lifecycle=Lifecycle_unchanged}))) in
      let ticket = List.find_map (function
        | Core.Run_worker (Core.Request(ticket,Core.Handle_sync_worker_effect(Sync.Attach_graph _)))->Some ticket
        | _->None) attaching.effects |> Option.get in attaching,ticket in
    let failed = Core.step flight.next (Runner_completed (Sync_worker_effect_completed(ticket,Error error))) in
    let f = (Core.view failed.next).sync.snapshot.startup in
    Alcotest.(check bool) "worker IO failure releases startup loading" true
      (not f.restoring_local && f.failure=Some Sync.During_local_restore);
    let duplicate = Core.step failed.next (Runner_completed (Sync_worker_effect_completed(ticket,Error error))) in
    Alcotest.(check int) "duplicate failure is inert" 0 (List.length duplicate.effects);
    let retired=Core.step flight.next (Sync_event Sync.Graph_picker_requested) in
    let late=Core.step retired.next (Runner_completed(Sync_worker_effect_completed(ticket,Error error))) in
    Alcotest.(check bool) "retired local restore keeps sync state" true
      ((Core.view late.next).sync=(Core.view retired.next).sync);
    Alcotest.(check bool) "retired local restore cannot report into another graph" false
      (List.exists(function Core.Publish(Diagnostic _)->true | _->false)late.effects)
  ) [false;true]
;;

let test_authoritative_failure_categories_reach_diagnostics () =
  let module Error = Logseq_db_worker.Error in
  List.iter (fun (code, category, message) ->
    let ready, graph = worker_open_graph_transition () in
    let connection = List.find_map (function
      | Core.Run_sync (Sync.Start_websocket request) -> Some request.scope
      | _ -> None) ready.effects |> Option.get in
    let opened = Core.step ready.next (Sync_event (Sync.Websocket_opened connection)) in
    let cursor = Logseq_db_types.Server_cursor.of_int64 1L |> Result.get_ok in
    let tx : Logseq_sync_pure_reducer.Sync_protocol.Server.pull_transaction =
      {t=cursor;tx="[[\"~:db/retractEntity\",99999]]";outliner_op=None} in
    let pending = Core.step opened.next (Sync_event (Sync.Websocket_message
      (connection, Pull_ok {t=cursor;checksum=None;txs=[tx]}))) in
    let ticket = List.find_map (function
      | Core.Run_worker (Core.Request (ticket, Handle_sync_worker_effect (Sync.Apply_authoritative_batch _))) -> Some ticket
      | _ -> None) pending.effects |> Option.get in
    let origin = Error.create_cause ~component:Managed_sync ~operation:"applyAuthoritative"
      ~code:(Some category) ~message |> Result.get_ok in
    let error = Error.create_with_origin ~code ~message ~details:[] ~origin |> Result.get_ok in
    let failure = Core.Runner_completed (Sync_worker_effect_completed (ticket, Error error)) in
    let failed = Core.step pending.next failure in
    Alcotest.(check (option string)) "Last error retains category" (Some message)
      (Core.view failed.next).sync.snapshot.last_error;
    Alcotest.(check bool) "Worker diagnostics retain category" true
      (List.exists (function Core.Publish (Diagnostic signal) ->
        signal="worker.applyAuthoritative." ^ category | _ -> false) failed.effects);
    Alcotest.(check bool) "local graph remains open" true
      ((Core.view failed.next).graph.phase=Graph_open && graph.graph_generation=(Core.view failed.next).graph.generation);
    Alcotest.(check int) "duplicate completion is inert" 0
      (List.length (Core.step failed.next failure).effects);
    let retired=Core.step pending.next (Sync_event Sync.Graph_picker_requested) in
    let late=Core.step retired.next failure in
    Alcotest.(check bool) "retired authoritative completion keeps sync state" true
      ((Core.view late.next).sync=(Core.view retired.next).sync);
    Alcotest.(check bool) "retired authoritative completion cannot report into another graph" false
      (List.exists(function Core.Publish(Diagnostic _)->true | _->false)late.effects))
    [ Error.Closed_session, "authoritativeDatabaseClosed", "Authoritative database is closed."
    ; Conflict, "authoritativeSyncTokenConflict", "Authoritative sync version changed."
    ; Ambiguous_sync_state, "authoritativeCursorDiscontinuous", "Authoritative transaction cursors are not continuous."
    ; Unsupported_semantics, "authoritativeDecodeFailed", "Authoritative transaction format is unsupported." ]
;;


let resident_worker_fixture () =
  let ready, first_scope = worker_open_graph () in
  let first_id=first_scope.Sync.graph_id in
  let second_id=uuid "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb" in
  let snapshot=(Core.view ready).sync.snapshot in
  let second : Sync.graph = {(List.hd snapshot.catalog) with graph_id=second_id;name="Second synthetic graph"} in
  let requested=Core.step ready (Sync_event (Sync.Catalog_refresh_requested (startup_scope ready))) in
  let fetched=List.find_map (function
    | Core.Run_sync (Sync.Request (ticket,Sync.Fetch_catalog _)) ->
      Some (Core.Sync_event (Sync.Runner_completed (Sync.Completion (ticket,Ok (snapshot.catalog @ [second])))))
    | _ -> None) requested.effects |> Option.get in
  let catalog=Core.step requested.next fetched in
  let configured=Core.step catalog.next (Sync_event (Sync.Resident_graphs_changed [first_id;second_id])) in
  let rec open_requests core = function
    | [] -> core
    | Core.Run_worker (Core.Request (ticket,Core.Handle_sync_worker_effect (Sync.Inspect_mirror request))) :: rest ->
      let next=Core.step core (Runner_completed (Sync_worker_effect_completed (ticket,
        Ok {event=Some (Sync.Mirror_inspected (Mirror_available request));lifecycle=Lifecycle_unchanged}))) in
      open_requests next.next (next.effects @ rest)
    | Core.Run_worker (Core.Request (ticket,Core.Handle_sync_worker_effect (Sync.Attach_graph request))) :: rest ->
      let database_id="resident-" ^ Logseq_db_types.Graph_types.Uuid.to_string request.scope.graph_id in
      let database=Core.database_opened ~database_id ~graph_id:request.scope.graph_id in
      let module O=Logseq_overlay_db.Types in
      let sync=O.sync_view ~token:(O.sync_token_of_string "sync-token:v1:resident" |> Result.get_ok)
        ~checkpoint:(O.Server_cursor.of_int64 0L |> Result.get_ok) ~submissions:[] in
      let next=Core.step core (Runner_completed (Sync_worker_effect_completed (ticket,
        Ok {event=Some (Sync.Graph_attached {scope=request.scope;sync});
          lifecycle=Lifecycle_opened (database,request.scope.graph_generation)}))) in
      open_requests next.next rest
    | _ :: rest -> open_requests core rest in
  let opened=open_requests configured.next configured.effects in
  opened,first_scope,second_id
;;
let test_single_graph_reopen_survives_late_detach () =
  let ready, old_scope = worker_open_graph () in
  let closing = Core.step ready (Sync_event Sync.Graph_picker_requested) in
  let detach_ticket = List.find_map (function
    | Core.Run_worker (Core.Request (ticket,
        Core.Handle_sync_worker_effect (Sync.Detach_graph scope))) when scope=old_scope -> Some ticket
    | _ -> None) closing.effects |> Option.get in
  let selecting = Core.step closing.next (Sync_event (Sync.Graph_selected old_scope.graph_id)) in
  let inspect_ticket, inspect_request = List.find_map (function
    | Core.Run_worker (Core.Request (ticket,
        Core.Handle_sync_worker_effect (Sync.Inspect_mirror request))) -> Some (ticket, request)
    | _ -> None) selecting.effects |> Option.get in
  let inspected = Core.step selecting.next (Runner_completed (Sync_worker_effect_completed
    (inspect_ticket, Ok { event = Some (Sync.Mirror_inspected (Mirror_available inspect_request))
                        ; lifecycle = Lifecycle_unchanged }))) in
  let attach_ticket, attach_request = List.find_map (function
    | Core.Run_worker (Core.Request (ticket,
        Core.Handle_sync_worker_effect (Sync.Attach_graph request))) -> Some (ticket, request)
    | _ -> None) inspected.effects |> Option.get in
  Alcotest.(check bool) "reopen selects a fresh generation" true
    (attach_request.scope.graph_id=old_scope.graph_id
     && attach_request.scope.graph_generation<>old_scope.graph_generation);
  let database_id = "reopen-new" in
  let database = Core.database_opened ~database_id ~graph_id:attach_request.scope.graph_id in
  let module O=Logseq_overlay_db.Types in
  let sync=O.sync_view ~token:(O.sync_token_of_string "sync-token:v1:reopen" |> Result.get_ok)
    ~checkpoint:(O.Server_cursor.of_int64 0L |> Result.get_ok) ~submissions:[] in
  let attached = Core.step inspected.next (Runner_completed (Sync_worker_effect_completed
    (attach_ticket, Ok { event = Some (Sync.Graph_attached {scope=attach_request.scope;sync})
                       ; lifecycle = Lifecycle_opened (database,attach_request.scope.graph_generation) }))) in
  let coordination = Core.coordination_state attached.next in
  Alcotest.(check bool) "new incarnation is open before old detach settles" true
    (Option.map (fun (scope:Sync.timeline_scope)->scope.graph_id,scope.graph_generation)
       coordination.sync.selected=Some(old_scope.graph_id,attach_request.scope.graph_generation)
     && List.exists (fun ((scope:Sync.graph_scope),(state:Core.graph_state))->
       scope=attach_request.scope && state.phase=Core.Graph_open && state.generation=scope.graph_generation)
       coordination.residents);
  let request id = Core.Graph_request_for_scope {scope=attach_request.scope;
    id=Core.request_id_of_int64 id;read=observation_read attach_request.scope 71L Read.Graph_info 16384} in
  let uses_new_database (transition:Core.transition) = List.exists (function
    | Core.Run_worker (Core.Request (_,Execute_request{database;_}))->
      Core.database_handle_id database=database_id
    | _->false) transition.effects in
  let read = Core.step attached.next (request 811L) in
  Alcotest.(check bool) "reopened scope executes against new database" true (uses_new_database read);
  let detached = Core.step read.next (Runner_completed (Sync_worker_effect_completed
    (detach_ticket, Ok { event = Some (Sync.Graph_detached (old_scope, Ok()))
                       ; lifecycle = Lifecycle_closed old_scope.graph_generation }))) in
  let final = Core.coordination_state detached.next in
  Alcotest.(check bool) "late old detach preserves reopened incarnation" true
    (List.map (fun ((scope:Sync.graph_scope),(state:Core.graph_state))->
       scope.graph_generation,state.phase) final.residents
       = [attach_request.scope.graph_generation, Core.Graph_open]
     && List.map (fun (scope:Sync.graph_scope)->scope.graph_generation)
          (Core.graph_scopes detached.next)=[attach_request.scope.graph_generation]);
  let after = Core.step detached.next (request 812L) in
  Alcotest.(check bool) "reopened scope keeps serving after old detach" true
    (uses_new_database after)
;;
let test_resident_worker_routes_by_scope () =
  let opened,first_scope,second_id=resident_worker_fixture () in
  Alcotest.(check int) "two independent DB scopes remain open" 2 (List.length (Core.graph_scopes opened));
  let second_scope=List.find (fun (scope:Sync.graph_scope)->scope.graph_id=second_id) (Core.graph_scopes opened) in
  let read scope=observation_read scope 71L Read.Graph_info 16384 in
  let started=Core.step opened (Graph_request_for_scope {scope=first_scope;id=Core.request_id_of_int64 101L;read=read first_scope}) in
  let execution=List.find_map (function Core.Run_worker ((Core.Request (_,Execute_request _)) as instruction)->Some instruction | _->None) started.effects |> Option.get in
  let focused=Core.step started.next (Sync_event (Sync.Visible_graph_changed second_id)) in
  let hidden=Core.step focused.next (Graph_request_for_scope {scope=first_scope;id=Core.request_id_of_int64 102L;read=read first_scope}) in
  Alcotest.(check bool) "hidden request still targets first database" true
    (List.exists (function Core.Run_worker (Core.Request (_,Execute_request {database;_}))->
      Core.database_handle_id database="db-delete" | _->false) hidden.effects);
  let second=Core.step hidden.next (Graph_request_for_scope {scope=second_scope;id=Core.request_id_of_int64 103L;read=read second_scope}) in
  Alcotest.(check bool) "visible request targets its own database" true
    (List.exists (function Core.Run_worker (Core.Request (_,Execute_request {database;_}))->
      Core.database_handle_id database="resident-" ^ Logseq_db_types.Graph_types.Uuid.to_string second_id | _->false) second.effects);
  let completion=Core.complete_execute execution (Error (Logseq_db_worker.Error.create
    ~code:Closed_session ~message:"Synthetic terminal read." ~details:[] |> Result.get_ok)) |> Option.get in
  let completed=Core.step second.next completion in
  Alcotest.(check bool) "late completion replies to original request exactly once" true
    (List.exists (function Core.Publish (Reply (id,_))->Core.request_id_to_int64 id=101L | _->false) completed.effects);
  let duplicate=Core.step completed.next completion in
  Alcotest.(check bool) "duplicate completion cannot reply twice" false
    (List.exists (function Core.Publish (Reply _)->true | _->false) duplicate.effects)
;;

let test_resident_worker_closes_every_scope () =
  List.iter (fun event ->
    let opened,_,_=resident_worker_fixture () in
    let closing=Core.step opened event in
    let detached=List.filter_map (function
      | Core.Run_worker (Core.Request (ticket,Handle_sync_worker_effect (Sync.Detach_graph scope))) -> Some(ticket,scope)
      | _->None) closing.effects in
    Alcotest.(check int) "every removed DB independently drains and detaches" 2 (List.length detached);
    let terminal=List.fold_left (fun state (ticket,scope)->
      (Core.step state (Runner_completed (Sync_worker_effect_completed (ticket,
        Ok {event=Some(Sync.Graph_detached(scope,Ok()));lifecycle=Lifecycle_closed scope.graph_generation})))).next)
      closing.next detached in
    Alcotest.(check int) "no removed graph remains admitted" 0 (List.length(Core.graph_scopes terminal)))
    [Core.Sync_event(Sync.Resident_graphs_changed []);Core.Sync_event(Sync.Account_authenticated{user_id=None})]
let test_resident_worker_shutdown_closes_all_databases () =
  let opened,_,_=resident_worker_fixture () in
  let stopped=Core.step opened Shutdown in
  let databases=List.filter_map (function
    | Core.Run_worker(Core.Request(_,Close_database database))->Some(Core.database_handle_id database)
    | _->None) stopped.effects in
  Alcotest.(check int) "shutdown closes both resident databases" 2 (List.length(List.sort_uniq String.compare databases))
;;
let test_resident_worker_cold_restore_keeps_open_tickets () =
 List.iter(fun count->
  let graphs=List.init count(fun n->({graph_id=uuid(Printf.sprintf "65000000-0000-4000-8000-%012d" (n+1));name="Cached synthetic";
    schema={major=65;minor=33;exact=true};encrypted=false}:Sync.graph)) in
  let ids=List.map(fun(g:Sync.graph)->g.graph_id) graphs in
  let selected=List.nth ids (count-1) in
  let cache=Sync.catalog_cache ~user_id:"cached-resident" ~graphs ~selected_graph:(Some selected)
    |> Sync.encode_catalog_cache |> Yojson.Safe.from_string |> Yojson.Safe.Util.to_assoc in
  let cache=`Assoc(("cache_resident_graphs",`List(List.map(fun id->`String(Logseq_db_types.Graph_types.Uuid.to_string id)) ids))::cache)
    |> Yojson.Safe.to_string |> Sync.decode_catalog_cache |> Result.get_ok in
  let restoring=Core.step (raw_initial ()) (Sync_event(Sync.Restore_local_account{user_id="cached-resident"})) in
  let completion=List.find_map(function Core.Run_sync(Sync.Request(ticket,Sync.Load_catalog _))->
    Some(Core.Sync_event(Sync.Runner_completed(Sync.Completion(ticket,Ok(Some cache)))))|_->None) restoring.effects |> Option.get in
  let restored=Core.step restoring.next completion in
  let inspections=List.filter_map(function Core.Run_worker(Core.Request(ticket,Handle_sync_worker_effect(Sync.Inspect_mirror request)))->Some(ticket,request)|_->None) restored.effects in
  Alcotest.(check int) "one cold local inspection per resident" count (List.length inspections);
  let opened=List.fold_left(fun state (ticket,(request:Sync.mirror_request))->
    let attaching=Core.step state (Runner_completed(Sync_worker_effect_completed(ticket,
      Ok{event=Some(Sync.Mirror_inspected(Mirror_available request));lifecycle=Lifecycle_unchanged}))) in
    let attachment=List.find_map(function Core.Run_worker(Core.Request(ticket,Handle_sync_worker_effect(Sync.Attach_graph _)))->Some ticket|_->None) attaching.effects in
    Alcotest.(check bool) "cached inspection ticket survives session restore" true (Option.is_some attachment);
    let database=Core.database_opened ~database_id:("cached-" ^ Logseq_db_types.Graph_types.Uuid.to_string request.scope.graph_id) ~graph_id:request.scope.graph_id in
    let module O=Logseq_overlay_db.Types in
    let sync=O.sync_view ~token:(O.sync_token_of_string "sync-token:v1:cached" |> Result.get_ok)
      ~checkpoint:(O.Server_cursor.of_int64 0L |> Result.get_ok) ~submissions:[] in
    (Core.step attaching.next (Runner_completed(Sync_worker_effect_completed(Option.get attachment,
      Ok{event=Some(Sync.Graph_attached{scope=request.scope;sync});lifecycle=Lifecycle_opened(database,request.scope.graph_generation)})))).next)
    restored.next (List.rev inspections) in
  Alcotest.(check bool) "cold restore preserves last focused graph" true ((Core.view opened).sync.snapshot.selected_graph=Some selected);
  List.iter(fun scope->
    Alcotest.(check bool) "each restored graph really opens" true
      (Option.fold ~none:false ~some:(fun(g:Core.graph_state)->g.phase=Core.Graph_open) (Core.graph_state_for_scope opened scope));
    let read=Core.step opened (Graph_request_for_scope{scope;id=Core.request_id_of_int64 901L;read=observation_read scope 71L Read.Graph_info 16384}) in
    Alcotest.(check bool) "restored scope executes against its own DB" true
      (List.exists(function Core.Run_worker(Core.Request(_,Execute_request{database;_}))->
        Core.database_handle_id database="cached-" ^ Logseq_db_types.Graph_types.Uuid.to_string scope.graph_id|_->false) read.effects)) (Core.graph_scopes opened)) [1;2;3]
;;

let test_coordination_owner_snapshot () =
  let opened,first,second=resident_worker_fixture () in
  let before=Core.coordination_state opened in
  Alcotest.(check int) "all resident identities" 2 (List.length before.residents);
  Alcotest.(check bool) "account belongs to owner" true (Option.is_some before.sync.account);
  List.iter (fun ((scope:Sync.graph_scope),state) ->
    Alcotest.(check bool) "exact open lifetime" true
      (state.Core.phase=Graph_open && state.generation=scope.Sync.graph_generation)) before.residents;
  let switched=(Core.step opened (Sync_event (Sync.Visible_graph_changed second))).next in
  let back=(Core.step switched (Sync_event (Sync.Visible_graph_changed first.graph_id))).next in
  let after=Core.coordination_state back in
  Alcotest.(check bool) "focus preserves execution scopes" true
    (List.map fst before.residents=List.map fst after.residents);
  Alcotest.(check bool) "selection follows current owner" true
    (Option.map (fun (owner:Sync.timeline_scope)->owner.graph_id)
       (Core.coordination_state switched).sync.selected=Some second
     && Option.map (fun (owner:Sync.timeline_scope)->owner.graph_id)
       after.sync.selected=Some first.graph_id);
  let removed=(Core.step back (Sync_event (Sync.Resident_graphs_changed [first.graph_id]))).next in
  let deleting=Core.step removed (Sync_event (Sync.Local_cache_deletion_requested second)) in
  let current=Core.coordination_state deleting.next in
  Alcotest.(check bool) "exact deletion target is visible" true
    (Option.fold ~none:false ~some:(fun ((scope:Sync.graph_scope),_) ->
      scope.graph_id=second) current.sync.deletion);
  let empty=Core.coordination_state (raw_initial ()) in
  Alcotest.(check bool) "empty bootstrap has no invented account" true
    (empty.sync.account=None && empty.residents=[] && empty.sync.selected=None)
;;

let test_scoped_read_byte_budget () =
  let opened,scope=worker_open_graph() in
  let id=Core.request_id_of_int64 730L in
  let run maximum_bytes=Core.step opened(Core.Graph_request_for_scope{
    scope;id;read=observation_read scope 71L Read.Graph_info maximum_bytes})in
  let valid=run 16384 in
  Alcotest.(check bool) "scoped read preserves its byte bound" true
    (List.exists(function Core.Run_worker(Core.Request(_,Core.Execute_request{read=Read.Read_query(budget,_);_}))->
      Read.For_worker.read_budget_maximum_bytes budget=16384|_->false)valid.effects);
  let Read.Read_query(source,_) = observation_read scope 71L Read.Graph_info 16384 in
  List.iter(fun maximum_bytes->
    Alcotest.(check bool) "public abstract budget rejects invalid byte bounds" true
      (Result.is_error(Read.read_budget(Read.For_worker.read_budget_owner source)
        ~maximum_items:1 ~maximum_bytes))) [0;-1;Worker_pure_data.maximum_response_bytes+1]

;;

let test_pure_read_page_bounds () =
  let target=uuid "60000000-0000-4000-8000-000000000001" in
  let day=Read.journal_day 20260901 |> Result.get_ok in
  for count=1 to Worker_pure_data.maximum_page_size do
    let check : type a. a Read.query -> unit = fun query->
      let rec drain steps current=
        if steps>10 then Alcotest.fail "pure page policy did not terminate";
        match Read.smaller_page_size query current with
        |None->Alcotest.(check int) "only a singleton is irreducible" 1 current
        |Some next->
          Alcotest.(check bool) "ordinary fetch bound strictly decreases" true(next>0 && next<current);
          drain(steps+1)next
      in drain 0 count in
    check(Read.Journals{from_day=day;through_day=day;after=None;revision=Some "source-revision"});
    check(Read.Block_summary{block=target;after=None});
    check(Read.Children{parent=target;after=None});
    check(Read.Child_members{parent=target;revision=Some "source-revision";after=None});
    check(Read.Tree{page=target;maximum_depth=2;after=None;revision=Some "source-revision"});
    check(Read.Favorites None);
    check(Read.Task_statuses None);
    check(Read.Assets{roots=[target];recursive=true;after=None});
    check(Read.Changes{generation="source";after=None})
  done;
  let unpaged : type a. a Read.query -> unit=fun query->
    Alcotest.(check bool) "unpaged query cannot be shortened" true(Read.smaller_page_size query 32=None)in
  unpaged Read.Graph_info;unpaged Read.Admission;unpaged(Read.Journal day);
  unpaged(Read.Page{uuid=target;revision=None});unpaged(Read.Outline_block{uuid=target;revision=None});
  unpaged(Read.Asset_descriptors[target]);unpaged(Read.Task_status_definitions[target])

;;

let test_observation_registry () =
  let module O = Core.Observation_registry in
  let _, scope = worker_open_graph () in
  let id = uuid "10000000-0000-4000-8000-000000007001" in
  let reserve state scope query maximum_bytes =
    O.reserve state ~registration:71L ~id ~scope ~read:(observation_read scope 71L query maximum_bytes)
  in
  let live, decision = reserve O.empty scope Read.Graph_info 16384 in
  Alcotest.(check bool) "first query registration is admitted" true (decision = O.Start);
  Alcotest.(check bool)
    "initial observation epoch is live"
    true
    (O.current live ~registration:71L ~id ~epoch:0L);
  let again, decision = reserve live scope Read.Graph_info 16384 in
  Alcotest.(check bool)
    "duplicate registration does not allocate"
    true
    (decision = O.Existing);
  Alcotest.(check int) "only one active listener" 1 (O.active again);
  let _, decision = reserve live scope Read.Admission 16384 in
  Alcotest.(check bool)
    "same ID cannot change query"
    true
    (decision = O.Mismatch || decision = O.Invalid);
  let other = { scope with graph_generation = scope.graph_generation + 1 } in
  let _, release = O.release live ~registration:71L ~id ~scope:other in
  Alcotest.(check bool)
    "foreign generation cannot retire listener"
    true
    (release = O.Wrong_owner);
  let focused =
    { scope with account = { scope.account with presentation_generation = 99 } }
  in
  let _, decision = reserve live focused Read.Graph_info 16384 in
  Alcotest.(check bool)
    "presentation focus does not replace execution"
    true
    (decision = O.Existing);
  let changed, epoch = O.advance live ~registration:71L ~id in
  Alcotest.(check (option int64)) "invalidation advances epoch" (Some 1L) epoch;
  Alcotest.(check bool)
    "old read cannot publish"
    false
    (O.current changed ~registration:71L ~id ~epoch:0L);
  let retired, release = O.release changed ~registration:71L ~id ~scope in
  Alcotest.(check bool) "release fences before IO ACK" true (release = O.Release);
  Alcotest.(check int)
    "capacity remains reserved before physical ACK"
    1
    (O.active retired);
  let settled = O.released retired ~registration:71L ~id ~scope in
  Alcotest.(check int) "only physical ACK makes capacity reusable" 0 (O.active settled);
  let _, decision = reserve retired scope Read.Graph_info 16384 in
  Alcotest.(check bool) "retired request cannot resurrect" true (decision = O.Retired);
  let early, release = O.release O.empty ~registration:71L ~id ~scope in
  Alcotest.(check bool)
    "cancel before registration creates a fence"
    true
    (release = O.Unknown);
  let _, decision = reserve early scope Read.Graph_info 16384 in
  Alcotest.(check bool)
    "registration after cancel cannot allocate"
    true
    (decision = O.Retired);
  let scoped = O.retire_registration settled ~registration:71L in
  Alcotest.(check int) "binding cleanup retires bounded tombstones" 0 (O.retained scoped)
;;

let test_observation_registry_traces () =
  let module O = Core.Observation_registry in
  let module T = O.Test in
  let _, scope = worker_open_graph () in
  let other = { scope with graph_generation = scope.graph_generation + 1 } in
  let focused =
    { scope with account = { scope.account with presentation_generation = 99 } }
  in
  let id = uuid "10000000-0000-4000-8000-000000007002" in
  let key = 71L, id in
  let reserve_event ((registration, _) as key) scope =
    O.Reserve_requested
      (key, scope, observation_read scope registration Read.Graph_info 16384)
  in
  let events : O.input_event list =
    [ reserve_event key scope
    ; reserve_event key other
    ; Release_requested (key, scope)
    ; Release_requested (key, other)
    ; Advance_requested key
    ; Physical_release_completed (key, scope)
    ; Physical_release_completed (key, other)
    ; Reserve_requested (key, scope, observation_read scope 71L Read.Admission 0)
    ; reserve_event key focused
    ; Registration_retired 70L
    ]
  in
  let step trace state event =
    let fail reason =
      Alcotest.failf
        "%s from %s after [%s]"
        reason
        (T.show state)
        (List.rev_map T.show_input_event (event :: trace) |> String.concat "; ")
    in
    if not (T.precond state event) then fail "observation input is inadmissible";
    let transition = T.step state event in
    if not (T.postcond state event transition)
    then fail "observation transition violates contract";
    transition.next
  in
  let initial = T.initial () |> Result.get_ok in
  for length = 0 to 5 do
    let rec walk trace state remaining =
      if remaining > 0
      then
        List.iter
          (fun event ->
             let next = step trace state event in
             walk (event :: trace) next (remaining - 1))
          events
    in
    walk [] initial length
  done;
  let first = reserve_event key scope in
  let second = reserve_event (72L, id) other in
  let seeded = step [ first ] (step [] initial first) second in
  for seed = 0 to 199 do
    let rand = Random.State.make [| 0x0b5; seed |] in
    let rec walk trace state remaining =
      if remaining > 0
      then (
        let event = QCheck.Gen.generate1 ~rand (T.arb_input_event state).gen in
        let next = step trace state event in
        walk (event :: trace) next (remaining - 1))
    in
    walk [ second; first ] seeded 50
  done
;;

let test_single_graph_change_broadcast_keeps_scope () =
  let state,scope=worker_open_graph () in
  let push=Worker_pure_data.Resync_required {generation="g";reason="actual producer resync"} in
  let result=Core.step state(Core.Projection_push_for_scope(scope,push)) in
  Alcotest.(check bool) "one resident preserves its actual event scope" true
    (List.exists(function Core.Publish(Core.Scoped_graph_push(actual,value))->actual=scope && value=push|_->false)result.effects)
;;

let test_changefeed_owner_properties () =
  let module O = Core.Changefeed_owner in
  let module C = O.Test in
  let open O in
  let initial = C.initial () |> Result.get_ok in
  let checked state event =
    if not (C.precond state event)
    then QCheck.Test.fail_reportf "inadmissible %s from %s" (C.show_input_event event) (C.show state);
    let transition = C.step state event in
    if not (C.postcond state event transition)
    then
      QCheck.Test.fail_reportf "%s from %s reached %s"
        (C.show_input_event event) (C.show state) (C.show transition.next);
    transition.next
  in
  let _, scope = worker_open_graph () in
  let delivery registration ~after ~through =
    let read = observation_read scope registration (Read.Changes { generation = "g"; after }) 16384 in
    let Read.Read_query (budget, _) = read in
    let window : Worker_pure_data.change_window =
      { id = through; predecessor = "p0"; successor = "p1"; block_uuids = []
      ; page_uuids = []; structure_interests = []
      }
    in
    let batch =
      Read.For_worker.change_batch ~change_owner:(Read.For_worker.read_budget_owner budget)
        ~generation:"g" ~from_exclusive:after ~through ~windows:[ window ] ~next:None
    in
    read, batch
  in
  let registration = 71L in
  let read, batch = delivery registration ~after:None ~through:"w1" in
  let retry, _ = delivery registration ~after:None ~through:"w1" in
  let foreign_read, foreign = delivery 72L ~after:None ~through:"w1" in
  let later, second = delivery registration ~after:(Some "w1") ~through:"w2" in
  let first_ack = { registration; generation = "g"; through = "w1" } in
  let next_ack = { first_ack with through = "w2" } in
  let run events = ignore (List.fold_left checked initial events) in
  run
    [ Claim registration; Claim 72L; Pull { registration; read }
    ; Remember { registration; read; batch = foreign }
    ; Remember { registration; read = foreign_read; batch = foreign }
    ; Remember { registration; read; batch }
    ; Pull { registration; read = retry }; Pull { registration; read = later }
    ; Check_ack first_ack; Retain_window 20; Retain_window 30
    ; Release_windows { count = 1; encoded_bytes = 20 }; Acknowledged first_ack
    ; Remember { registration; read = later; batch = second }; Acknowledged first_ack
    ; Pull { registration; read = later }; Check_ack next_ack
    ; Retire registration; Check_ack first_ack; Check_ack next_ack
    ; Claim 70L; Claim registration; Claim 72L
    ; Release_windows { count = 1; encoded_bytes = 30 }
    ];
  let capacity = Worker_pure_data.maximum_response_bytes in
  run
    [ Claim registration; Remember { registration; read; batch }
    ; Retain_window capacity; Retain_window 1; Check_ack first_ack
    ; Remember { registration; read; batch }; Acknowledged first_ack
    ; Invalidate; Check_ack first_ack; Release_windows { count = 1; encoded_bytes = 0 }
    ];
  run (List.init 257 (fun _ -> Retain_window 1));
  let traces = QCheck.(list_size (Gen.return 100) int) in
  let property choices =
    ignore
      (List.fold_left
         (fun state choice ->
           let random = Random.State.make [| choice |] in
           let event = QCheck.Gen.generate1 ~rand:random (C.arb_input_event state).gen in
           checked state event)
         initial choices);
    true
  in
  QCheck.Test.check_exn ~rand:(Random.State.make [| 0xc4a6e |])
    (QCheck.Test.make ~count:200 ~name:"changefeed ownership and retained ACK evidence" traces property)
;;

let test_unallocated_observation_fence () =
  let module O = Core.Observation_registry in
  let _, scope = worker_open_graph () in
  let owner : Logseq_sync_pure_reducer.Core.timeline_scope =
    { startup =
        { account_generation = scope.account.account_generation
        ; presentation_generation = 0
        }
    ; graph_id = scope.graph_id
    ; graph_generation = scope.graph_generation
    }
  in
  let id = uuid "10000000-0000-4000-8000-000000007003" in
  let closed, result = O.release_unallocated O.empty ~registration:71L ~id ~owner in
  Alcotest.(check bool)
    "unallocated ID receives an actual local fence"
    true
    (result = O.Unknown);
  Alcotest.(check bool)
    "no invented full graph owner"
    true
    (O.scope closed ~registration:71L ~id = None);
  let focused =
    { owner with startup = { owner.startup with presentation_generation = 99 } }
  in
  let _, result = O.release_unallocated closed ~registration:71L ~id ~owner:focused in
  Alcotest.(check bool)
    "focus does not change ID cleanup ownership"
    true
    (result = O.Already_released);
  List.iter
    (fun scope ->
       let _, result =
         O.reserve
           closed
           ~registration:71L
           ~id
           ~scope
           ~read:(observation_read scope 71L Read.Graph_info 16384)
       in
       Alcotest.(check bool)
         "canceled ID never allocates in old or new generation"
         true
         (result = O.Retired || result = O.Mismatch))
    [ scope; { scope with graph_generation = scope.graph_generation + 1 } ];
  let live, _ =
    O.reserve
      O.empty
      ~registration:71L
      ~id
      ~scope
      ~read:(observation_read scope 71L Read.Graph_info 16384)
  in
  let unchanged, result = O.release_unallocated live ~registration:71L ~id ~owner in
  Alcotest.(check bool)
    "unallocated cleanup cannot erase a physical registration"
    true
    (result = O.Wrong_owner && O.current unchanged ~registration:71L ~id ~epoch:0L)
;;
let test_observation_registry_capacity () =
  let module O = Core.Observation_registry in
  let _, scope = worker_open_graph () in
  let id n = uuid (Printf.sprintf "10000000-0000-4000-8000-%012d" (10000 + n)) in
  let reserve state n =
    O.reserve
      state
      ~registration:71L
      ~id:(id n)
      ~scope
      ~read:(observation_read scope 71L Read.Graph_info 16384)
  in
  let state = ref O.empty in
  for n = 1 to 256 do
    let next, result = reserve !state n in
    if result <> O.Start then Alcotest.fail "active observation capacity shrank";
    state := next
  done;
  let _, result = reserve !state 257 in
  Alcotest.(check bool) "active capacity is bounded" true (result = O.Full);
  let closing, _ = O.release !state ~registration:71L ~id:(id 1) ~scope in
  let _, result = reserve closing 257 in
  Alcotest.(check bool)
    "unacknowledged physical cleanup retains capacity"
    true
    (result = O.Full);
  let settled = O.released closing ~registration:71L ~id:(id 1) ~scope in
  let _, result = reserve settled 257 in
  Alcotest.(check bool) "physical ACK permits a fresh ID" true (result = O.Start);
  state := O.empty;
  for n = 1 to 8192 do
    let next, result = O.release !state ~registration:71L ~id:(id n) ~scope in
    if result <> O.Unknown then Alcotest.fail "cancel tombstone capacity shrank";
    state := next
  done;
  Alcotest.(check int) "retired metadata has a fixed bound" 8192 (O.retained !state);
  let _, result = reserve !state 8193 in
  Alcotest.(check bool)
    "overflow cannot silently drop cancellation fences"
    true
    (result = O.Full);
  let _, result = O.release !state ~registration:71L ~id:(id 8193) ~scope in
  Alcotest.(check bool)
    "unknown cleanup cannot invent ACK on overflow"
    true
    (result = O.Release_full)
;;
let test_orphan_cleanup_retains_failed_release () =
  let module O = Core.Orphan_cleanup in
  let module Test = O.Test in
  let empty = Result.get_ok (Test.initial ()) in
  let check_transition location state event =
    if not (Test.precond state event) then
      Alcotest.failf "%s: inadmissible %s on %s" location (Test.show_input_event event) (Test.show state);
    let transition = Test.step state event in
    if not (Test.postcond state event transition) then
      Alcotest.failf "%s: invalid %s on %s" location (Test.show_input_event event) (Test.show state);
    transition
  in
  let step = check_transition "fixture" in
  let request_release state =
    let transition = step state O.Request_release in
    match transition.effects with
    | [ O.Release work ] -> transition.next, work
    | _ -> Alcotest.fail "expected one physical release instruction"
  in
  let complete state (work : O.release) result =
    (step state (Release_completed (work.resource, work.attempt, result))).next
  in
  let _, scope = worker_open_graph () in
  let track () =
    let account =
      { scope.account with managed_sync_origin = Uri.of_string "https://example.test?q=a" }
    in
    O.Track { scope = { scope with account }; handle = "actual-retained-lease" }
  in
  let queued = step empty (track ()) in
  let duplicate = (step queued.next (track ())).next in
  Alcotest.(check int) "reparsed origin tracks one obligation" 1 (O.count duplicate);
  let resource : O.resource = { scope; handle = "actual-retained-lease" } in
  let other : O.resource =
    { resource with scope = { scope with graph_generation = scope.graph_generation + 1 } }
  in
  let tracked = (step empty (Track resource)).next in
  Alcotest.(check bool) "first release gates acquisition" false (O.acquisition_open tracked);
  let running, first = request_release tracked in
  let _, replay = request_release tracked in
  Alcotest.(check bool) "repeating a pure request preserves its instruction" true (first = replay);
  Alcotest.(check bool) "first release preserves its owner and reports once" true
    (first.resource = resource && first.report_failure);
  Alcotest.(check (float 0.0001)) "first release is immediate" 0. first.retry_delay;
  let duplicate = (step running (Track resource)).next in
  Alcotest.(check int) "duplicate live obligation is retained once" 1 (O.count duplicate);
  let queued = (step duplicate (Track other)).next in
  let failed = complete queued first (Error "physical release failed") in
  Alcotest.(check int) "failure retains both physical owners" 2 (O.count failed);
  Alcotest.(check bool) "failed cleanup gates acquisition" false (O.acquisition_open failed);
  let other_running, other_work = request_release failed in
  Alcotest.(check bool) "queued owner from a different graph generation precedes retry" true
    (other_work.resource = other);
  let other_settled = complete other_running other_work (Ok ()) in
  let retrying, retry = request_release other_settled in
  Alcotest.(check bool) "retry uses a fresh token without repeating diagnostics" true
    (retry.resource = resource && retry.attempt <> first.attempt && not retry.report_failure);
  Alcotest.(check (float 0.0001)) "first retry waits 50ms" 0.05 retry.retry_delay;
  let stale = complete retrying first (Ok ()) in
  Alcotest.(check int) "old ACK cannot settle new attempt" 1 (O.count stale);
  let capped, final_retry =
    List.fold_left
      (fun (state, work) delay ->
        let state, retry = request_release (complete state work (Error "physical release failed")) in
        Alcotest.(check (float 0.0001)) "retry backoff caps at one second" delay retry.retry_delay;
        state, retry)
      (stale, retry)
      [ 0.1; 0.2; 0.4; 0.8; 1.; 1. ]
  in
  let settled = complete capped final_retry (Ok ()) in
  Alcotest.(check bool) "current successful ACK permits acquisition" true (O.acquisition_open settled);
  Alcotest.(check int) "duplicate completion is inert" 0 (O.count (complete settled final_retry (Ok ())));
  Alcotest.(check int) "pure transitions preserve prior state" 1 (O.count tracked);

  for seed = 0 to 99 do
    let rand = Random.State.make [| 0xC1EA; seed |] in
    let rec run state turn =
      if turn < 80 then (
        let event = QCheck.Gen.generate1 ~rand (Test.arb_input_event state).gen in
        let location = Printf.sprintf "seed %d turn %d" seed turn in
        let transition = check_transition location state event in
        run transition.next (turn + 1))
    in
    run empty 0
  done
;;

module Demand_test = Core.Demand_registry.Test

let step_demand state event =
  if not (Demand_test.precond state event) then
    Alcotest.failf "Invalid demand input %s in %s"
      (Demand_test.show_input_event event) (Demand_test.show state);
  let transition = Demand_test.step state event in
  if not (Demand_test.postcond state event transition) then
    Alcotest.failf "Demand postcondition failed for %s in %s, next %s"
      (Demand_test.show_input_event event) (Demand_test.show state) (Demand_test.show transition.next);
  transition
;;

let test_demand_registry_retirement_requires_physical_settlement () =
  let module R=Core.Demand_registry in
  let _,scope=worker_open_graph() in
  let owner:R.owner={registration=90L;scope;consumer="typed-synthetic-round"} in
  let initial = Result.get_ok (Demand_test.initial ()) in
  let oversized=Logseq_db_types.Asset_descriptor.create ~uuid:scope.graph_id
    ~source:(External(String.make(Worker_pure_data.maximum_response_bytes+1)'x'))
    ~current_checksum:None ~size:None ~dimensions:None |> Result.get_ok in
  let invalid = step_demand initial (Reserve (owner, (Foreground, [oversized]))) in
  Alcotest.(check bool) "unbounded descriptor rejected before registry allocation" true
    (invalid.effects = [R.Reservation Invalid] && invalid.next = initial);
  let reserve = R.Reserve (owner, (Foreground, [])) in
  let reserved = step_demand initial reserve in
  Alcotest.(check bool) "first demand allocation admitted" true (reserved.effects = [R.Reservation Start]);
  let refocused =
    { owner with scope = { scope with account = { scope.account with presentation_generation = 99 } } }
  in
  let retired = step_demand reserved.next (Retire refocused) in
  Alcotest.(check bool) "retirement requests cleanup of the original owner" true
    (retired.effects = [R.Retirement (Release owner)]);
  Alcotest.(check int) "retirement is not a physical ACK" 1 (Rrbvec.length (R.pending retired.next ~registration:90L));
  Alcotest.(check bool) "retired round cannot reallocate" true
    ((step_demand retired.next reserve).effects = [R.Reservation Retired]);
  let wrong={owner with scope={scope with graph_generation=scope.graph_generation+1}} in
  let rejected = step_demand retired.next (Retire wrong) in
  Alcotest.(check bool) "cleanup cannot borrow a reopened owner" true
    (rejected.effects = [R.Retirement Mismatch] && rejected.next = retired.next);
  let wrong_ack = step_demand retired.next (Physical_settled wrong) in
  Alcotest.(check int) "wrong owner ACK retains original cleanup" 1
    (Rrbvec.length (R.pending wrong_ack.next ~registration:90L));
  let completed = step_demand retired.next (Physical_settled owner) in
  Alcotest.(check int) "actual exact settlement clears resource obligation" 0
    (Rrbvec.length (R.pending completed.next ~registration:90L));
  Alcotest.(check bool) "settlement retains tombstone" true
    ((step_demand completed.next reserve).effects = [R.Reservation Retired]);
  let unknown={owner with consumer="not-allocated-round"} in
  let cancelled = step_demand initial (Retire unknown) in
  Alcotest.(check bool) "cancel before allocation has a distinct proof" true
    (cancelled.effects = [R.Retirement Unknown]);
  Alcotest.(check bool) "late allocation cannot follow no-allocation cleanup" true
    ((step_demand cancelled.next (Reserve (unknown, (Foreground, [])))).effects = [R.Reservation Retired])
;;

let test_resource_registry_finalization () =
  let module O=Core.Observation_registry in let module D=Core.Demand_registry in
  let _,scope=worker_open_graph() in
  let timeline:Logseq_sync_pure_reducer.Core.timeline_scope={
    startup={account_generation=scope.account.account_generation;presentation_generation=scope.account.presentation_generation};
    graph_id=scope.graph_id;graph_generation=scope.graph_generation} in
  let observation=ref O.empty and demand=ref (Result.get_ok (Demand_test.initial ())) in
  for n=1 to 8200 do
    let id=uuid(Printf.sprintf "10000000-0000-4000-a000-%012d" n) in
    let owner:D.owner={registration=92L;scope;consumer=Printf.sprintf "actual-round-%d" n} in
    let next,decision=O.reserve !observation ~registration:92L ~id ~scope ~read:(observation_read scope 92L Read.Graph_info 16384) in
    Alcotest.(check bool) "ordinary Detail never consumes a lifetime quota" true(decision=O.Start);
    observation:=next;
    let reserved = step_demand !demand (Reserve (owner, (Foreground, []))) in
    Alcotest.(check bool) "ordinary media never consumes a lifetime quota" true (reserved.effects = [D.Reservation Start]);
    demand := reserved.next;
    let creator ()=observation:=O.creator_finished !observation ~registration:92L ~id;
      demand := (step_demand !demand (Creator_finished { registration = 92L; consumer = owner.consumer })).next in
    let release ()=let next,_=O.release !observation ~registration:92L ~id ~scope in observation:=next;
      demand := (step_demand !demand (Retire owner)).next in
    let physical ()=observation:=O.released !observation ~registration:92L ~id ~scope;
      demand := (step_demand !demand (Physical_settled owner)).next in
    (match n mod 3 with
     |0->creator();release();physical()
     |1->release();creator();physical()
     |_->release();physical();creator());
    release();physical();
    let next,result=O.finalize !observation ~registration:92L ~id ~owner:timeline in
    Alcotest.(check bool) "observation finalization joins both facts" true(result=Ok());observation:=next;
    let finalized = step_demand !demand (Finalize owner) in
    Alcotest.(check bool) "demand finalization joins both facts" true (finalized.effects = [D.Finalized (Ok ())]);
    demand := finalized.next;
    Alcotest.(check int) "all old observation metadata retired" 0(O.retained !observation);
    let repeated,result=O.finalize !observation ~registration:92L ~id ~owner:timeline in
    Alcotest.(check bool) "finalization retry never allocates" true(result=Ok() && O.retained repeated=0);
    let repeated = step_demand !demand (Finalize owner) in
    Alcotest.(check bool) "demand finalization retry is a no-op" true
      (repeated.effects = [D.Finalized (Ok ())] && repeated.next = !demand)
  done;
  List.iter(fun creator_first->
    let id=uuid "10000000-0000-4000-a000-000000009999" in
    let obs=ref O.empty in
    if creator_first then obs:=O.creator_finished !obs ~registration:92L ~id;
    let next,_=O.release_unallocated !obs ~registration:92L ~id ~owner:timeline in obs:=next;
    if not creator_first then (
      let _,decision=O.reserve !obs ~registration:92L ~id ~scope ~read:(observation_read scope 92L Read.Graph_info 16384) in
      Alcotest.(check bool) "release overtaking a queued creator fences its allocation" true(decision=O.Retired);
      obs:=O.creator_finished !obs ~registration:92L ~id);
    let next,result=O.finalize !obs ~registration:92L ~id ~owner:timeline in
    Alcotest.(check bool) "cancelled unallocated creator leaves no permanent record" true(result=Ok() && O.retained next=0))
    [false;true]
;;

let test_demand_registry_properties () =
  let initial = Result.get_ok (Demand_test.initial ()) in
  let trace random =
    let rec loop state remaining events =
      if remaining = 0 then List.rev events
      else
        let event = QCheck.Gen.generate1 ~rand:random (Demand_test.arb_input_event state).gen in
        let transition = Demand_test.step state event in
        loop transition.next (remaining - 1) (event :: events)
    in
    loop initial 86 []
  in
  let traces =
    QCheck.make ~print:(QCheck.Print.list Demand_test.show_input_event) ~shrink:QCheck.Shrink.list_spine trace
  in
  let check events =
    ignore (List.fold_left (fun state event -> (step_demand state event).next) initial events : Demand_test.t);
    true
  in
  QCheck.Test.check_exn ~rand:(Random.State.make [| 0xD3AD |])
    (QCheck.Test.make ~count:100 ~name:"demand registry contract" traces check)
;;

let test_writer_fence_physical_completion () =
  let module F = Core.Writer_fence in
  let step state event =
    let transition = F.Test.step state event in
    if not (F.Test.precond state event && F.Test.postcond state event transition) then
      Alcotest.failf "%s: %s" (F.Test.show state) (F.Test.show_input_event event);
    transition
  in
  let admit state admission scope =
    match step state (F.Admit (admission, scope)) with
    | { next; effects = [ F.Admission_result outcome ] } -> next, outcome
    | _ -> Alcotest.fail "expected one admission result"
  in
  let freeze state scope =
    match step state (F.Freeze scope) with
    | { next; effects = [ F.Freeze_result (Ok fence) ] } -> next, fence
    | _ -> Alcotest.fail "expected one successful freeze result"
  in
  let finish state operation = (step state (F.Finish operation)).next in
  let _, scope = worker_open_graph () in
  let focus =
    { scope with
      account = { scope.account with presentation_generation = 99; lifecycle_generation = 99L }
    }
  in
  let reopened = { scope with graph_generation = scope.graph_generation + 1 } in
  let initial = Result.get_ok (F.Test.initial ()) in
  let state, first = admit initial F.Data scope in
  let first = Result.get_ok first in
  let state, second = admit state F.Data scope in
  let second = Result.get_ok second in
  let frozen, fence = freeze state scope in
  let _, foreign_fence = freeze state focus in
  let frozen, cleanup = admit frozen F.Cleanup scope in
  let cleanup = Result.get_ok cleanup in
  Alcotest.(check bool) "freeze cannot assert physical completion" false (F.drained frozen fence);
  let unchanged, denied = admit frozen F.Data focus in
  Alcotest.(check bool) "focus/lifecycle change cannot bypass closed incarnation" true
    (denied = Error F.Fenced && unchanged = frozen);
  let elsewhere, accepted = admit frozen F.Data reopened in
  Alcotest.(check bool) "new graph incarnation is independent" true (Result.is_ok accepted);
  let _, foreign = admit initial F.Data focus in
  let foreign = Result.get_ok foreign in
  Alcotest.(check bool) "completion requires the exact token, even for an alias of its scope" true
    (F.operation_id foreign = F.operation_id first && finish elsewhere foreign = elsewhere);
  let partial = finish elsewhere first in
  Alcotest.(check bool) "one completion does not settle another writer" false (F.drained partial fence);
  Alcotest.(check bool) "duplicate completion is inert" true (finish partial first = partial);
  let drained = finish (finish partial second) cleanup in
  Alcotest.(check bool) "only writers of the frozen incarnation must finish" true (F.drained drained fence);
  Alcotest.(check bool) "drain requires the exact fence token" false (F.drained drained foreign_fence);
  Alcotest.(check bool) "previous immutable state still pending" false (F.drained frozen fence);
  let _, same = freeze drained focus in
  Alcotest.(check bool) "repeat fence keeps exact physical obligation" true (same = fence)
;;

let test_writer_fence_properties () =
  let module Test = Core.Writer_fence.Test in
  let initial = Result.get_ok (Test.initial ()) in
  let generate random =
    let rec loop left state events =
      if left = 0 then List.rev events
      else
        let event = (Test.arb_input_event state).gen random in
        loop (left - 1) (Test.step state event).next (event :: events)
    in
    loop 90 initial []
  in
  let rec check state = function
    | [] -> true
    | event :: rest ->
      Test.precond state event
      && (let transition = Test.step state event in
          Test.postcond state event transition && check transition.next rest)
  in
  let traces =
    QCheck.make ~print:(QCheck.Print.list Test.show_input_event)
      ~shrink:QCheck.Shrink.list_spine generate
  in
  let property = QCheck.Test.make ~count:100 ~name:"writer fence traces" traces (check initial) in
  QCheck.Test.check_exn ~rand:(Random.State.make [| 0xF3AC |]) property
;;

let test_host_gate_keeps_other_graph_live () =
  let opened,first,second=resident_worker_fixture() in
  let id=uuid "10000000-0000-4000-8000-000000079001" in
  let owner=Option.get(Core.coordination_state opened).sync.account in
  let fence:Sync.host_fence={id;owner;target=One_graph first.graph_id;captured_scopes=Rrbvec.singleton first;previous=None} in
  let closed=Core.step opened(Sync_event(Sync.Host_fence_started fence)) in
  Alcotest.(check bool) "host gate withdraws only target execution" true
    (List.for_all(fun(scope:Sync.graph_scope)->scope.graph_id<>first.graph_id)(Core.graph_scopes closed.next)
     && List.exists(fun(scope:Sync.graph_scope)->scope.graph_id=second)(Core.graph_scopes closed.next));
  let blocked=Core.step closed.next(Sync_event(Sync.Graph_selected first.graph_id)) in
  Alcotest.(check bool) "target cannot reopen during physical settlement" true
    (not(List.exists(fun(scope:Sync.graph_scope)->scope.graph_id=first.graph_id)(Core.graph_scopes blocked.next)));
  let configured=Core.step blocked.next(Sync_event(Sync.Resident_graphs_changed[first.graph_id;second])) in
  Alcotest.(check bool) "configuration cannot bypass target gate" true
    (not(List.exists(fun(scope:Sync.graph_scope)->scope.graph_id=first.graph_id)(Core.graph_scopes configured.next)));
  let wrong=Core.step configured.next(Sync_event(Sync.Host_fence_released(uuid "10000000-0000-4000-8000-000000079099"))) in
  Alcotest.(check bool) "foreign release cannot open target" true(Core.host_fence_blocks wrong.next first.graph_id);
  let released=Core.step wrong.next(Sync_event(Sync.Host_fence_released id)) in
  let reopened=Core.step released.next(Sync_event(Sync.Resident_graphs_changed[first.graph_id;second])) in
  Alcotest.(check bool) "fresh execution only after exact fence release" true
    (List.exists(fun(scope:Sync.graph_scope)->scope.graph_id=first.graph_id && scope.graph_generation>first.graph_generation)
      (Core.graph_scopes reopened.next))
;;

let test_revoked_account_keeps_hidden_cleanup_owner () =
  let opened,_,second=resident_worker_fixture() in
  let hidden=List.find(fun(scope:Sync.graph_scope)->scope.graph_id=second)(Core.graph_scopes opened) in
  let revoked=Core.step opened(Sync_event(Sync.Account_authenticated{user_id=None})) in
  let release scope operation=Core.step revoked.next(Sync_event(Sync.Asset_requested
    {scope;operation;action=Release_asset_file "original-hidden-preview"})) in
  let released=release hidden "revoked-hidden-release" in
  Alcotest.(check bool) "old hidden owner retains cleanup-only IO authority after auth revocation" true
    (List.exists(function Core.Run_sync(Sync.Asset_cleanup_io ticket) when (Sync.asset_cleanup_request ticket).action=Sync.Release_asset_file "original-hidden-preview" ->
      let context = (Sync.asset_cleanup_request ticket).context in
      context.scope=hidden|_->false)released.effects);
  let forged=release {hidden with graph_generation=hidden.graph_generation+100} "foreign-hidden-release" in
  Alcotest.(check bool) "revocation never creates implicit authority for an unknown execution" false
    (List.exists(function Core.Run_sync(Sync.Asset_io _ | Sync.Asset_cleanup_io _)->true|_->false)forged.effects);
  let acquire=Core.step revoked.next(Sync_event(Sync.Asset_requested
    {scope=hidden;operation="revoked-hidden-acquire";action=Retain_asset_file "original-hidden-preview"})) in
  Alcotest.(check bool) "retaining cleanup ownership does not restore old data/acquisition authority" false
    (List.exists(function Core.Run_sync(Sync.Asset_io _)->true|_->false)acquire.effects)
;;

let test_host_asset_settlement_survives_websocket_retirement () =
  let step core event = Core.step core (Core.Sync_event event) in
  List.iter (fun (keep_other, captured_only) ->
    let ready, scope = worker_open_graph_transition () in
    let socket = List.find_map (function
      | Core.Run_sync (Sync.Start_websocket request) -> Some request.scope
      | _ -> None) ready.effects |> Option.get in
    let core, expected_residents =
      if keep_other then
        let core, _, other = resident_worker_fixture () in
        core, [other]
      else ready.next, [] in
    let opened = step core (Sync.Websocket_opened socket) in
    let owner = (Core.coordination_state opened.next).sync.account |> Option.get in
    let captured =
      if captured_only then { scope with graph_generation = scope.graph_generation + 100 }
      else scope in
    let fence : Sync.host_fence =
      { id = uuid "10000000-0000-4000-8000-000000079005"; owner
      ; target = Sync.One_graph scope.graph_id
      ; captured_scopes = Rrbvec.of_list [scope; captured]; previous = None } in
    let closed = step opened.next (Sync.Host_fence_started fence) in
    Alcotest.(check bool) "fence closes the actual socket" true
      (List.exists (function Core.Run_sync (Sync.Close_websocket owner) -> owner = socket
        | _ -> false) closed.effects);
    let request : Sync.asset_request =
      { scope = captured; operation = "host-asset-wait"; action = Sync.Await_asset_operations } in
    let pending = step closed.next (Sync.Asset_requested request) in
    let completion = List.find_map (function
      | Core.Run_sync (Sync.Asset_cleanup_io ticket) ->
        (match Sync.asset_cleanup_io ticket with
         | Sync.Await_operations ->
           Some (Sync.Asset_cleanup_completion (ticket, Ok Sync.Operations_awaited))
         | _ -> None)
      | _ -> None) pending.effects |> Option.get in
    let retired = step pending.next (Sync.Websocket_retired socket) in
    let completed = step retired.next (Sync.Runner_completed completion) in
    let outcomes = List.filter_map (function Core.Deliver_asset_result output -> Some output
      | _ -> None) in
    Alcotest.(check bool) "completion preserves residency and the fence" true
      ((Core.view completed.next).sync.snapshot.resident_graphs = expected_residents
       && (Core.view completed.next).sync.snapshot.selected_graph = List.nth_opt expected_residents 0
       && Core.host_fence_blocks completed.next scope.graph_id);
    Alcotest.(check bool) "matching completion reaches the host settlement waiter once" true
      (outcomes completed.effects = [{request; result = Ok Sync.Asset_unit}]);
    let duplicate = step completed.next (Sync.Runner_completed completion) in
    Alcotest.(check int) "duplicate completion produces no second result" 0
      (List.length (outcomes duplicate.effects)))
    [ (false, false); (true, false); (true, true) ]
;;

let test_host_deletion_private_resource_owner () =
  let opened,first,_=resident_worker_fixture() in
  let owner=Option.get(Core.coordination_state opened).sync.account in
  let id=uuid "10000000-0000-4000-8000-000000079003" in
  let fenced=Core.step opened(Sync_event(Sync.Host_fence_started{id;owner;target=One_graph first.graph_id;captured_scopes=Rrbvec.singleton first;previous=None})) in
  let deleting=Core.step fenced.next(Sync_event(Sync.Local_cache_deletion_requested first.graph_id)) in
  let request=List.find_map(function
    |Core.Run_worker(Core.Request(_,Core.Handle_sync_worker_effect(Sync.Delete_mirror request)))->Some request|_->None)deleting.effects
    |> Option.get in
  let scope:Sync.graph_scope={account=request.account;graph_id=request.graph_id;graph_generation=0} in
  let retirement=Sync.retirement_id_of_string "10000000-0000-4000-8000-000000079004" |> Result.get_ok in
  let started=Core.step deleting.next(Sync_event(Sync.Asset_requested
    {scope;operation="host-private-delete";action=Prepare_graph_asset_deletion retirement})) in
  let ticket=List.find_map(function
    |Core.Run_sync(Sync.Asset_io(ticket,{context;action=Prepare_graph_asset_deletion actual;_}))
      when context.scope=scope && actual=retirement->Some ticket|_->None)started.effects in
  Alcotest.(check bool) "private deletion resource request reaches its actual owner" true(Option.is_some ticket);
  let deletion=Sync.asset_deletion_reference ~scope ~retirement in
  let completed=Core.step started.next(Sync_event(Sync.Runner_completed(Sync.Asset_completion
    (Option.get ticket,Ok(Sync.Asset_deletion_prepared deletion))))) in
  Alcotest.(check bool) "private deletion result reaches original Worker waiter" true
    (List.exists(function Core.Deliver_asset_result output->output.request.operation="host-private-delete"
      && output.result=Ok(Sync.Asset_deletion_prepared deletion)|_->false)completed.effects)
;;

let test_account_host_gate_blocks_new_catalog_producer () =
  let opened,_,_=resident_worker_fixture() in
  let owner=Option.get(Core.coordination_state opened).sync.account in
  let id=uuid "10000000-0000-4000-8000-000000079002" in
  let closed=Core.step opened(Sync_event(Sync.Host_fence_started{id;owner;target=All_graphs;captured_scopes=Rrbvec.of_list(Core.graph_scopes opened);previous=None})) in
  let startup=(Core.view closed.next).sync.snapshot.startup in
  let refresh=Core.step closed.next(Sync_event(Sync.Catalog_refresh_requested
    {account_generation=startup.account_generation;presentation_generation=startup.presentation_generation})) in
  Alcotest.(check bool) "account handoff cannot start another catalog producer" false
    (List.exists(function Core.Run_sync(Sync.Request(_,Sync.Fetch_catalog _))->true|_->false)refresh.effects)
;;

let test_host_handoff_single_use_and_reopen () =
  let module H=Core.Host_handoff in
  let step=H.Test.step in
  let prepare state facts request =
    let {H.next; effects}=step state (H.Prepare_requested (facts,request)) in
    match effects with [H.Admission decision]->next,decision |_->assert false in
  let settle state facts attempt copy_generation =
    step state (H.Preparation_finished (facts,attempt,copy_generation)) in
  let observe state facts=(step state (H.Facts_observed facts)).next in
  let consume state facts receipt =
    let {H.next; effects}=step state (H.Consume_requested (facts,receipt)) in
    match effects with [H.Consumption result]->next,result |_->assert false in
  let complete state receipt=(step state (H.Action_completed receipt)).next in
  let _,scope=worker_open_graph() in
  let facts:H.facts={authenticated=true;version=1L;registration=Some 91L;account=Some scope.account;
    scopes=Rrbvec.singleton scope;catalog=Rrbvec.singleton scope.graph_id} in
  let request:H.request={version=1L;id=uuid "10000000-0000-4000-8000-000000080001";registration=91L;
    owner=scope.account;change=H.Close_graph scope.graph_id;expected=Rrbvec.singleton scope;captured=Rrbvec.singleton scope} in
  let initial=H.Test.initial (uuid "10000000-0000-4000-8000-000000080000") |> Result.get_ok in
  let _,stale=prepare initial {facts with version=2L;scopes=Rrbvec.empty} request in
  Alcotest.(check bool) "delayed prepare cannot cross a changed authoritative baseline" true(stale=H.Refused H.Baseline_changed);
  let pending,outcome=prepare initial facts request in
  let attempt=match outcome with H.Start attempt->attempt|_->Alcotest.fail "host prepare refused valid frame" in
  Alcotest.(check bool) "prepare cannot manufacture Ready" true(H.phase pending request.id=Some H.Preparing);
  let {H.next=ready; effects} = settle pending facts attempt None in
  let receipt=match effects with [H.Settlement (Ok receipt)]->receipt|_->Alcotest.fail "actual settlement did not create receipt" in
  let focus={facts with account=Some{scope.account with presentation_generation=99}} in
  let consumed,result=consume ready focus receipt in
  Alcotest.(check bool) "focus alone does not invalidate execution permission" true(result=Ok request.change);
  Alcotest.(check bool) "late failed preparation cannot erase actual consumption" true
    (H.phase (step consumed (H.Preparation_failed (facts,attempt))).next request.id=Some(H.Consumed receipt));
  Alcotest.(check bool) "same receipt cannot consume twice" true(Result.is_error(snd(consume consumed facts receipt)));
  List.iter(fun change->
    let account_request={request with change} in
    let preparing,decision=prepare initial facts account_request in
    let attempt=match decision with H.Start value->value|_->assert false in
    let safe=(settle preparing facts attempt None).next in
    let receipt=match H.phase safe request.id with Some(H.Safe receipt)->receipt|_->assert false in
    Alcotest.(check bool) "issued but unused original permission is absent" true(H.consumed safe receipt=Ok false);
    let consumed,_=consume safe facts receipt in
    Alcotest.(check bool) "same owner confirms actual consumption" true(H.consumed consumed receipt=Ok true);
    Alcotest.(check bool) "actual owner completion retains original consumption evidence" true(H.consumed(complete consumed receipt)receipt=Ok true);
    Alcotest.(check bool) "late failure cannot turn consumed readback into false" true
      (H.consumed (step consumed (H.Preparation_failed (facts,attempt))).next receipt=Ok true);
    Alcotest.(check bool) "readback does not mutate prior safe state" true(H.consumed safe receipt=Ok false);
    let failed=(step safe (H.Preparation_failed (facts,attempt))).next in
    Alcotest.(check bool) "known original never consumed can be confirmed false" true(H.consumed failed receipt=Ok false);
    let released=(step safe (H.Registration_released request.registration)).next in
    Alcotest.(check bool) "retired or missing capability is not evidence of absence" true(Result.is_error(H.consumed released receipt));
    Alcotest.(check bool) "foreign lifetime cannot confirm consumption" true
      (Result.is_error(H.consumed (H.Test.initial (uuid "10000000-0000-4000-8000-000000080099") |> Result.get_ok) receipt)))
    [H.Replace_account;H.Stop_connection];
  let next_request={request with id=uuid "10000000-0000-4000-8000-000000080003"} in
  Alcotest.(check bool) "consumption keeps physical action exclusive until completed" true
    (snd(prepare consumed facts next_request)=H.Refused H.Busy);
  let completed=complete consumed receipt in
  let retry,decision=prepare completed facts next_request in
  let next_attempt=match decision with H.Start attempt->attempt |_->Alcotest.fail "physical completion did not admit a new round" in
  let retry_ready=(settle retry facts next_attempt None).next in
  Alcotest.(check bool) "old settlement cannot acknowledge a newer safe round" true
    ((settle retry_ready facts attempt None).effects=[]);
  Alcotest.(check bool) "old completion cannot request another fence release" true
    ((step retry_ready (H.Action_completed receipt)).effects=[]);
  let reopened={facts with scopes=Rrbvec.singleton{scope with graph_generation=scope.graph_generation+1}} in
  let successor={next_request with expected=reopened.scopes;captured=reopened.scopes} in
  let event=H.Prepare_requested(reopened,successor) in
  let replacement=step ready event in
  Alcotest.(check bool) "a reopened graph can replace a settled safe round" true
    (match replacement.effects with [H.Admission(H.Start _)]->true |_->false);
  Alcotest.(check bool) "same-turn invalidation satisfies the handoff contract" true
    (H.Test.postcond ready event replacement);
  let invalid=observe ready reopened in
  let closed_again=observe invalid {facts with scopes=Rrbvec.empty} in
  Alcotest.(check bool) "reopen then close cannot revive safe receipt" true(Result.is_error(snd(consume closed_again facts receipt)));
  Alcotest.(check bool) "late physical result cannot revive invalid frame" true
    (H.phase (settle closed_again facts attempt None).next request.id=H.phase closed_again request.id);
  let failed_while_running=observe pending reopened in
  Alcotest.(check bool) "invalidated preparation still owns its actual in-flight settlement" true
    (snd(prepare failed_while_running facts next_request)=H.Refused H.Busy);
  let failed_but_finished=(settle failed_while_running facts attempt None).next in
  Alcotest.(check bool) "actual end permits a retry without reviving old receipt" true
    (match snd(prepare failed_but_finished facts next_request)with H.Start _->true|_->false);
  let foreign=H.Test.initial (uuid "10000000-0000-4000-8000-000000080099") |> Result.get_ok in
  Alcotest.(check bool) "foreign Worker lifetime cannot consume receipt" true(Result.is_error(snd(consume foreign facts receipt)));
  let remove={request with id=uuid "10000000-0000-4000-8000-000000080002";change=H.Remove_graph(scope.graph_id,H.Force)} in
  let pending,outcome=prepare initial facts remove in
  let attempt=match outcome with H.Start attempt->attempt|_->assert false in
  let invalid=(settle pending facts attempt None).next in
  Alcotest.(check bool) "remove needs actual exclusive local-copy witness" true
    (match H.phase invalid remove.id with Some(H.Failed _)->true|_->false);
  let generation=Logseq_overlay_db.Types.Mirror_generation.of_string "mirror-generation:v1:pure-held-copy" |> Result.get_ok in
  let safe=(settle pending facts attempt (Some generation)).next in
  let receipt=match H.phase safe remove.id with Some(H.Safe value)->value|_->assert false in
  let consumed,_=consume safe facts receipt in
  let {H.next=released; effects}=step consumed (H.Registration_released request.registration) in
  Alcotest.(check bool) "checked unregister can retire consumed removal cleanup" true
    (match effects with [H.Release_fence id]->id=remove.id |_->false);
  Alcotest.(check bool) "released consumed removal is never an action retry" true(Result.is_error(snd(consume released facts receipt)))
;;

let test_host_handoff_properties () =
  let module H=Core.Host_handoff in
  let module T=H.Test in
  let initial=T.initial (uuid "10000000-0000-4000-8000-000000081000") |> Result.get_ok in
  for seed=0 to 99 do
    let random=Random.State.make [|0x4A6D; seed|] in
    let state=ref initial in
    for turn=0 to 99 do
      let before= !state in
      let before_view=H.current before in
      let input=QCheck.Gen.generate1 ~rand:random (T.arb_input_event before).gen in
      let context=Printf.sprintf "seed=%d turn=%d %s / %s" seed turn (T.show before) (T.show_input_event input) in
      Alcotest.(check bool) ("generated input satisfies precondition: " ^ context) true (T.precond before input);
      let transition=T.step before input in
      Alcotest.(check bool) ("transition satisfies postcondition: " ^ context) true (T.postcond before input transition);
      Alcotest.(check bool) ("previous state remains immutable: " ^ context) true (H.current before=before_view);
      state:=transition.next
    done
  done
;;

let test_registration_retirement_keeps_original_authority () =
  let module R = Core.Registration_retirement in
  let module T = R.Test in
  let _, scope = worker_open_graph () in
  let replacement = { scope with graph_generation = scope.graph_generation + 1 } in
  let foreign =
    { scope with account = { scope.account with user_id = "other";
      account_generation = scope.account.account_generation + 1 } }
  in
  let check state event =
    Alcotest.(check bool) (T.show_input_event event ^ " precondition") true (T.precond state event);
    let transition = T.step state event in
    Alcotest.(check bool) (T.show_input_event event ^ " postcondition") true
      (T.postcond state event transition);
    transition
  in
  let begin_release state ~active_account ~active_scopes ~physical_scopes =
    let transition = check state (Begin_release
      { registration = 91L; active_account
      ; active_scopes = Rrbvec.of_list active_scopes
      ; physical_scopes = Rrbvec.of_list physical_scopes
      })
    in
    match transition.effects with
    | [R.Retirement_planned plan] -> transition.next, plan
    | _ -> Alcotest.fail "Expected a retirement plan"
  in
  let empty = T.initial () |> Result.get_ok in
  let initial = (check empty (Bind (91L, None))).next in
  let owned = (check initial (Observe (Some 91L, Some scope.account))).next in
  let changed = (check owned (Observe (Some 91L, Some foreign.account))).next in
  let pending, plan = begin_release changed ~active_account:(Some foreign.account)
    ~active_scopes:[foreign] ~physical_scopes:[scope; replacement; foreign; scope] in
  Alcotest.(check bool) "retirement keeps its first authoritative account" true (plan.owner = Some scope.account);
  Alcotest.(check bool) "revocation joins old actual account IO" true plan.join_account;
  Alcotest.(check bool) "physical roster is exact, deduplicated and excludes other account" true
    (Rrbvec.to_list plan.scopes = [scope; replacement]);
  let _, warm = begin_release owned ~active_account:(Some scope.account)
    ~active_scopes:[replacement] ~physical_scopes:[scope; replacement; foreign] in
  Alcotest.(check bool) "warm binding retirement does not join active account producers" false warm.join_account;
  Alcotest.(check bool) "warm binding does not close current graph incarnation" true
    (Rrbvec.to_list warm.scopes = [scope]);
  let reopened = { scope.account with account_generation = scope.account.account_generation + 1 } in
  let _, blocked = begin_release owned ~active_account:(Some reopened)
    ~active_scopes:[] ~physical_scopes:[scope] in
  Alcotest.(check bool) "old cleanup cannot purge a newer live logical account" true blocked.blocked;
  Alcotest.(check int) "conflicted old cleanup performs no physical close" 0 (Rrbvec.length blocked.scopes);
  let pending = (check pending (Observe (Some 91L, Some foreign.account))).next in
  let _, retry = begin_release pending ~active_account:None ~active_scopes:[] ~physical_scopes:[scope] in
  Alcotest.(check bool) "unacknowledged cleanup retains original retirement owner" true (retry.owner = Some scope.account);
  let settled = (check pending (Release_acknowledged 91L)).next in
  let rejected = check settled (Bind (91L, Some foreign.account)) in
  Alcotest.(check bool) "released registration cannot bind another owner" true
    (rejected.effects = [R.Binding_result (Error R.Already_released)]);
  let _, duplicate = begin_release settled ~active_account:None ~active_scopes:[] ~physical_scopes:[foreign] in
  Alcotest.(check bool) "duplicate unregister cannot adopt later physical ownership" true
    (duplicate.owner = None && Rrbvec.length duplicate.scopes = 0)
;;

let test_registration_retirement_properties () =
  let module T = Core.Registration_retirement.Test in
  let initial = T.initial () |> Result.get_ok in
  let generate random =
    let rec events state remaining reversed =
      if remaining = 0 then List.rev reversed
      else
        let event = QCheck.Gen.generate1 ~rand:random (T.arb_input_event state).gen in
        if not (T.precond state event) then
          Alcotest.failf "Generator produced %s in %s" (T.show_input_event event) (T.show state);
        let transition = T.step state event in
        events transition.next (remaining - 1) (event :: reversed)
    in
    events initial 92 []
  in
  let rec check_trace state = function
    | [] -> true
    | event :: rest ->
      QCheck.assume (T.precond state event);
      let transition = T.step state event in
      if not (T.postcond state event transition) then
        QCheck.Test.fail_reportf "%s failed in %s" (T.show_input_event event) (T.show state);
      check_trace transition.next rest
  in
  let traces =
    QCheck.make ~print:(QCheck.Print.list T.show_input_event) ~shrink:QCheck.Shrink.list_spine generate
  in
  QCheck.Test.make ~name:"registration retirement owner and ACK traces" ~count:100 traces (check_trace initial)
  |> QCheck.Test.check_exn ~rand:(Random.State.make [|0x524547|])
;;

let test_worker_core_properties () =
  let module T = Core.Test in
  let admit state (scope : Sync.graph_scope) id =
    let read = observation_read scope 71L Read.Graph_info 16384 in
    (T.step state (Graph_request_for_scope { scope; id = Core.request_id_of_int64 id; read })).next
  in
  let single, scope = worker_open_graph () in
  let resident, first_scope, second_id = resident_worker_fixture () in
  let second_scope =
    List.find (fun (scope : Sync.graph_scope) -> scope.graph_id = second_id) (Core.graph_scopes resident)
  in
  let resident = admit resident first_scope 102L in
  let focused = (T.step resident (Sync_event (Sync.Visible_graph_changed second_id))).next in
  let starts =
    [ "closed", raw_initial ()
    ; "open", admit single scope 101L
    ; "two residents, one hidden", admit focused second_scope 103L
    ]
  in
  let run label start seeds =
    let checked_step state event =
      if not (T.precond state event)
      then QCheck.Test.fail_reportf "%s: inadmissible %s in %s"
             label (T.show_input_event event) (T.show state);
      let transition = T.step state event in
      if not (T.postcond state event transition)
      then QCheck.Test.fail_reportf "%s: %s in %s returned %s (%s)"
             label (T.show_input_event event) (T.show state) (T.show transition.next)
             (String.concat ", " (List.map Core.instruction_diagnostic transition.effects));
      transition.next
    in
    ignore (List.fold_left
      (fun state seed ->
         let random = Random.State.make [| seed |] in
         let event = QCheck.Gen.generate1 ~rand:random (T.arb_input_event state).gen in
         let next = checked_step state event in
         match event with
         | Core.Runner_completed (Core.Execute_request_completed _) -> checked_step next event
         | _ -> next)
      start seeds)
  in
  let seeds = QCheck.(list_size Gen.(int_range 8 16) int) in
  QCheck.Test.check_exn ~rand:(Random.State.make [| 0x574f524b |])
    (QCheck.Test.make ~name:"Core reads settle once and shutdown closes each database" ~count:100 seeds
       (fun seeds ->
          List.iter (fun (label, start) -> run label start seeds) starts;
          true))
;;

let () =
  Alcotest.run
    "logseq db worker pure reducer"
    [ ("registration retirement",[Alcotest.test_case "original account and physical roster" `Quick test_registration_retirement_keeps_original_authority;
        Alcotest.test_case "100 shrinking owner and ACK traces" `Quick test_registration_retirement_properties]);
      ("worker Core contract", [ Alcotest.test_case "generated read and shutdown traces" `Quick test_worker_core_properties ]);
      ( "resident graphs", [
        Alcotest.test_case "single graph reopen survives late detach" `Quick test_single_graph_reopen_survives_late_detach;
        Alcotest.test_case "single graph broadcast identity" `Quick test_single_graph_change_broadcast_keeps_scope;
        Alcotest.test_case "generated changefeed owner/ACK traces" `Quick test_changefeed_owner_properties;
        Alcotest.test_case "unallocated observation fence" `Quick test_unallocated_observation_fence;
        Alcotest.test_case "coordination owner snapshot" `Quick test_coordination_owner_snapshot;
        Alcotest.test_case "cold cached membership opens every DB" `Quick test_resident_worker_cold_restore_keeps_open_tickets;
        Alcotest.test_case "scope routes and delayed replies survive focus" `Quick test_resident_worker_routes_by_scope;
        Alcotest.test_case "all removals and logout detach each graph" `Quick test_resident_worker_closes_every_scope;
        Alcotest.test_case "shutdown closes every resident database" `Quick test_resident_worker_shutdown_closes_all_databases])
    ; ( "authoritative diagnostics", [Alcotest.test_case "four categories propagate without closing graph" `Quick test_authoritative_failure_categories_reach_diagnostics])
    ; ( "snapshot failure", [
        Alcotest.test_case "terminal failure and explicit retry" `Quick test_snapshot_failure_is_terminal_and_retryable;
        Alcotest.test_case "success and late graph switch completions" `Quick test_snapshot_success_and_late_switch_completions ])
    ; ( "asset session"
      , [ Alcotest.test_case "bounded upload recovery" `Quick test_upload_recovery
        ; Alcotest.test_case
            "upload recovery backpressure"
            `Quick
            test_upload_recovery_backpressure
        ; Alcotest.test_case
            "upload recovery invalid page"
            `Quick
            test_upload_recovery_invalid_page
        ; Alcotest.test_case "upload recovery failure" `Quick test_upload_recovery_failure
        ; Alcotest.test_case "durable upload session" `Quick test_upload_session
        ; Alcotest.test_case "cancel during final upload save" `Quick test_cancel_during_final_upload_save
        ; Alcotest.test_case
            "asset execution completion delivery"
            `Quick
            test_asset_execution_completion_is_delivered
        ; Alcotest.test_case
            "worker shutdown late resource forwarding"
            `Quick
            test_worker_shutdown_forwards_late_resource_cleanup
        ; Alcotest.test_case "demand lifecycle" `Quick test_asset_demand_lifecycle
        ; Alcotest.test_case
            "independent failure"
            `Quick
            test_asset_failure_is_independent
        ; Alcotest.test_case
            "manual local-first without automatic retry"
            `Quick
            test_asset_manual_retry_policy
        ; Alcotest.test_case
            "manual retries have no attempt quota"
            `Quick
            test_asset_manual_retry_is_unlimited
        ] )
    ; ( "host handoff",[Alcotest.test_case "revoked hidden resource cleanup owner" `Quick test_revoked_account_keeps_hidden_cleanup_owner; Alcotest.test_case "host asset settlement survives websocket retirement" `Quick test_host_asset_settlement_survives_websocket_retirement; Alcotest.test_case "private deletion resource owner" `Quick test_host_deletion_private_resource_owner; Alcotest.test_case "account gate blocks catalog producer" `Quick test_account_host_gate_blocks_new_catalog_producer; Alcotest.test_case "target gate preserves other execution" `Quick test_host_gate_keeps_other_graph_live; Alcotest.test_case "single-use and reopen witness" `Quick test_host_handoff_single_use_and_reopen; Alcotest.test_case "generated owner/late result traces" `Quick test_host_handoff_properties])
    ; ( "writer fence",[Alcotest.test_case "only physical completion drains" `Quick test_writer_fence_physical_completion; Alcotest.test_case "generated scoped fence traces" `Quick test_writer_fence_properties])
    ; ( "typed demand registry",[Alcotest.test_case "generated owner retirement traces" `Quick test_demand_registry_properties; Alcotest.test_case "retirement and exact settlement" `Quick test_demand_registry_retirement_requires_physical_settlement; Alcotest.test_case "resource history finalization" `Quick test_resource_registry_finalization])
    ; ( "orphan resource cleanup",[Alcotest.test_case "failed release and stale attempt ACK" `Quick test_orphan_cleanup_retains_failed_release])
    ; ( "observation registry", [Alcotest.test_case "registration cancellation epoch and owner" `Quick test_observation_registry;
          Alcotest.test_case "exhaustive shortest lifecycle traces" `Quick test_observation_registry_traces;
          Alcotest.test_case "active ACK and tombstone capacities" `Quick test_observation_registry_capacity] )
    ; ( "read budget", [Alcotest.test_case "scoped byte budget" `Quick test_scoped_read_byte_budget;
          Alcotest.test_case "pure bounded page planning" `Quick test_pure_read_page_bounds])
    ; ( "managed lifecycle"
      , [ Alcotest.test_case "local restore IO failures terminate loading" `Quick test_local_restore_worker_failures_are_terminal
        ; Alcotest.test_case
            "start has no local open"
            `Quick
            test_managed_worker_starts_without_local_open
        ; Alcotest.test_case
            "closed request replies"
            `Quick
            test_closed_graph_request_replies_once
        ; Alcotest.test_case
            "sync instruction order"
            `Quick
            test_sync_instructions_are_translated_in_order
        ; Alcotest.test_case
            "current deletion preserves work until retirement"
            `Quick
            test_current_deletion_preserves_work_until_retirement
        ; Alcotest.test_case "deterministic replay" `Quick test_replay_is_deterministic
        ] )
    ]
;;
