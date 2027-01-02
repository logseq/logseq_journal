let capture_retry_request t =
  let next, retry = Journal_capture.retry_attempt t in
  next, match retry with Some (Journal_capture.Retry_capture r) -> Some r | _ -> None

let detail_retry_request t =
  let next, retry = Journal_detail.retry_attempt t in
  next, match retry with Some (Journal_detail.Retry_request r) -> Some r | _ -> None

module Read = Worker_pure_read
module Service = Logseq_db_worker_lui.Logseq_db_worker_lui_service

let open_detail_fixture routes ~block_id ~request_generation =
  let target = Journal_routes.prepare_open routes ~block_id in
  (Journal_routes.Test.step routes (Open_detail (target, request_generation))).next
;;

let route_graph_requests routes event =
  let { Journal_routes.next; effects } = Journal_routes.Test.step routes event in
  let requests =
    List.map (function
      | Journal_routes.Send_graph_request request -> request
      | Discard_staged_attachment _ -> failwith "unexpected route cleanup") effects
  in
  next, requests
;;

let fixture_timeline_packet budget query ~items ~next =
  let module F = Read.For_worker in
  let receipt = F.timeline_receipt ~owner:(F.read_budget_owner budget)
      ~query ~version:"fixture" in
  let receipt = F.with_timeline_coverage receipt "fixture" in
  F.timeline_packet ~receipt ~items:(Rrbvec.of_list items) ~next
;;

let fixture_timeline_check budget receipts =
  let module F = Read.For_worker in
  F.timeline_check (Rrbvec.map (fun (Read.Timeline.Receipt receipt) ->
    if not (Read.equal_session (F.read_budget_owner budget) (F.timeline_receipt_owner receipt))
    then Error (Read.Timeline.Invalidated Owner_changed)
    else if F.timeline_receipt_version receipt <> "fixture"
    then Error (Read.Timeline.Invalidated Scope_changed)
    else Ok ()) receipts)
;;

let fixture_read_cursor : type a. Read.read_budget -> a Read.query ->
    Logseq_db_types.Graph_types.Cursor.t option = fun budget query ->
  match query with
  | Read.Timeline_read {after;_} ->
    Option.map (fun cursor -> Read.For_worker.timeline_cursor_position cursor
      |> Logseq_db_types.Graph_types.Cursor.of_string |> Result.get_ok) after
  | _ -> Read.query_cursor (Read.For_worker.read_budget_owner budget) budget query
      |> Result.get_ok
;;

let fixture_observations ?(observed=(fun _->())) ?(released=(fun _->()))
    ?(asset_scope=(fun (_:Service.timeline_scope)->None)) ?(asset_request=(fun _->())) handle =
  let registrations=Hashtbl.create 16 in
  fun context state request ->
    let read registration owner observation_id request_id epoch source =
      match handle context state(Service.Coordination_query{registration;owner;request_id;read=source})with
      |Ok(Service.Coordination_queried{answer;_})->
        Hashtbl.replace registrations(registration,observation_id)(owner,source,epoch);
        Ok(Service.Coordination_observed{registration;owner;observation_id;request_id;epoch;answer})
      |Error error->Error error
      |Ok _->Error "Observation fixture expected the original typed answer"in
    match request with
    |Service.Coordination_asset_demand value->
      asset_request request;
      Option.iter(fun scope->Logseq_db_worker_lui.Journal_worker.Request_context.emit context
        ~topic:Service.asset_topic(Service.Asset_notice(scope,Asset_demand_accepted value.consumer)))
        (asset_scope value.owner);
      Ok(Service.Coordination_asset_demand_accepted{request_id=value.request_id})
    |Service.Coordination_release_asset_demand value->
      asset_request request;
      Ok(Service.Coordination_asset_demand_released{registration=value.registration;owner=value.owner;
        request_id=value.request_id;consumer=value.consumer})
    |Service.Coordination_finalize_asset_demand value->
      Ok(Service.Coordination_asset_demand_finalized{registration=value.registration;owner=value.owner;
        request_id=value.request_id;consumer=value.consumer})
    |Service.Coordination_finalize_observation value->
      if Hashtbl.mem registrations(value.registration,value.observation_id)
      then Error "Observation fixture finalized before release"
      else Ok(Service.Coordination_observation_finalized{registration=value.registration;owner=value.owner;
        observation_id=value.observation_id})
    | Service.Coordination_observe value->
      observed request;
      read value.registration value.owner value.observation_id value.request_id 0L value.read
    | Coordination_refresh_observation value->
      (match Hashtbl.find_opt registrations(value.registration,value.observation_id) with
       | Some(owner,source,epoch) when owner=value.owner ->
         read value.registration owner value.observation_id value.request_id (Int64.succ epoch) source
       | _->Error "Observation fixture rejected an unknown owner")
    | Coordination_release_observation value->
      (match Hashtbl.find_opt registrations(value.registration,value.observation_id) with
       | Some(owner,_,_) when owner<>value.owner->Error "Observation fixture rejected a foreign release"
       | _->Hashtbl.remove registrations(value.registration,value.observation_id);
         released request;Ok(Service.Coordination_observation_released{
           registration=value.registration;owner=value.owner;observation_id=value.observation_id}))
    | _->handle context state request
;;

let fixture_scope (manager:Service.state) graph_id : Service.asset_scope =
  match List.find_opt(fun(scope:Service.asset_scope)->scope.graph_id=graph_id)
      manager.snapshot.resident_scopes with
  | Some scope -> scope
  | None -> {account={managed_sync_origin=Uri.of_string "https://example.invalid";
      user_id="fixture";account_generation=manager.snapshot.startup.account_generation;
      presentation_generation=manager.snapshot.startup.presentation_generation;lifecycle_generation=1L};
      graph_id;graph_generation=manager.snapshot.startup.graph_generation}
;;

let fixture_with_scope (manager:Service.state) =
  if manager.snapshot.resident_graphs<>[] then manager else
  let scopes=Option.to_list(Option.map(fun graph_id->let scope=fixture_scope manager graph_id in
    {scope with graph_generation=manager.snapshot.startup.graph_generation;
      account={scope.account with account_generation=manager.snapshot.startup.account_generation;
        presentation_generation=manager.snapshot.startup.presentation_generation}}) manager.snapshot.selected_graph) in
  {manager with snapshot={manager.snapshot with resident_scopes=scopes}}
;;

let fixture_coordination ?account ?(version=1L) ?(phase=Logseq_db_worker.Graph_open) (manager:Service.state) registration =
  let module C=Logseq_sync_pure_reducer.Core in
  let manager=fixture_with_scope manager in
  let scopes=manager.snapshot.resident_scopes in
  let limits=C.limits ~maximum_response_bytes:Worker_pure_data.maximum_response_bytes
    ~maximum_artifact_bytes:1048576 ~submission_batch_size:1 |> Result.get_ok in
  let config=C.config ~managed_sync_origin:(Uri.of_string "https://example.invalid") ~limits |> Result.get_ok in
  let initial=C.initial config |> Result.get_ok |> C.state in
  let residents=List.map(fun(scope:Service.asset_scope)->
    let state={initial with snapshot={initial.snapshot with
      selected_graph=Some scope.graph_id;resident_graphs=List.map(fun(s:Service.asset_scope)->s.graph_id) scopes;
      startup={initial.snapshot.startup with account_generation=scope.account.account_generation;
        graph_generation=scope.graph_generation;presentation_generation=manager.snapshot.startup.presentation_generation}}} in
    scope,state) scopes in
  let selected=Option.map(fun id->let scope=fixture_scope manager id in
    ({startup={account_generation=scope.account.account_generation;
       presentation_generation=manager.snapshot.startup.presentation_generation};
      graph_id=id;graph_generation=scope.graph_generation}:Service.timeline_scope)) manager.snapshot.selected_graph in
  let sync:C.coordination_state={account=(match List.nth_opt scopes 0 with Some (scope:Service.asset_scope)->Some scope.account|None->account);
    desired_residents=List.map(fun(scope:Service.asset_scope)->scope.graph_id) scopes;
    residents;selected;deletion=None} in
  Service.{registration;authority_user=None;
    limits={response_budget_bytes=Worker_pure_data.maximum_response_bytes;outbox_max_records=4096;outbox_max_bytes=8388608;
      change_max_items=4096;change_max_bytes=1048576;dispatcher_capacity=256;wire_batch_max_bytes=262144};
    baseline={version;presentation=Int64.of_int manager.snapshot.startup.presentation_generation;
      state={sync;residents=List.map(fun(scope:Service.asset_scope)->scope,
        ({graph_id=Some scope.graph_id;generation=scope.graph_generation;phase;error=None}:Logseq_db_worker.graph_state)) scopes}}}
;;

module Host_handoff_fixture = struct
  include Logseq_db_worker_pure_reducer.Core.Host_handoff

  let dispatch state_ref event =
    let {next; effects}=step !state_ref event in
    state_ref:=next;
    effects
end

let fixture_host_handoffs ~lifetime ~registered ~baseline ~apply =
  let module H=Host_handoff_fixture in
  let state=ref (Result.get_ok (H.initial lifetime)) in
  let facts registration =
    let value=baseline registration in
    let sync=value.Service.baseline.state.sync in
    let scopes=Rrbvec.of_list(List.map fst sync.residents) in
    let facts:H.facts={authenticated=sync.account<>None;version=value.baseline.version;
      registration=registered();account=sync.account;scopes;
      catalog=Rrbvec.of_list sync.desired_residents} in facts in
  fun context request->match request with
  |Service.Coordination_prepare_host_change plan->
    let facts=facts plan.registration in
    let request:H.request={version=plan.version;id=plan.id;registration=plan.registration;
      owner=plan.owner;change=plan.change;expected=plan.expected;
      captured=H.capture ~owner:plan.owner ~change:plan.change facts.scopes} in
    (match H.dispatch state (H.Prepare_requested (facts,request)) with [H.Admission (H.Start attempt)]->
      (match H.dispatch state (H.Preparation_finished (facts,attempt,None)) with
       |[H.Settlement (Ok receipt)]->Ok(Service.Coordination_host_prepared receipt)
       |_->Error "UI fixture permission settlement failed")
     |_->Error "UI fixture refused host preparation")
  |Coordination_confirm_host_change receipt->
    H.consumed !state receipt |> Result.map_error(fun _->"Unknown original fixture receipt")
      |> Result.map(fun consumed->Service.Coordination_host_confirmed(receipt,consumed))
  |Coordination_apply_host_change receipt->
    let request=H.receipt_request receipt in
    (match H.dispatch state (H.Consume_requested (facts request.registration,receipt)) with
     |[H.Consumption (Ok change)]->Result.map(fun()->
       ignore (H.dispatch state (H.Action_completed receipt) : H.output_instruction list);
       Service.Coordination_host_applied request.id)(apply context change)
     |_->Error "UI fixture refused stale or reused permission")
  |_->Error "Not a UI fixture host operation"
;;

module Root_state = struct
  include Application.Root_navigation
  let create ~graph_generation = Result.get_ok (Test.initial (Graph_generation graph_generation))
  let step state event =
    let { next; effects } = Test.step state event in
    Alcotest.(check int) "state-only fixture has no resources to retire" 0 (List.length effects);
    next
end

let server_cursor_of_int value =
  Logseq_db_types.Server_cursor.of_int64 (Int64.of_int value) |> Result.get_ok
;;

module Wire_nodes = Set.Make (Int)

let track_wire_teardown ?(parents = Hashtbl.create 64) on_drop =
  let children = Hashtbl.create 64 in
  let children_of node =
    Option.value (Hashtbl.find_opt children node) ~default:Wire_nodes.empty
  in
  let unlink node =
    match Hashtbl.find_opt parents node with
    | None -> ()
    | Some parent ->
      Hashtbl.replace children parent (Wire_nodes.remove node (children_of parent));
      Hashtbl.remove parents node
  in
  let drop node =
    unlink node;
    Wire_nodes.iter (Hashtbl.remove parents) (children_of node);
    Hashtbl.remove children node;
    on_drop node
  in
  let rec detach node =
    Wire_nodes.iter detach (children_of node);
    drop node
  in
  function
  | Lui_protocol.InsertChild (parent, child, _) | MoveChild (parent, child, _) ->
    unlink child;
    Hashtbl.replace parents child parent;
    Hashtbl.replace children parent (Wire_nodes.add child (children_of parent))
  | RemoveChild (parent, child) ->
    if Hashtbl.find_opt parents child = Some parent then unlink child
  | DropNode node -> drop node
  | DetachSubtree node -> detach node
  | _ -> ()
;;

let track_json_wire_teardown ?parents on_drop =
  let track = track_wire_teardown ?parents on_drop in
  fun op ->
    let open Yojson.Safe.Util in
    let id () = member "id" op |> to_int in
    let parent () = member "parent" op |> to_int in
    let child () = member "child" op |> to_int in
    match member "op" op |> to_string with
    | "drop-node" | "drop-extension" -> track (Lui_protocol.DropNode (id ()))
    | "detach-subtree" -> track (Lui_protocol.DetachSubtree (id ()))
    | "insert-child" ->
      track (Lui_protocol.InsertChild (parent (), child (), member "index" op |> to_int))
    | "move-child" ->
      track (Lui_protocol.MoveChild (parent (), child (), member "index" op |> to_int))
    | "remove-child" -> track (Lui_protocol.RemoveChild (parent (), child ()))
    | _ -> ()
;;

let check_pairs label expected actual =
  Alcotest.(check (list (pair string string))) label expected actual
;;

let test_phase_names () =
  let sync_phases =
    [ Service.Offline, "Offline"
    ; Connecting, "Connecting"
    ; Pulling, "Pulling"
    ; Submitting, "Submitting"
    ; Current, "Current"
    ; Paused, "Paused"
    ; Failed, "Failed"
    ]
  in
  List.iter
    (fun (phase, expected) ->
       Alcotest.(check string) expected expected (Journal_diagnostics_view.sync_phase_name phase))
    sync_phases;
  let graph_phases =
    [ Logseq_db_worker.Graph_closed, "Closed"
    ; Graph_opening, "Opening"
    ; Graph_open, "Open"
    ; Graph_closing, "Closing"
    ; Graph_failed, "Failed"
    ]
  in
  List.iter
    (fun (phase, expected) ->
       Alcotest.(check string) expected expected (Journal_diagnostics_view.graph_phase_name phase))
    graph_phases
;;

let test_current_diagnostic_rows () =
  let diagnostics : Service.diagnostics =
    { groups =
        [ { title = "Manager"; entries = [ "Last error", "None" ] }
        ; { title = "Graph"; entries = [ "Selected graph", "Fixture" ] }
        ]
    }
  in
  check_pairs
    "current diagnostic rows"
    [ "Last error", "None"; "Selected graph", "Fixture" ]
    (Journal_diagnostics_view.diagnostic_rows diagnostics)
;;

let test_missing_snapshot_keeps_graph_lifecycle_visible () =
  let graph : Logseq_db_worker.graph_state =
    { generation = 4; graph_id = None; phase = Graph_opening; error = None }
  in
  check_pairs
    "phase rows without a manager snapshot"
    [ "Sync phase", "Not available"
    ; "Startup phase", "Not available"
    ; "Graph phase", "Opening"
    ; "Worker graph UUID", "Not available"
    ; "Worker graph generation", "4"
    ]
    (Journal_diagnostics_view.diagnostic_phase_rows ~snapshot:None ~graph)
;;

let test_diagnostic_phase_rows_retain_current_error () =
  let message = "Graph schema 65.29 is not supported. Journal requires schema 65.33 or later." in
  let snapshot : Service.snapshot =
    { sync_phase = Failed; catalog = []; resident_graphs=[];resident_scopes=[]; selected_graph = None; applied_server_t = None
    ; unlock = Logseq_sync_pure_reducer.Core.Unlock_inactive
        ; timeline_presentation_pending = false; local_deletion = None; last_error_attention = None; last_error = Some message
    ; startup = { authenticated = true; local_access=Service.Local_available; network_phase=Service.Online_by_user; catalog_loading = false; awaiting_selection = false
        ; restoring_local = false; bootstrapping = true; awaiting_e2ee_password = false
        ; failure = Some During_bootstrap; account_generation = 1; graph_generation = 1
        ; presentation_generation = 1 } } in
  let graph : Logseq_db_worker.graph_state =
    { generation = 1; graph_id = None; phase = Graph_closed; error = None } in
  let rows = Journal_diagnostics_view.diagnostic_phase_rows ~snapshot:(Some snapshot) ~graph in
  Alcotest.(check (option string)) "current error visible without diagnostic groups"
    (Some message) (List.assoc_opt "Last error" rows);
  let cleared = Journal_diagnostics_view.diagnostic_phase_rows
      ~snapshot:(Some {snapshot with last_error = None}) ~graph in
  Alcotest.(check bool) "retry does not retain obsolete error" false
    (List.mem_assoc "Last error" cleared)
;;

let test_diagnostic_identity_comes_from_worker () =
  let uuid value = Logseq_db_types.Graph_types.Uuid.of_string value |> Result.get_ok in
  let selected = uuid "60000000-0000-4000-8000-000000000001" in
  let actual = uuid "60000000-0000-4000-8000-000000000002" in
  let snapshot : Service.snapshot =
    { sync_phase = Offline; catalog = []; resident_graphs=[];resident_scopes=[]; selected_graph = Some selected
    ; applied_server_t = None; unlock = Logseq_sync_pure_reducer.Core.Unlock_inactive
        ; timeline_presentation_pending = false
    ; local_deletion = None; last_error_attention = None; last_error = None
    ; startup = { authenticated = true; catalog_loading = false
        ; awaiting_selection = false; restoring_local = false; bootstrapping = false
        ; awaiting_e2ee_password = false; failure = None; account_generation = 1
        ; graph_generation = 7; presentation_generation = 1
        ; local_access = Local_available; network_phase = Online_after_timeline } }
  in
  let graph : Logseq_db_worker.graph_state =
    { generation = 7; graph_id = Some actual; phase = Graph_open; error = None }
  in
  let rows = Journal_diagnostics_view.diagnostic_phase_rows ~snapshot:(Some snapshot) ~graph in
  Alcotest.(check (option string)) "worker identity, not selected graph"
    (Some "60000000-0000-4000-8000-000000000002")
    (List.assoc_opt "Worker graph UUID" rows);
  Alcotest.(check (option string)) "worker generation" (Some "7")
    (List.assoc_opt "Worker graph generation" rows);
  Alcotest.(check bool) "different worker cannot appear ready" false
    (List.assoc_opt "Startup phase" rows = Some "Ready");
  let ready = Journal_diagnostics_view.diagnostic_phase_rows
      ~snapshot:(Some { snapshot with selected_graph = Some actual }) ~graph in
  Alcotest.(check (option string)) "matching worker is ready" (Some "Ready")
    (List.assoc_opt "Startup phase" ready);
  let closed = Journal_diagnostics_view.diagnostic_phase_rows ~snapshot:(Some snapshot)
      ~graph:{graph with graph_id = None; phase = Graph_closed} in
  Alcotest.(check (option string)) "no selected-graph fallback when worker closed"
    (Some "Not available") (List.assoc_opt "Worker graph UUID" closed)
;;

let admission_inspection : Worker_pure_data.admission_inspection =
  { active_records = 3
  ; active_bytes = 1536
  ; protected_wire_bytes = 512
  ; retained_origin_evidence_bytes = 256
  ; maximum_records = 1000
  ; maximum_bytes = 8 * 1024 * 1024
  }
;;

let test_admission_rows_are_compact_and_complete () =
  check_pairs
    "admission rows"
    [ "Outbox records", "3 / 1000"
    ; "Outbox bytes", "1.5 KB / 8 MB"
    ; "Protected payload", "512 B"
    ; "Origin evidence", "256 B"
    ]
    (Journal_diagnostics_view.admission_rows
       (Journal_admission_refresh.Available admission_inspection));
  Alcotest.(check int)
    "unavailable row count"
    4
    (List.length (Journal_diagnostics_view.admission_rows Journal_admission_refresh.Unavailable))
;;

let test_byte_formatting () =
  List.iter
    (fun (bytes, expected) ->
       Alcotest.(check string) expected expected (Journal_diagnostics_view.format_bytes bytes))
    [ 0, "0 B"; 1, "1 B"; 1536, "1.5 KB"; 8 * 1024 * 1024, "8 MB" ]
;;

let test_admission_refresh_coalesces_and_fences_generations () =
  let open Journal_admission_refresh in
  let step state event =
    let transition = Test.step state event in
    Alcotest.(check bool) (Test.show_input_event event ^ " precondition") true
      (Test.precond state event);
    Alcotest.(check bool) (Test.show_input_event event ^ " postcondition") true
      (Test.postcond state event transition);
    transition.next, transition.effects
  in
  let request graph_generation request_generation
    : Journal_graph_request.admission_request
    =
    { graph_generation; request_generation }
  in
  let initial = match Test.initial () with Ok state -> state | Error _ -> . in
  let state, effects = step initial (Opened { graph_generation = 4; graph_open = true }) in
  Alcotest.(check bool)
    "open requests inspection"
    true
    (effects = [ Inspect_admission (request 4 1L) ]);
  let state, effects = step state (Refresh_requested { graph_generation = 4; graph_open = true }) in
  Alcotest.(check bool) "in-flight trigger coalesces" true (effects = []);
  let state, effects =
    step state (Inspection_completed (request 4 1L, Inspected admission_inspection))
  in
  Alcotest.(check bool) "one follow-up requested" true (effects = [ Inspect_admission (request 4 2L) ]);
  let state, effects =
    step state (Inspection_completed (request 4 2L, Inspected admission_inspection))
  in
  Alcotest.(check bool) "follow-up completes idle" true (effects = []);
  let state, effects = step state (Refresh_requested { graph_generation = 5; graph_open = true }) in
  Alcotest.(check bool)
    "new generation requests inspection"
    true
    (effects = [ Inspect_admission (request 5 3L) ]);
  let state, effects =
    step state (Inspection_completed (request 4 2L, Inspected admission_inspection))
  in
  Alcotest.(check bool) "stale generation ignored" true (effects = []);
  Alcotest.(check bool) "new generation remains loading" true (observation state = Loading);
  let state, _ = step state Closed in
  let state, effects =
    step state (Inspection_completed (request 5 3L, Inspected admission_inspection))
  in
  Alcotest.(check bool) "closed view ignores completion" true (effects = []);
  Alcotest.(check bool) "closed view unavailable" true (observation state = Unavailable)
;;

let test_block_identity_admission_boundary () =
  let time instant_unix_ms =
    Journal_time.create ~instant_unix_ms ~local_day:20260907 ~local_minute_of_day:0
    |> Result.get_ok
  in
  let creation_time = time 1_800_000_000_000L in
  let entropy () = Bytes.make 16 '\000' in
  let draft = Result.get_ok (Journal_capture.Test.initial { session_number = 99L; source = "Keep this draft" }) in
  let admit block_id =
    Journal_capture.admit_save
      draft
      ~block_id:(Logseq_db_types.Graph_types.Uuid.to_string block_id)
      ~mutation_id:"70000000-0000-4000-9000-000000000099"
      ~calendar_generation:1L
      ~sibling_order:"000000000099"
      ~creation_time
  in
  let first =
    Application.For_testing.with_block_identity ~entropy ~creation_time ~f:Fun.id ()
    |> Result.get_ok
  in
  List.iter
    (fun (entropy, creation_time) ->
       let admissions = ref 0 in
       let result =
         Application.For_testing.with_block_identity
           ~entropy
           ~creation_time
           ~f:(fun id ->
             incr admissions;
             admit id)
           ()
       in
       Alcotest.(check int) "allocation failure publishes no admission" 0 !admissions;
       (match result with
        | Ok _ -> Alcotest.fail "invalid allocation succeeded"
        | Error message ->
          Alcotest.(check bool) "actionable save error" true (String.length message > 20));
       Alcotest.(check string)
         "failed allocation retains draft"
         "Keep this draft"
         (Journal_capture.source draft);
       Alcotest.(check bool)
         "failed allocation remains editable"
         true
         (Journal_capture.can_save draft))
    [ ( (fun () -> raise (Unix.Unix_error (Unix.EACCES, "open", "/dev/urandom")))
      , creation_time )
    ; (fun () -> Bytes.empty), creation_time
    ; entropy, time (-1L)
    ; entropy, time 0x1000000000000L
    ];
  let _, request =
    Application.For_testing.with_block_identity ~entropy ~creation_time ~f:admit ()
    |> Result.get_ok
  in
  match request with
  | Some (Journal_graph_request.Capture { command; _ }) ->
    let text = Logseq_db_types.Graph_types.Uuid.to_string first in
    Alcotest.(check string)
      "failures did not advance shared generator"
      (String.sub text 0 35 ^ "1")
      command.block_id;
    Alcotest.(check bool)
      "sampled creation time retained"
      true
      (Journal_time.equal creation_time command.creation_time)
  | _ -> Alcotest.fail "allocation retry did not admit a capture"
;;

let test_block_identity_serialization_and_native_entropy () =
  let random = Application.For_testing.read_block_entropy () in
  Alcotest.(check int) "OS entropy length" 16 (Bytes.length random);
  let creation_time =
    Journal_time.create
      ~instant_unix_ms:1_800_000_000_001L
      ~local_day:20260907
      ~local_minute_of_day:0
    |> Result.get_ok
  in
  let results = Array.make 64 None in
  let threads =
    Array.init 64 (fun i ->
      Thread.create
        (fun () ->
           results.(i)
           <- Some
                (Application.For_testing.with_block_identity ~creation_time ~f:Fun.id ()))
        ())
  in
  Array.iter Thread.join threads;
  let ids =
    Array.to_list results |> List.map (fun result -> Option.get result |> Result.get_ok)
  in
  let unique = List.sort_uniq Logseq_db_types.Graph_types.Uuid.compare ids in
  Alcotest.(check int)
    "serialized process owner allocates unique IDs"
    64
    (List.length unique)
;;

let test_root_navigation_capture_lifecycle () =
  let module R = Root_state in
  let initial = R.create ~graph_generation:3 in
  Alcotest.(check bool)
    "Journals on launch"
    true
    (R.destination initial = Journal_routes.Journals);
  let drafted = R.step initial (Capture_edited "Retained journal draft") in
  let favorite = R.step drafted (Select Journal_routes.Favorites) in
  Alcotest.(check string)
    "draft survives selection"
    "Retained journal draft"
    (Journal_capture.source (Option.get (R.capture favorite)));
  let returned = R.step favorite (Select Journals) in
  let capture = Option.get (R.capture returned) in
  let creation_time =
    Journal_time.create
      ~instant_unix_ms:1_788_825_600_000L
      ~local_day:20260908
      ~local_minute_of_day:0
    |> Result.get_ok
  in
  let capture, request =
    Journal_capture.admit_save
      capture
      ~mutation_id:"76000000-0000-4000-8000-000000000001"
      ~block_id:"76000000-0000-4000-8000-000000000002"
      ~sibling_order:"a0"
      ~calendar_generation:1L
      ~creation_time
  in
  Alcotest.(check bool) "real save admitted" true (Option.is_some request);
  let saving =
    R.step returned (Capture_admitted capture)
    |> fun state -> R.step state (Select Favorites)
  in
  Alcotest.(check bool)
    "tab retains saving owner"
    true
    (Journal_capture.phase (Option.get (R.capture saving)) = Journal_capture.Saving);
  let block =
    Journal_model.create
      ~id:"76000000-0000-4000-8000-000000000002"
      ~page_id:"76000000-0000-4000-8000-000000000003"
      ~journal_day:20260908
      ~parent_id:None
      ~sibling_order:"a0"
      ~source:"Retained journal draft"
      ~task_state:Journal_model.No_status
      ~child_count:0
      ~creation_time
      ~revision:"saved"
      ~last_mutation_id:"76000000-0000-4000-8000-000000000001"
    |> Result.get_ok
  in
  let completed =
    R.step
      saving
      (Completed { payload = Block_captured { block; timeline_entry_update = None } })
  in
  Alcotest.(check bool)
    "save completion retains selected tab"
    true
    (R.destination completed = Favorites);
  Alcotest.(check bool) "save completes in Journals" true (R.capture completed = None);
  let replaced = R.step drafted (Graph_replaced { generation = 4; graph_id = None }) in
  Alcotest.(check bool)
    "replacement resets tab and draft"
    true
    (R.destination replaced = Journals
     && R.capture replaced = None
     && Rrbvec.is_empty (Journal_routes.Favorites.items (R.favorites replaced)))
;;

let check_fixture_worker_idle () =
  let module Runtime = Logseq_db_worker_lui.Journal_worker_runtime in
  let diagnostics = Runtime.For_testing.diagnostics () in
  Alcotest.(check bool)
    "fixture releases Worker Domain to Idle"
    true
    (diagnostics.state = Runtime.Idle);
  Alcotest.(check int)
    "fixture leaves no active Worker session"
    0
    diagnostics.active_sessions
;;

let run_favorites_native_visibility
      ?(check_visible = false)
      ?(check_hidden = false)
      ?(check_draft = false)
      ?(check_detail = false)
      ?(check_detail_discovery = false)
      ?(check_detail_wait = false)
      ?(check_copy = false)
      ?(check_navigation = false)
      ?(check_favorite_targets = false)
      ?(check_detail_row_action = false)
      ?(check_covered_update = false)
      ?calendar_change
      ?(timeline_rows = 3)
      ?(check_initial_feed = false)
      ?(check_generation = false)
      ?(check_reselect = false)
      ?(check_filter_scroll_epoch = false)
      ?(check_timeline_metadata = false)
      ?(check_chrome = false)
      ?(check_error_control = false)
      ?(check_pending_changes = false)
      ?(check_import_recovery = false)
      ?malformed_native_event
      ?(check_filter_dismissal = false)
      ?(check_ios_capture = false)
      ?(check_capture_imports = false)
      ?(task_default_status = true)
      ?capture_status_exit
      ?capture_case
      ?detail_capture
      ?(check_detail_observation=false)
      ?detail_observation_case
      ?status_scenario
      ?durable_status
      ?delete_scenario
      ?(check_durable_delete=false)
      ?durable_delete
      ?(on_initialized = fun () -> ())
      ?media_rows
      ?(shared_media = false)
      ?(single_graph_shape = false)
      ?(support_directory = "/tmp/journal-favorites-synthetic")
      ?(before_capture_send = fun () -> ())
      ?(check_draft_write_failure = false)
      ?asset_draft_surface
      ?(check_media_rebind = false)
      ?(check_point_read_owner = false)
      ?(check_media_change_ack = false)
      ?(media_change_failure = false)
      ?(media_change_retire = false)
      ?(media_change_descendant = false)
      ?(media_descendant_failure = false)
      ?(check_asset_scan_owner = false)
      ?asset_change
      ?media_navigation
      ()
  =
  let owns_support = support_directory="/tmp/journal-favorites-synthetic"
    && (check_timeline_metadata || check_capture_imports || Option.is_some detail_capture) in
  let support_directory = if owns_support then (
    let path=Filename.temp_file "journal-draft-fixture-" "" in
    Unix.unlink path;Unix.mkdir path 0o700;path) else support_directory in
  let rec remove_support path =
    if (Unix.lstat path).st_kind=Unix.S_DIR then (
      Array.iter(fun name->remove_support(Filename.concat path name))(Sys.readdir path);
      Unix.rmdir path) else Unix.unlink path in
  let module W = Logseq_db_worker_lui.Journal_worker in
  let module G = Logseq_db_types.Graph_types in
  let uuid n =
    G.Uuid.of_string (Printf.sprintf "82000000-0000-4000-8000-%012d" n) |> Result.get_ok
  in
  let roots = List.init 65 (fun n -> uuid (n + 1)) in
  let creator = uuid 99000 in
  let own_creator = uuid 99002 in
  let account_user = if check_timeline_metadata then G.Uuid.to_string own_creator else "fixture" in
  let creator_refresh_started = Atomic.make false in
  let creator_release = Atomic.make false in
  let ordered_tags = [ "户外"; "周末计划" ] in
  let status_value = Atomic.make (match status_scenario with
    | Some "none" -> None
       | Some (("now" | "waiting" | "later") as value) -> Some value
    | Some _ -> Some "doing"
    | None -> None) in
  let durable_case=match durable_status with Some _->durable_status|None->durable_delete in
  let edit_pending=List.mem capture_case[Some `Edit_pending;Some `Reopen_pending]in
  let multi_graph = capture_case = Some `Multigraph_shutdown in
  let shutdown_capture =
    List.mem capture_case [ Some `Shutdown_imports; Some `Shutdown_filter ]
  in
  let shutdown_detail =
    List.mem detail_capture
      [ Some "shutdown-imports"; Some "shutdown-reply"; Some "shutdown-refusal"; Some "shutdown-mixed";
        Some "shutdown-resync" ]
  in
  let delete_writes = Atomic.make 0 in
  let delete_release = Atomic.make false in
  let delete_notices = ref 0 in
  let status_writes = Atomic.make [] in
  let typed_status_mutations=Atomic.make 0 and typed_status_confirms=Atomic.make 0 and typed_status_acks=Atomic.make 0 in
  let pending_change_reads = Atomic.make 0 in
  let source_reads=Atomic.make 0 and source_acks=Atomic.make 0 and source_reviewed=Atomic.make false in
  let source_fixture_item (owner:Service.asset_scope) ordinal prepared =
    let module A=Logseq_db_types.Asset_import in
    let module U=Logseq_db_types.Asset_upload_intent in
    let source:A.t={operation=uuid ordinal;asset=uuid(ordinal+100);target=uuid 1;
      local_mutation=uuid(ordinal+200);metadata_mutation=uuid(ordinal+300);replace_reference=None;
      source_file="/isolated-picker/recorded-source.bin";
      title=(if prepared then "Prepared attachment input" else "Unknown attachment input");file_type="bin"; journal_day=None } in
    let namespace=Logseq_db_worker_contract.Worker_pure_mutation.namespace_for_owner
      ~origin:owner.account.managed_sync_origin ~user:owner.account.user_id ~graph:owner.graph_id in
    let input=A.Pure_intent.create ~namespace source |> Result.get_ok |> A.Pure_intent.encode in
    let proof=if not prepared then None else Some(U.prepare ~operation_id:source.operation
      ~origin:(Uri.to_string owner.account.managed_sync_origin) ~account:owner.account.user_id ~graph:owner.graph_id
      ~asset:source.asset ~version:(Logseq_db_types.Asset_descriptor.version ~checksum:(String.make 64 'a') ~file_type:"bin" |> Result.get_ok)
      ~title:source.title ~size:4L ~staged_file:"isolated-prepared-input.bin" ~replace_reference:None ~target:source.target
      ~local_mutation:source.local_mutation ~metadata_mutation:source.metadata_mutation ~journal_day:None ~journal_title:None |> Result.get_ok |> U.Pure_codec.encode) in
    ({sequence=(if prepared then 1L else 2L);input;prepared=proof;acknowledged=false}:A.Recovery.item) in
  let detail_observes=Atomic.make 0 and detail_releases=Atomic.make 0 in
  let detail_observation_notice : Service.observation_invalidation option Atomic.t=Atomic.make None in
  let detail_observed_title=Atomic.make false and detail_observed_missing=Atomic.make false
  and detail_observed_failure=Atomic.make false in
  let capture_append_writes=Atomic.make 0 in
  let typed_status_intents=Atomic.make [] in
  let status_summary_queries=Atomic.make 0 in
  let status_more_entered=Atomic.make false and status_more_release=Atomic.make(durable_status<>Some `Paged) in
  let status_confirm_entered=Atomic.make false in
  let status_confirm_release=Atomic.make(durable_case<>Some `Held && capture_case<>Some `Held && not edit_pending) in
  let status_revision () = if Atomic.get status_writes = [] then "root" else "status-updated" in
  let status_release = Atomic.make (status_scenario <> Some "duplicate") in
  let graph_generation = Atomic.make 1 in
  let status_presentation=Atomic.make 1 in
  let status_away=Atomic.make false in
  let client = ref None in
  let worker_context = ref None in
  let shutdown_called = Atomic.make false in
  let publish_phase = Atomic.make None in
  let publish_error = Atomic.make None in
  let publish_attention = Atomic.make None in
  let publish_graph_first = Atomic.make false in
  let publish_delayed_graph = Atomic.make false in
  let reported_graph_generation = Atomic.make None in
  let queried = Atomic.make [] in
  let feed_queried = Atomic.make false in
  let root_feed_reads = Atomic.make 0 in
  let initial_feed_continuation = Atomic.make false in
  let initial_feed_release = Atomic.make (not check_initial_feed) in
  let calendar_feed_reads = Atomic.make 0 in
  let calendar_feed_release = Atomic.make false in
  let calendar_refresh_pending = Atomic.make false in
  let calendar_seconds = ref (1_788_220_800. +. if calendar_change = Some `Zone then 82_800. else 0.) in
  let calendar_offset = ref 0. in
  let calendar_sampler = Option.map (fun _ -> Journal_calendar.Sampler.create
      ~clock:(fun () -> !calendar_seconds)
      ~localtime:(fun instant -> Unix.gmtime (instant +. !calendar_offset)) ()) calendar_change in
  let publish_block = Atomic.make false in
  let fail_media_listings=Atomic.make false in
  let hold_failed_media_recovery=Atomic.make false and failed_media_recovery_entered=Atomic.make false
    and failed_media_recovery_release=Atomic.make false in
  let media_reference_changed=Atomic.make false
  and hold_media_descendant=Atomic.make false and media_descendant_entered=Atomic.make false
  and media_descendant_release=Atomic.make false in
  let hold_changed_media_fact=Atomic.make false and changed_media_fact_entered=Atomic.make false
  and changed_media_fact_release=Atomic.make false and changed_other_fact_completed=Atomic.make 0 in
  let updated_block = Atomic.make false in
  let media_notices = Atomic.make [] in
  let media_delivered = Atomic.make 0 in
  let demands = Atomic.make [] in
  let typed_asset_demands=Atomic.make 0 in
  let retries = Atomic.make 0 in
  let acquire_entered = Atomic.make 0 in
  let acquire_release = Atomic.make false in
  let released_files = Atomic.make 0 in
  let media_checksum = Atomic.make 'a' in
  let media_descriptor asset =
    let module A=Logseq_db_types.Asset_descriptor in
    A.create ~uuid:asset ~source:(Managed(Some(A.version
      ~checksum:(String.make 64(Atomic.get media_checksum)) ~file_type:"png" |> Result.get_ok)))
      ~current_checksum:None ~size:None ~dimensions:(Some(120,80)) |> Result.get_ok in
  let media_metadata_changed = Atomic.make false in
  let detail_fixture = Atomic.make false in
  let detail_initial_limit = Atomic.make None in
  let discovery_reads = Atomic.make [] in
  let detail_wait_release = Atomic.make false in
  let released_demands = Atomic.make 0 in
  let capture_root : Worker_pure_data.block_tree option Atomic.t = Atomic.make None in
  let capture_page : G.page option Atomic.t = Atomic.make None in
  let imports_entered = Atomic.make [] in
  let imports_finished = Atomic.make 0 in
  let import_release = Atomic.make false in
  let import_second_entered = Atomic.make false in
  let import_second_release = Atomic.make true in
  let import_probe = Atomic.make false in
  let import_probed = Atomic.make false in
  let staged_paths = ref [] in
  let durable_paths = Atomic.make [] in
  let resync_armed = Atomic.make false in
  let resync_emitted = Atomic.make 0 in
  let graph_info_queries = Atomic.make 0 in
  let detail_captures = Atomic.make [] in
  let child_attempts = Atomic.make 0 in
  let child_release =
    Atomic.make
      (not (List.mem detail_capture [ Some "duplicate"; Some "offscreen-attachments" ]))
  in
  let child_reply_release =
    Atomic.make (not (List.mem detail_capture [ Some "shutdown-reply"; Some "shutdown-mixed" ]))
  in
  let capture_reply_release = Atomic.make (not shutdown_capture) in
  let multi_b_reply_release = Atomic.make (not multi_graph) in
  let multi_host_requested = Atomic.make false in
  let multi_selected_b = Atomic.make false in
  let multi_b_admitted = Atomic.make false in
  let multi_import_events = Atomic.make [] in
  let import_targets = Atomic.make [] in
  let scope : Service.asset_scope =
    { account =
        { managed_sync_origin = Uri.of_string "https://example.invalid"
        ; user_id = account_user
        ; account_generation = 1
        ; presentation_generation = 1
        ; lifecycle_generation = 1L
        }
    ; graph_id = uuid 900
    ; graph_generation = 1
    }
  in
  let page : G.page =
    { uuid = uuid 10000
    ; name = "20260901"
    ; title = "Sep 1st, 2026"
    ; kind = Journal_page { journal_day = 20260901 }
    ; created_at_ms = 1_788_192_000_000L
    ; updated_at_ms = 1_788_192_000_000L
    ; recycled = false
    ; tags = []
    ; properties = []
    }
  in
  let status_definitions =
    List.mapi
      (fun n (slug, id, title) ->
         ( slug
         , ({ G.uuid = G.Uuid.of_string id |> Result.get_ok
            ; title
            ; ident = None
            ; order = Printf.sprintf "%03d" n
            ; checkbox_state = None
            }
            : G.task_status_definition) ))
      [ "backlog", "00000002-7233-3491-0000-000000000000", "Backlog"
      ; "todo", "00000002-1615-5853-7700-000000000000", "Todo"
      ; "doing", "00000002-1840-1229-0800-000000000000", "Doing"
      ; "in-review", "00000002-1870-0014-4300-000000000000", "In Review"
      ; "done", "00000002-1827-5820-8200-000000000000", "Done"
      ; "canceled", "00000002-7526-4326-2000-000000000000", "Canceled"
      ; "now", "b1000000-0000-4000-8000-000000000091", "Now"
      ; "waiting", "b1000000-0000-4000-8000-000000000092", "Waiting"
      ; "later", "b1000000-0000-4000-8000-000000000093", "Later"
      ]
  in
  let status_definitions =
    status_definitions
    @ List.init 120 (fun n ->
      let id = Printf.sprintf "b1000000-0000-4000-8000-%012d" (1000 + n) in
      ( id
      , ({ G.uuid = G.Uuid.of_string id |> Result.get_ok
         ; title = (if n < 2 then "Custom 状态" else Printf.sprintf "Custom 状态 %d" n)
         ; ident = None
         ; order = Printf.sprintf "z%04d" n
         ; checkbox_state = None
         }
         : G.task_status_definition) ))
  in
  let status_uuid slug =
    match List.assoc_opt slug status_definitions with
    | Some definition -> definition.G.uuid
    | None -> G.Uuid.of_string slug |> Result.get_ok
  in
  let timeline_block n : Worker_pure_data.block_record =
    { block =
        { uuid = List.nth roots n
        ; title =
            (if multi_graph && Atomic.get multi_selected_b
             then Printf.sprintf "Graph B timeline fixture %d" n
             else if n=0 && Atomic.get detail_observed_title then "Observed root updated"
             else if n = 1 && Atomic.get updated_block
             then "Updated covered row"
             else Printf.sprintf "Timeline fixture %d" n)
        ; parent = page.uuid
        ; page = page.uuid
        ; order = Printf.sprintf "%03d" n
        ; created_at_ms = 1_788_192_000_000L
        ; updated_at_ms = 1_788_192_000_000L
        ; refs = (if n=0 && Atomic.get media_reference_changed then [uuid 60000] else [])
        ; tags = (if check_timeline_metadata && n = 0 then [ uuid 99003; uuid 99004 ] else [])
        ; properties =
            (if check_timeline_metadata && n < 3 then
               [ { G.ident = "logseq.property/created-by-ref"; uuid = uuid 99001
                 ; title = "Created by"
                 ; schema = { property_type = Entity; cardinality = One; hidden = true; public = false }
                 ; values = [ Entity_value (if n = 2 then own_creator else creator) ]
                 ; values_truncated = false } ]
             else []) @ (match Atomic.get status_value with
            | None -> []
            | Some value ->
              [ { G.ident = "logseq.property/status"; uuid = uuid 90001; title = "Status"
                ; schema = { property_type = Default; cardinality = One; hidden = false; public = false }
                 ; values = [ Default_value (G.Uuid.to_string (status_uuid value)) ]
                ; values_truncated = false } ])
        ; reactions = []
        ; bot_authored = false
        }
    ; task_status = Option.map status_uuid (Atomic.get status_value)
    ; rendered_page_title = page.title
    ; tag_titles = (if check_timeline_metadata && n = 0 then ordered_tags else [])
    }
  in
  let favorites_page =
    { page with
      uuid = uuid 40000
    ; name = "$$$favorites"
    ; title = "Favorites"
    ; kind = Hidden_page
    }
  in
  let favorite_target_uuid n =
    if check_detail_observation && n=1 then uuid 1
    else if n mod 2 = 0 then uuid (30000 + n) else List.nth roots n
  in
  let favorite_page n =
    { page with
      uuid = favorite_target_uuid n
    ; name = Printf.sprintf "fixture-%d" n
    ; title = Printf.sprintf "Fixture %d" n
    ; kind = Ordinary_page
    }
  in
  let favorite_label n =
    if n mod 2 = 0 then (favorite_page n).title else (timeline_block n).block.title
  in
  let favorite_items () =
    List.init 65 (fun n ->
      { Worker_pure_data.membership_uuid = uuid (1000 + n)
      ; membership_order = Printf.sprintf "%03d" n
      ; membership_revision = "membership-1"
      ; target =
          (if n mod 2 = 0
           then
             Worker_pure_data.V2_favorite_page
               { uuid = favorite_target_uuid n
               ; title = favorite_label n
               ; revision = "page-1"
               }
           else
             Worker_pure_data.V2_favorite_block
               { uuid = favorite_target_uuid n
               ; title = favorite_label n
               ; task_status = None
               ; revision = status_revision ()
               })
      })
  in
  let favorite_membership n =
    let value = timeline_block n in
    { Worker_pure_data.value =
        { value with
          block =
            { value.block with
              uuid = uuid (1000 + n)
            ; title = ""
            ; parent = favorites_page.uuid
            ; page = favorites_page.uuid
            ; refs = []
            ; properties = []
            }
        ; rendered_page_title = favorites_page.title
        }
    ; revision = "membership-1"
    }
  in
  let changes_acknowledged = Atomic.make false in
  let change_pull_reads=Atomic.make 0 in
  let manager : Service.state =
    { snapshot =
        { sync_phase = Current
        ; catalog = (if List.mem capture_case[Some `Closed_failed_import;Some `Reopen_pending]then
            [({graph_id=uuid 900;name="Unknown Import synthetic graph";
              schema={major=65;minor=33;exact=true};encrypted=false}:Service.graph)] else [])
            @ (if multi_graph then
                 [({graph_id=uuid 900;name="Synthetic graph A";
                    schema={major=65;minor=33;exact=true};encrypted=false}:Service.graph);
                  ({graph_id=uuid 901;name="Synthetic graph B";
                    schema={major=65;minor=33;exact=true};encrypted=false}:Service.graph)]
               else [])
    ; resident_graphs=(if multi_graph then [uuid 900] else [])
    ; resident_scopes=(if multi_graph then [scope] else [])
        ; selected_graph = Some (uuid 900)
        ; applied_server_t = Some (server_cursor_of_int 0)
        ; unlock = Logseq_sync_pure_reducer.Core.Unlock_inactive
        ; timeline_presentation_pending = false
        ; startup =
            { authenticated = true; local_access=Service.Local_available; network_phase=Service.Online_by_user
            ; catalog_loading = false
            ; awaiting_selection = false
            ; restoring_local = false
            ; bootstrapping = false
            ; awaiting_e2ee_password = false
            ; failure = None
            ; account_generation = 1
            ; graph_generation = 1
            ; presentation_generation = 1
            }
        ; last_error_attention = None; last_error = None
        ; local_deletion = None
        }
    ; diagnostics = { groups = [] }
    }
  in
  let manager =
    if check_timeline_metadata then
      { manager with snapshot = { manager.snapshot with resident_scopes = [ scope ] } }
    else if check_copy || single_graph_shape then manager else fixture_with_scope manager
  in
  let point_reads=Atomic.make 0 in
  let offline_scans=Atomic.make 0 in
  let asset_change_armed = Atomic.make false in
  let asset_change_entered = Atomic.make false in
  let asset_change_release = Atomic.make false in
  let asset_more_entered = Atomic.make false in
  let asset_more_release = Atomic.make false in
  let asset_stale_failures = Atomic.make 0 in
  let asset_fresh_after_stale = Atomic.make 0 in
  let asset_stale_recovered = Atomic.make false in
  let asset_stale_target = Atomic.make None in
  let asset_stale_cursor = "offline-stale-target" in
  let asset_stale_retry_cursor = "offline-stale-target-retry" in
  let offline_demand = Atomic.make None in
  let media_listings=Atomic.make 0 in
  let coordination_registration=Atomic.make None in
  let coordination_release_entered = Atomic.make false in
  let coordination_release_allowed = Atomic.make true in
  let picker_returned = Atomic.make false in
  let host_closed=Atomic.make false in
  let status_other_scope:Service.asset_scope={scope with graph_id=uuid 901;graph_generation=2}in
  let status_focus_manager () =
    if durable_status<>Some `Background_ack then manager else
    let selected=if Atomic.get status_away then status_other_scope else scope in
    {manager with snapshot={manager.snapshot with selected_graph=Some selected.graph_id;
      resident_graphs=[scope.graph_id;status_other_scope.graph_id];resident_scopes=[scope;status_other_scope];
      startup={manager.snapshot.startup with graph_generation=selected.graph_generation;
        presentation_generation=Atomic.get status_presentation}}}in
  let coordination_baseline registration =
    let module C=Logseq_sync_pure_reducer.Core in
    let generation=Atomic.get graph_generation in
    let presentation=max generation(Atomic.get status_presentation) in
    let scope={scope with graph_generation=generation} in
    let limits=C.limits ~maximum_response_bytes:Worker_pure_data.maximum_response_bytes
      ~maximum_artifact_bytes:1048576 ~submission_batch_size:1 |> Result.get_ok in
    let config=C.config ~managed_sync_origin:scope.account.managed_sync_origin ~limits |> Result.get_ok in
    let state=C.initial config |> Result.get_ok |> C.state in
    let state={state with snapshot={state.snapshot with selected_graph=Some scope.graph_id;
      resident_graphs=[scope.graph_id];startup={state.snapshot.startup with
        account_generation=1;graph_generation=generation;presentation_generation=presentation}}} in
    let owner:Service.timeline_scope={startup={account_generation=1;presentation_generation=presentation};
      graph_id=scope.graph_id;graph_generation=generation} in
    let extra=durable_status=Some `Background_ack || (multi_graph && Atomic.get multi_b_admitted) in
    let selected_scope =
      if multi_graph then
        (if Atomic.get multi_selected_b then status_other_scope else scope)
      else if Atomic.get status_away then status_other_scope else scope in
    let owner=if extra then {owner with graph_id=selected_scope.graph_id;graph_generation=selected_scope.graph_generation}else owner in
    let extra_state={state with snapshot={state.snapshot with selected_graph=Some status_other_scope.graph_id;
      startup={state.snapshot.startup with graph_generation=2}}}in
    let sync:C.coordination_state={account=Some scope.account;desired_residents=(if Atomic.get host_closed then []else if extra then[scope.graph_id;status_other_scope.graph_id]else[scope.graph_id]);
      residents=(if Atomic.get host_closed then []else if extra then[scope,state;status_other_scope,extra_state]else[scope,state]);
      selected=(if Atomic.get host_closed then None else Some owner);deletion=None} in
    let physical:Logseq_db_worker.graph_state={graph_id=Some scope.graph_id;generation;phase=Graph_open;error=None} in
    Service.{registration;authority_user=None;
      limits={response_budget_bytes=Worker_pure_data.maximum_response_bytes;outbox_max_records=4096;outbox_max_bytes=8388608;
        change_max_items=4096;change_max_bytes=1048576;dispatcher_capacity=256;wire_batch_max_bytes=262144};
      baseline={version=Int64.of_int(presentation+(if Atomic.get host_closed then 1 else 0));
        presentation=Int64.of_int presentation;state={sync;residents=(if Atomic.get host_closed then []else if extra then
          [scope,physical;status_other_scope,{physical with graph_id=Some status_other_scope.graph_id;generation=2}]
          else[scope,physical])}}}
  in
  let host_fixture=fixture_host_handoffs ~lifetime:(uuid 98000)
    ~registered:(fun()->Atomic.get coordination_registration) ~baseline:coordination_baseline
    ~apply:(fun context change->match change with
      |change when (match change with Logseq_db_worker_pure_reducer.Core.Host_handoff.Close_graph graph->graph=scope.graph_id
         |Stop_connection->true|_->false)->
        Atomic.set host_closed true;
        if change=Logseq_db_worker_pure_reducer.Core.Host_handoff.Stop_connection then Atomic.set picker_returned true;
        let closed={manager with snapshot={manager.snapshot with selected_graph=None;
          resident_graphs=[];resident_scopes=[];
          startup={manager.snapshot.startup with awaiting_selection=true;graph_generation=2}}} in
        W.Request_context.emit context ~topic:Service.manager_topic(Service.Client_state_changed closed);
        Option.iter(fun registration->W.Request_context.emit context
          ~topic:(Journal_worker_ids.Worker.Push_topic.of_int 7)
          (Service.Coordination_updates[Coordination_snapshot(coordination_baseline registration)]))
          (Atomic.get coordination_registration);Ok()
      |_->Error "Unsupported host change in this UI fixture") in
  let durable_outcomes = Hashtbl.create 8 in
  let latest_error_manager = Atomic.make manager in
  let service =
    W.Service.create
      ~push_topic_count:9
      ~merge_push:Service.coalesce_push
      ~concurrency:
        (if check_capture_imports || Option.is_some detail_capture || check_media_change_ack || Option.is_some asset_change || Option.is_some durable_case
         then Concurrent { max_in_flight = 2 }
         else Serial)
      ~init:(fun context _ ->
        worker_context := Some context;
        W.Session_context.emit
          context
          ~topic:Service.manager_topic
          (Service.Client_state_changed manager);
        Ok ())
      ~handle:(fixture_observations
        ~asset_scope:(fun owner->if asset_change=Some `More then None else Some(fixture_scope manager owner.graph_id))
        ~asset_request:(function
          |Service.Coordination_asset_demand value->
            Atomic.incr typed_asset_demands;
            if asset_change=Some `More then Atomic.set offline_demand(Some value.consumer);
            if Option.is_some media_rows then List.iter(fun asset->Atomic.set demands
              ((value.consumer,asset.Logseq_db_types.Asset_descriptor.uuid)::Atomic.get demands))value.assets
          |Coordination_release_asset_demand _->Atomic.incr released_demands
          |_->())
        ~observed:(fun request->Atomic.incr detail_observes;
        match request with Service.Coordination_observe value->
          Atomic.set detail_observation_notice(Some{registration_id=value.registration;owner=value.owner;
            observation_id=value.observation_id;epoch=0L})|_->()) ~released:(fun _->Atomic.incr detail_releases) (fun context () request ->
        (match request with
         | Service.Coordination_mutation{intent;_}->
           Atomic.incr typed_status_mutations;
           Atomic.set typed_status_intents(intent::Atomic.get typed_status_intents)
         | Coordination_confirm _->
           Atomic.incr typed_status_confirms;
           Atomic.set status_confirm_entered true;
           while not(Atomic.get status_confirm_release) do
             Eio.Time.Mono.sleep(W.Request_context.clock context)0.001 done
         | Coordination_acknowledge_mutation _->Atomic.incr typed_status_acks
         | Coordination_query{read=Read.Read_query(_,Read.Block_summary _);_}->Atomic.incr status_summary_queries
         | _->());
        if (match request with Service.Coordination_acknowledge_mutation _->
          (durable_case=Some `Ack_failed || durable_case=Some `Reconfirm_failed || durable_case=Some `Background_ack || capture_case=Some `Ack_failed) && Atomic.get typed_status_acks=1|_->false)
        then (
          if durable_status=Some `Reconfirm_failed then (
            Atomic.set status_presentation 3;
            let current={manager with snapshot={manager.snapshot with startup={manager.snapshot.startup with presentation_generation=3}}}in
            W.Request_context.emit context ~topic:Service.manager_topic(Service.Client_state_changed current);
            W.Request_context.emit context ~topic:(Journal_worker_ids.Worker.Push_topic.of_int 7)
              (Service.Coordination_updates[Service.Coordination_snapshot
                (coordination_baseline(Option.get(Atomic.get coordination_registration)))]));
          if durable_status=Some `Background_ack then (
            Atomic.set status_away true;Atomic.set status_presentation 3;
            W.Request_context.emit context ~topic:Service.manager_topic(Service.Client_state_changed(status_focus_manager()));
            W.Request_context.emit context ~topic:(Journal_worker_ids.Worker.Push_topic.of_int 7)
              (Service.Coordination_updates[Service.Coordination_snapshot
                (coordination_baseline(Option.get(Atomic.get coordination_registration)))]));
          Error "Fixture acknowledgement failed after UI application") else
        let module Wire=Logseq_db_worker_contract.Worker_pure_mutation in
        let cached=match request with
          | Service.Coordination_mutation{request_id;intent;_} ->
            Option.map(fun outcome->Service.Coordination_mutation_result{request_id;outcome})
              (Hashtbl.find_opt durable_outcomes (Wire.encode intent))
          | Coordination_acknowledge_mutation{request_id;intent;original;_}->
            (match Hashtbl.find_opt durable_outcomes (Wire.encode intent),original with
             | Some(Wire.Rejected _),None->()
             | Some(Committed point),Some(g,b,a)->
               Alcotest.(check bool) "ACK uses original proof" true
                 ((g,b,a)=(point.generation,point.before,point.after))
             | _->failwith "ACK without known settled proof");
            Some(Service.Coordination_mutation_acknowledged{request_id})
          | _->None in
        match cached with Some response->Ok response|None->
        let fail_this_media_read=ref false and fail_this_media_listing=ref false in
        (match request with
         | Service.Coordination_query{read=Read.Read_query(_,(Read.Outline_block _|Read.Page _));_}->
           Atomic.incr point_reads
         | _->());
        (match request with
         | Service.Coordination_query{read=Read.Read_query(_,Read.Assets{recursive=false;_});_}->
           Atomic.incr media_listings
         | Service.Coordination_query{read=Read.Read_query(_,Read.Assets{recursive=true;_});_}->
           Atomic.incr offline_scans
         | _->());
        (match request with
         | Service.Coordination_query{read=Read.Read_query(_,Read.Outline_block{uuid=block;_});_}
           when check_media_change_ack && G.Uuid.equal block (uuid 1) ->
           if Atomic.compare_and_set hold_changed_media_fact true false then (
             Atomic.set changed_media_fact_entered true;
             fail_this_media_read:=media_change_failure;
             while not(Atomic.get changed_media_fact_release) do
               Eio.Time.Mono.sleep(W.Request_context.clock context)0.001 done;
             if media_change_retire then Atomic.set hold_failed_media_recovery true)
           else if Atomic.compare_and_set hold_failed_media_recovery true false then (
             Atomic.set failed_media_recovery_entered true;
             while not(Atomic.get failed_media_recovery_release) do
               Eio.Time.Mono.sleep(W.Request_context.clock context)0.001 done)
           else if Atomic.get changed_media_fact_entered then Atomic.incr changed_other_fact_completed
         | Service.Coordination_query{read=Read.Read_query(_,Read.Assets{recursive=false;roots=[root];_});_}
           when media_change_descendant && G.Uuid.equal root(uuid 1)
             && Atomic.compare_and_set hold_media_descendant true false ->
           Atomic.set media_descendant_entered true;
           fail_this_media_listing:=media_descendant_failure;
           while not(Atomic.get media_descendant_release) do
             Eio.Time.Mono.sleep(W.Request_context.clock context)0.001 done
         | _->());
        (match request with
         | Service.Coordination_query{read=Read.Read_query(_,Read.Assets{recursive=true;after=cursor;_});_}
           when Atomic.get asset_change_armed
             && (match asset_change with
                 | Some (`Stale | `Stale_exhausted) -> false
                 | _ -> true) ->
           (match cursor with
            | None ->
              Atomic.set asset_change_entered true;
              while not(Atomic.get asset_change_release) do
                Eio.Time.Mono.sleep(W.Request_context.clock context)0.001 done
            | Some _ ->
              Atomic.set asset_more_entered true;
              while not(Atomic.get asset_more_release) do
                Eio.Time.Mono.sleep(W.Request_context.clock context)0.001 done)
         | _ -> ());
        let fixture_error code message=match Logseq_db_worker.Error.code_of_string code with
          |Some code->Read.Db_error(Logseq_db_worker.Error.create ~code ~message ~details:[]|>Result.get_ok)
          |None->Read.Service_failed(code^": "^message)in
        let sample : type a. confirmation:bool -> Read.read_budget -> a Read.query -> (a,Read.error)result =
          fun ~confirmation budget query->
          let module F=Read.For_worker in
          let owner=F.read_budget_owner budget in
          let limit=F.read_budget_maximum_items budget in
          let cursor=fixture_read_cursor budget query in
          let next cursor=Option.map(fun cursor->F.continuation ~owner ~budget ~key:(Read.query_key budget query) ~cursor)cursor in
          let child_items parent =
            match parent with
            | parent when Option.is_some detail_capture ->
              let existing =
                if G.Uuid.equal parent (uuid 1)
                then (
                  let value = timeline_block 1 in
                  [ { Worker_pure_data.value = { value with block = { value.block with parent } }
                    ; revision = "child"
                    }
                  ])
                else []
              in
              (existing
                    @ List.filter_map
                        (fun (owner, (root : Worker_pure_data.block_tree)) ->
                           if not (G.Uuid.equal owner parent)
                           then None
                           else (
                             let value = timeline_block 0 in
                             Some
                               { Worker_pure_data.value =
                                   { value with
                                     block =
                                       { value.block with
                                         uuid = root.uuid
                                       ; title = root.title
                                       ; parent
                                       ; order = "999"
                                       }
                                   }
                               ; revision = "appended"
                               }))
                        (Atomic.get detail_captures), None)
            | parent
              when Atomic.get detail_fixture && G.Uuid.equal parent (uuid 1) ->
              if check_copy && Atomic.get detail_initial_limit = None
              then Atomic.set detail_initial_limit (Some limit);
              let value = timeline_block 1 in
              (List.init
                      (if check_detail_wait then 2 else 1)
                      (fun i ->
                       let value = if i = 0 then value else timeline_block 2 in
                       { Worker_pure_data.value = { value with block = { value.block with parent } }
                       ; revision = "child"
                         }), None)
            | parent ->
              if Atomic.get detail_fixture && (check_detail_discovery || check_detail_wait) && G.Uuid.equal parent (uuid 2)
              then Atomic.set discovery_reads (limit :: Atomic.get discovery_reads);
              if Atomic.get detail_fixture && check_detail_wait && G.Uuid.equal parent (uuid 2) && cursor <> None then
                while not (Atomic.get detail_wait_release) do
                  Eio.Time.Mono.sleep (W.Request_context.clock context) 0.001
                done;
              ((if G.Uuid.equal parent favorites_page.uuid
                     then List.init 65 favorite_membership
                     else if Atomic.get detail_fixture && check_detail_wait && cursor = None
                          && (G.Uuid.equal parent (uuid 2) || G.Uuid.equal parent (uuid 3))
                     then (
                       let value = timeline_block (if G.Uuid.equal parent (uuid 2) then 63 else 64) in
                       [ { Worker_pure_data.value = { value with block = { value.block with parent } }
                         ; revision = "child-first-page"
                         }
                       ])
                     else []), (if Atomic.get detail_fixture && check_detail_wait && cursor = None
                        && (G.Uuid.equal parent (uuid 2) || G.Uuid.equal parent (uuid 3))
                     then Some (G.Cursor.of_string "later-child-page" |> Result.get_ok)
                     else None))
          in
          match query with
          |Read.Block_summary{block;_} when confirmation && durable_status=Some `Absence->
            Ok(F.block_summary ~lookup:(Worker_pure_data.V2_missing_block{uuid=block;revision="missing"})
              ~page:None ~items:[] ~next:None ~scope_revision:"children"
              ~generation:"generation:v1:1:1" ~projection_revision:"projection:v1:1")
            | Read.Task_statuses _ ->
              (Ok(F.task_status_catalog ~property_uuid:(Some (uuid 90001)) ~default_status:(if task_default_status then Some (status_uuid "todo") else None) ~items:(List.map snd status_definitions) ~next:(next (None))))
            | Read.Task_status_definitions statuses ->
              Ok
                (List.map
                   (fun uuid ->
                      List.find_map
                        (fun (_, (d : G.task_status_definition)) ->
                           if G.Uuid.equal uuid d.uuid then Some d else None)
                        status_definitions)
                   statuses)
            | Read.Graph_info ->
              Atomic.incr graph_info_queries;
              (Ok(F.graph_info ~graph_uuid:(if multi_graph && Atomic.get multi_selected_b then uuid 901 else uuid 900) ~graph_name:("Fixture") ~schema:({ major = 65; minor = 33 }) ~admission_facts:([]) ~journal_title_format:(None) ~limits:({ response_budget_bytes = Worker_pure_data.maximum_response_bytes
                    ; outbox_max_records = 4096
                    ; outbox_max_bytes = 8388608
                    ; change_max_items = 4096
                    ; change_max_bytes = 1048576
                    ; dispatcher_capacity = 256
                    ; wire_batch_max_bytes = 262144
                    }) ~generation:("g") ~projection_revision:("p")))
            | Read.Timeline_read {query=(Read.Timeline.Dates _ as timeline);_} ->
              Atomic.set feed_queried true;
              let _ = Atomic.fetch_and_add calendar_feed_reads 1 in
              if Atomic.get calendar_refresh_pending then (
                while not (Atomic.get calendar_feed_release) do Unix.sleepf 0.001 done;
                (Error(fixture_error ("FixtureCalendarRefresh") ("Calendar refresh fixture failed"))))
              else Ok (Ok (fixture_timeline_packet budget timeline
                ~items:[ Worker_pure_data.{ page; journal_day = 20260901; revision = "p" } ] ~next:None))
            | Read.Timeline_read {query=(Read.Timeline.Roots _ as timeline);_} ->
              let _ = Atomic.fetch_and_add root_feed_reads 1 in
              let count = Option.value media_rows ~default:timeline_rows in
              let offset = match cursor with None -> 0 | Some value -> int_of_string (G.Cursor.to_string value) in
              if check_initial_feed && offset > 0 then (
                Atomic.set initial_feed_continuation true;
                while not (Atomic.get initial_feed_release) do
                  Eio.Time.Mono.sleep (W.Request_context.clock context) 0.001
                done);
              let limit = if check_initial_feed && offset = 0 then 1 else limit in
              let length = max 0 (min limit (count - offset)) in
              Ok (Ok (fixture_timeline_packet budget timeline
                ~items:(List.init length (fun index ->
                  { Worker_pure_data.value = timeline_block (offset + index)
                  ; revision = status_revision ()
                  ; depth = 0
                  ; parent = page.uuid }))
                ~next:(if offset + length < count then Some (string_of_int (offset + length)) else None)))
            | Read.Timeline_read {query=(Read.Timeline.Preview_children {parent;_} as timeline);_} ->
              let items, next = child_items parent in
              Ok (Ok (fixture_timeline_packet budget timeline ~items
                ~next:(Option.map G.Cursor.to_string next)))
            | Read.Timeline_check receipts -> Ok (fixture_timeline_check budget receipts)
            | Read.Journals _ ->
              Ok (F.slice ~items:[ Worker_pure_data.{ page; journal_day = 20260901; revision = "p" } ]
                ~next:(next None))
            | Read.Changes {generation;after} ->
              Atomic.incr change_pull_reads;
              (Ok(F.change_batch ~change_owner:owner ~generation:(generation) ~from_exclusive:(after) ~through:("p2") ~next:(None) ~windows:([ { id = "p2"
                      ; predecessor = "p"
                      ; successor = "p2"
                      ; block_uuids =
                          (if check_timeline_metadata then [ creator ]
                           else if Option.is_some asset_change then [] else if Atomic.get media_metadata_changed
                           then [ uuid 20000 ]
                           else [if check_point_read_owner then uuid 1 else uuid 2])
                      ; page_uuids = []
                      ; structure_interests = (if Option.is_some asset_change
                          then [Worker_pure_data.V2_page_tree_interest page.uuid] else [])
                      }
                    ])))
            | Read.Outline_block { uuid=block; _ } ->
              if block=uuid 1 && Atomic.exchange detail_observed_failure false then (Error(fixture_error (Logseq_db_worker.Error.code_string Storage_busy) ("Observation sample failed")))
              else if Atomic.get detail_observed_missing && block=uuid 1 then
                Ok(Worker_pure_data.V2_missing_block{uuid=block;revision="observed-missing"})
              else if !fail_this_media_read then (Error(fixture_error ("FixtureReadFailure") ("Synthetic Media dependency read failed")))
              else Ok
                (match
                   List.find_opt
                     (fun (parent, (root : Worker_pure_data.block_tree)) ->
                        let _ = parent in
                        G.Uuid.equal root.uuid block)
                     (Atomic.get detail_captures)
                 with
                 | Some (parent, root) ->
                   let value = timeline_block 0 in
                   Worker_pure_data.V2_present_block
                     { value =
                         { value with
                           block =
                             { value.block with
                               uuid = root.uuid
                             ; title = root.title
                             ; parent
                             ; order = "999"
                             }
                         }
                     ; revision = "appended"
                     }
                 | None ->
                   (match List.find_index (G.Uuid.equal block) roots with
                    | Some n ->
                      Worker_pure_data.V2_present_block { value = timeline_block n; revision =
                        (if n=0 && Atomic.get detail_observed_title then "observed-root-1" else status_revision ()) }
                    | None -> Worker_pure_data.V2_missing_block { uuid = block; revision = "p" }))
            | Read.Block_summary{block;_} when
                List.exists(fun(_, (root:Worker_pure_data.block_tree))->root.uuid=block)(Atomic.get detail_captures) ->
              let parent,root=List.find(fun(_, (root:Worker_pure_data.block_tree))->root.uuid=block)(Atomic.get detail_captures) in
              let value=timeline_block 0 in
              let value={value with block={value.block with uuid=root.uuid;title=root.title;parent;order="999"}} in
              (Ok(F.block_summary ~lookup:(Worker_pure_data.V2_present_block{value;revision="appended"}) ~page:(Some(Worker_pure_data.V2_present_page{page;revision="p"})) ~items:([]) ~next:(next (None)) ~scope_revision:("child-children") ~generation:(if confirmation then Printf.sprintf "generation:v1:1:%d"(Atomic.get graph_generation) else ("generation:v1:1:1")) ~projection_revision:(if confirmation then "projection:v1:1" else ("projection:v1:1"))))
            | Read.Block_summary{block;_} when Option.is_some delete_scenario ->
              let present=durable_delete=Some `Conflict || durable_delete=Some `Reappeared in
              let value=timeline_block 0 in
              let value=if durable_delete=Some `Reappeared then
                {value with block={value.block with title="Reappeared after deletion"}} else value in
              (Ok(F.block_summary ~lookup:((if present then Worker_pure_data.V2_present_block{value;revision="canonical-current"}
                else Worker_pure_data.V2_missing_block{uuid=block;revision="deleted"})) ~page:((if present then Some(Worker_pure_data.V2_present_page{page;revision="p"}) else None)) ~items:([]) ~next:(next (None)) ~scope_revision:("children") ~generation:(if confirmation then Printf.sprintf "generation:v1:1:%d"(Atomic.get graph_generation) else ("generation:v1:1:1")) ~projection_revision:(if confirmation then "projection:v1:1" else ((if durable_delete=Some `Reappeared then "projection:v1:2" else "projection:v1:1")))))
            | Read.Block_summary { block; _ } when Option.is_some status_scenario ->
              let paged=durable_status=Some `Paged in
              if paged && Option.is_some cursor then (
                Atomic.set status_more_entered true;
                while not(Atomic.get status_more_release) do
                  Eio.Time.Mono.sleep(W.Request_context.clock context)0.001 done);
              let child n : Worker_pure_data.child_member =
                let value=timeline_block n in
                {value={value with block={value.block with uuid=uuid(9100+n);parent=block;title="Canonical child "^string_of_int n}};
                 revision="child"} in
              let n = List.find_index (G.Uuid.equal block) roots |> Option.get in
              (Ok(F.block_summary ~lookup:(Worker_pure_data.V2_present_block { value = timeline_block n; revision = status_revision () }) ~page:(Some (Worker_pure_data.V2_present_page { page; revision = "p" })) ~items:((if paged then [child(if cursor=None then 0 else 1)] else [])) ~next:(next ((if paged && cursor=None then Some(G.Cursor.of_string "status-confirmation-more" |> Result.get_ok) else None))) ~scope_revision:("children") ~generation:(if confirmation then Printf.sprintf "generation:v1:1:%d"(Atomic.get graph_generation) else ((if paged then "generation:v1:1:1" else "g"))) ~projection_revision:(if confirmation then "projection:v1:1" else ((if paged then "projection:v1:1" else "p2")))))
            | Read.Block_summary { block; _ } when check_capture_imports ->
              let root = Atomic.get capture_root |> Option.get in
              let page = Atomic.get capture_page |> Option.get in
              Alcotest.(check string)
                "capture summary queries committed UUID"
                (G.Uuid.to_string root.uuid)
                (G.Uuid.to_string block);
              let value = timeline_block 0 in
              (Ok(F.block_summary ~lookup:(Worker_pure_data.V2_present_block
                      { value =
                          { value with
                            block =
                              { value.block with
                                uuid = root.uuid
                              ; title = root.title
                              ; parent = page.uuid
                              ; page = page.uuid
                              }
                          ; rendered_page_title = page.title
                          }
                      ; revision = "captured"
                      }) ~page:(Some (Worker_pure_data.V2_present_page { page; revision = "p" })) ~items:((if capture_case=Some `Paged then
                    [{Worker_pure_data.value={value with block={value.block with uuid=uuid 94322;
                        title="Canonical child";parent=root.uuid;page=page.uuid}};revision="child"}]
                    else [])) ~next:(next ((if capture_case=Some `Paged
                    then Some(G.Cursor.of_string "capture-more" |> Result.get_ok) else None))) ~scope_revision:("children") ~generation:(if confirmation then Printf.sprintf "generation:v1:1:%d"(Atomic.get graph_generation) else ("g")) ~projection_revision:(if confirmation then "projection:v1:1" else ("p2"))))
            | Read.Page { uuid = requested; _ } when check_timeline_metadata && G.Uuid.equal requested creator ->
              let title =
                if Atomic.get updated_block then (
                  Atomic.set creator_refresh_started true;
                  while not (Atomic.get creator_release) do
                    Eio.Time.Mono.sleep (W.Request_context.clock context) 0.001
                  done;
                  "Mei")
                else "Lin"
              in
              let creator = { page with uuid = creator; name = String.lowercase_ascii title; title; kind = Ordinary_page } in
              Ok (Worker_pure_data.V2_present_page { page = creator; revision = title })
            | Read.Page { uuid = requested; _ } ->
              let known =
                if G.Uuid.equal requested page.uuid
                then Some page
                else if G.Uuid.equal requested favorites_page.uuid
                then Some favorites_page
                else
                  List.find_map
                    (fun n ->
                       if n mod 2 = 0 && G.Uuid.equal requested (favorite_target_uuid n)
                       then Some (favorite_page n)
                       else None)
                    (List.init 65 Fun.id)
              in
              let capture_day =
                if not check_capture_imports
                then None
                else (
                  try
                    Scanf.sscanf
                      (G.Uuid.to_string requested)
                      "00000001-%4d-%4d-0000-000000000000%!"
                      (fun year month_day ->
                         let month = month_day / 100
                         and day = month_day mod 100 in
                         let leap =
                           year mod 4 = 0 && (year mod 100 <> 0 || year mod 400 = 0)
                         in
                         let maximum_day =
                           match month with
                           | 2 -> if leap then 29 else 28
                           | 4 | 6 | 9 | 11 -> 30
                           | 1 | 3 | 5 | 7 | 8 | 10 | 12 -> 31
                           | _ -> 0
                         in
                         if
                           year > 0
                           && day >= 1
                           && day <= maximum_day
                           && G.Uuid.to_string requested
                              = Printf.sprintf
                                  "00000001-%04d-%04d-0000-000000000000"
                                  year
                                  month_day
                         then Some ((year * 10000) + month_day)
                         else None)
                  with
                  | Scanf.Scan_failure _ | End_of_file | Failure _ -> None)
              in
              let known =
                match known, capture_day with
                | Some _, _ -> known
                | None, Some journal_day ->
                  let name = Printf.sprintf "%08d" journal_day in
                  let captured =
                    { page with
                      uuid = requested
                    ; name
                    ; title = name
                    ; kind = Journal_page { journal_day }
                    }
                  in
                  Atomic.set capture_page (Some captured);
                  Some captured
                | None, None -> None
              in
              Ok
                (match known with
                 | Some page -> Worker_pure_data.V2_present_page { page; revision = "p" }
                 | None -> Worker_pure_data.V2_missing_page { uuid = requested; revision = "p" })
            | Read.Child_members { parent; _ } ->
              let items, after = child_items parent in
              Ok (F.children ~parent ~revision_scope:(Worker_pure_data.V2_children_revision parent)
                ~scope_revision:"children" ~items ~next:(next after))
            | Read.Favorites _ ->
              let offset =
                match cursor with
                | None -> 0
                | Some cursor -> int_of_string (G.Cursor.to_string cursor)
              in
              let items =
                favorite_items ()
                |> List.filteri (fun n _ -> n >= offset && n < offset + limit)
              in
              let through = offset + List.length items in
              (Ok(F.favorites ~favorites_page:(Some favorites_page.uuid) ~generation:("g") ~projection_revision:("p") ~items:(items) ~next:(next ((if through < 65
                     then
                       Some (G.Cursor.of_string (string_of_int through) |> Result.get_ok)
                     else None)))))
            | Read.Assets { roots; recursive; _ }
              when recursive && Atomic.get asset_change_armed && asset_change = Some `Failure ->
              let _ = roots,cursor in
              (Error(fixture_error ("FixtureReadFailure") ("Synthetic offline listing failed")))
            | Read.Assets { roots; recursive=true; after; _ }
              when Atomic.get asset_change_armed
                   && (asset_change = Some `Stale || asset_change = Some `Stale_exhausted) ->
              let module A = Logseq_db_types.Asset_descriptor in
              let descriptor n =
                A.create ~uuid:(uuid n) ~source:(Managed None)
                  ~current_checksum:None ~size:None ~dimensions:None
                |> Result.get_ok
              in
              let roots_key = String.concat "," (List.map G.Uuid.to_string roots) in
              let target () = Atomic.get asset_stale_target in
              let listing items next_cursor =
                Ok
                  (F.asset_listing ~generation:("g") ~projection_revision:("p")
                     ~items
                     ~next:
                       (next
                          (Option.map
                             (fun value -> G.Cursor.of_string value |> Result.get_ok)
                             next_cursor)))
              in
              let cursor_is expected =
                match cursor with
                | Some value -> G.Cursor.to_string value = expected
                | None -> false
              in
              (match after with
               | None when target () = None ->
                 Atomic.set asset_stale_target (Some roots_key);
                 listing [ descriptor 99000 ] (Some asset_stale_cursor)
               | None when target () = Some roots_key ->
                 let retry = Atomic.get asset_stale_failures > 0 in
                 if retry then Atomic.incr asset_fresh_after_stale;
                 listing [ descriptor 99000 ]
                   (Some
                      (if retry
                       then asset_stale_retry_cursor
                       else asset_stale_cursor))
               | Some _
                 when target () = Some roots_key
                      && cursor_is asset_stale_cursor ->
                 Atomic.incr asset_stale_failures;
                 Error
                   (Read.Stale_read
                      "The read continuation is no longer current.")
               | Some _
                 when target () = Some roots_key
                      && cursor_is asset_stale_retry_cursor ->
                 if
                   asset_change = Some `Stale
                   && Atomic.get asset_fresh_after_stale = 1
                 then (
                   Atomic.set asset_stale_recovered true;
                   listing [ descriptor 99001 ] None)
                 else (
                   Atomic.incr asset_stale_failures;
                   Error
                     (Read.Stale_read
                        "The read continuation is no longer current."))
               | _ -> listing [] None)
            | Read.Assets { recursive=true;after=None;_ }
              when Atomic.get asset_change_armed && asset_change=Some `More ->
              let module A=Logseq_db_types.Asset_descriptor in
              (Ok(F.asset_listing ~generation:("g") ~projection_revision:("p") ~items:([A.create ~uuid:(uuid 99000) ~source:(Managed None)
                  ~current_checksum:None ~size:None ~dimensions:None |> Result.get_ok]) ~next:(next (Some(G.Cursor.of_string "offline-next" |> Result.get_ok)))))
            | Read.Assets { roots; _ } ->
              if !fail_this_media_listing || (Atomic.get fail_media_listings && List.exists(G.Uuid.equal(uuid 1))roots) then (
                Atomic.set fail_media_listings false;
                (Error(fixture_error ("FixtureReadFailure") ("Synthetic Media listing failed"))))
              else (
              Atomic.set queried (List.rev_append roots (Atomic.get queried));
              (Ok(F.asset_listing ~generation:("g") ~projection_revision:("p") ~items:((if check_ios_capture || Option.is_some media_rows
                     then
                       let module A = Logseq_db_types.Asset_descriptor in
                       [ A.create
                           ~uuid:
                             (uuid
                                (if shared_media
                                 then 20000
                                 else
                                   20000
                                   + Option.value
                                       (List.find_index
                                          (G.Uuid.equal (List.hd roots))
                                          (List.init 65 (fun n -> uuid (n + 1))))
                                       ~default:0))
                           ~source:
                             (Managed
                                (Some
                                   (A.version
                                      ~checksum:
                                        (String.make 64 (Atomic.get media_checksum))
                                      ~file_type:"png"
                                    |> Result.get_ok)))
                           ~current_checksum:None
                           ~size:None
                           ~dimensions:(Some (120, 80))
                         |> Result.get_ok
                       ]
                     else [])) ~next:(next (None)))))
            |_->Error(Read.Service_failed "Unused fixture query")
        in
        match request with
        | Coordination_recover_import_inputs{registration;owner;request_id;after;maximum_items;maximum_bytes} when check_import_recovery->
          Atomic.incr source_reads;
          let module R=Logseq_db_types.Asset_import.Recovery in
          let rows=(if Atomic.get source_reviewed then []else[source_fixture_item owner 20100 true])
            @[source_fixture_item owner 20101 false] in
          let items=List.filter(fun(row:R.item)->row.sequence>Option.value after ~default:0L)rows |> List.take maximum_items in
          let page:R.page={items;next=None} in
          if R.page_encoded_bytes page>maximum_bytes then Error "Source fixture byte budget" else
          Ok(Service.Coordination_import_inputs_recovered{registration;owner;request_id;page})
        | Coordination_acknowledge_import_input{registration;owner;request_id;input;prepared} when check_import_recovery->
          let original=source_fixture_item owner 20100 true in
          if original.input<>input || original.prepared<>Some prepared then Error "Source fixture rejected changed original proof" else (
            Atomic.incr source_acks;Atomic.set source_reviewed true;
            Ok(Service.Coordination_import_input_acknowledged{registration;owner;request_id}))
        | Coordination_confirm_import_input{registration;owner;request_id;input=_}
          when Option.is_some asset_draft_surface ->
          Ok(Service.Coordination_import_input_confirmed{registration;owner;request_id;input=None})
        | Coordination_prepare_host_change _ when multi_graph ->
          Atomic.set multi_host_requested true;
          host_fixture context request
        | Coordination_prepare_host_change _ | Coordination_apply_host_change _ | Coordination_confirm_host_change _ ->host_fixture context request
        | Coordination_finalize_asset_demand _ | Coordination_finalize_observation _ | Coordination_quiesce_writers _ | Coordination_recover_import_inputs _ | Coordination_confirm_import_input _ | Coordination_acknowledge_import_input _ | Coordination_asset_demand _ | Coordination_release_asset_demand _ -> Error "Unused typed asset fixture command"
        | Register_coordination registration ->
          Atomic.set coordination_registration(Some registration);
          Ok(Service.Coordination_registered(coordination_baseline registration))
        | Release_coordination registration ->
          Atomic.set coordination_release_entered true;
          while not (Atomic.get coordination_release_allowed) do
            Eio.Time.Mono.sleep (W.Request_context.clock context) 0.001
          done;
          (match Atomic.get coordination_registration with Some id when id<=registration->
            Atomic.set coordination_registration None|_->());
          Ok(Service.Coordination_released registration)
        | Coordination_observe _ | Coordination_refresh_observation _ | Coordination_release_observation _ ->
          Error "Observation is not used by this fixture"
        | Coordination_recover_mutations {request_id;after;maximum_items;maximum_bytes;_}
          when check_pending_changes ->
          Atomic.incr pending_change_reads;
          let offset=match after with None->0|Some value->Int64.to_int value in
          let count=min maximum_items (21-offset) in
          let items=Rrbvec.init count (fun index ->
            let mutation_id=uuid (20000+offset+index) in
            let intent=Wire.create_mutation ~mutation_id ~origin:(Uri.of_string "https://example.invalid")
              ~user:"fixture" ~graph:(uuid 900)
              (Wire.Save_block {block=uuid 1;title="Never replay recovery";
                preconditions={blocks=[uuid 1,"block-detail-1"];pages=[];scopes=[]}})
              |> Result.get_ok in
            Wire.{intent=Wire.Mutation_intent intent;outcome=Unknown}) in
          let page=Wire.{items;next=(if offset+count<21 then Some(Int64.of_int(offset+count)) else None)} in
          if Wire.recovery_page_bytes page>maximum_bytes then Error "Fixture recovery byte budget"
          else Ok(Service.Coordination_mutations_recovered{request_id;page})
        | Coordination_recover_mutations _ | Coordination_acknowledge_mutation _ -> Error "Unused durable coordination fixture"
        | Service.Inspect_local_copy _ | Service.Delete_local_copy _ -> Error "Unused fixture local-copy query"
        | Service.Get_timeline_unread _ -> Ok (Service.Timeline_unread Rrbvec.empty)
        | Service.Get_graph_state_at s when multi_graph ->
          Ok (Service.Graph_state { generation = s.graph_generation; graph_id = Some s.graph_id; phase = Graph_open; error = None })
        | Service.Get_graph_state | Get_graph_state_at _ ->
          Option.iter(fun registration->W.Request_context.emit context
            ~topic:(Journal_worker_ids.Worker.Push_topic.of_int 7)
            (Service.Coordination_updates[Service.Coordination_snapshot(coordination_baseline registration)]))
            (Atomic.get coordination_registration);
          if Atomic.get import_probe then Atomic.set import_probed true;
          if Atomic.exchange publish_block false
          then (
            Atomic.set updated_block true;
            W.Request_context.emit
              context
              ~topic:Service.invalidation_topic
              (Service.Graph_pushes [scope, Worker_pure_data.Changes_available {generation="g";through="p2"}]));
          List.iter
            (fun notice ->
               Atomic.incr media_delivered;
               W.Request_context.emit
                 context
                 ~topic:Service.asset_topic
                 (Service.Asset_notice (scope, notice)))
            (Atomic.exchange media_notices []);
          let sync_phase = Atomic.exchange publish_phase None in
          let error = Atomic.exchange publish_error None in
          let attention = Atomic.exchange publish_attention None in
          let manager = if check_error_control || capture_case=Some `Reopen_pending then Atomic.get latest_error_manager else manager in
          if sync_phase <> None || error <> None
             || (capture_case<>Some `Reopen_pending && Atomic.get graph_generation <> manager.snapshot.startup.graph_generation)
          then (
            if check_error_control && Atomic.exchange publish_graph_first false then
              W.Request_context.emit context ~topic:Service.graph_state_topic
                (Service.Graph_state_changed
                   { generation = Atomic.get graph_generation; graph_id = Some (uuid 900)
                   ; phase = Graph_open; error = None });
            let next =
                 { manager with
                   snapshot =
                     { manager.snapshot with
                       sync_phase = Option.value sync_phase ~default:Service.Current
                     ; last_error_attention = Option.value attention ~default:None
                     ; last_error = Option.value error ~default:None
                     ; resident_scopes=(if check_copy || single_graph_shape then [] else [{scope with graph_generation=Atomic.get graph_generation}])
                     ; startup = { manager.snapshot.startup with
                         graph_generation = Atomic.get graph_generation }
                     }
                 } in
            if check_error_control then Atomic.set latest_error_manager next;
            W.Request_context.emit
              context
              ~topic:Service.manager_topic
              (Service.Client_state_changed next));
          if Atomic.exchange publish_delayed_graph false then
            W.Request_context.emit context ~topic:Service.graph_state_topic
              (Service.Graph_state_changed
                {generation=Atomic.get graph_generation;graph_id=Some(uuid 900);
                 phase=Graph_open;error=None});
          let closed=capture_case=Some `Reopen_pending && Atomic.get host_closed in
          let focused=
            if multi_graph then (if Atomic.get multi_selected_b then status_other_scope else scope)
            else if durable_status=Some `Background_ack && Atomic.get status_away then status_other_scope else scope in
          Ok
            (Service.Graph_state
               { generation = (if durable_status=Some `Background_ack || multi_graph then focused.graph_generation else Option.value (Atomic.get reported_graph_generation)
                   ~default:(if closed then manager.snapshot.startup.graph_generation else Atomic.get graph_generation))
               ; graph_id = (if closed then None else Some focused.graph_id)
               ; phase = (if closed then Graph_closed else Graph_open)
               ; error = None
               })
        | Asset_command { command = Replace_asset_demand {consumer;_};_ }
          when asset_change = Some `More ->
          Atomic.set offline_demand (Some consumer);
          Ok Service.Client_command_completed
        | Asset_command { command = Replace_asset_demand { consumer; assets; _ }; _ }
          when Option.is_some media_rows ->
          List.iter
            (fun asset ->
               Atomic.set
                 demands
                 ((consumer, asset.Logseq_db_types.Asset_descriptor.uuid)
                  :: Atomic.get demands))
            assets;
          Ok Service.Client_command_completed
        | Asset_command { command = Release_asset_demand _; _ } ->
          Atomic.incr released_demands;
          Ok Service.Client_command_completed
        | Asset_command { command = Retry_asset _; _ } | Asset_command_at(_,Retry_asset _) when Option.is_some media_rows ->
          Atomic.incr retries;
          Ok Service.Client_command_completed
        | Acquire_asset_file _ when Option.is_some media_rows ->
          let lease = Atomic.fetch_and_add acquire_entered 1 + 1 in
          while not (Atomic.get acquire_release) do
            Eio.Time.Mono.sleep (W.Request_context.clock context) 0.001
          done;
          Ok
            (Service.Asset_file
               (Some (Printf.sprintf "fixture-lease-%d" lease, "/tmp/targeted-media.png")))
        | Release_asset_file _ ->
          Atomic.incr released_files;
          Ok Service.Client_command_completed
        | Client_command Return_to_graph_picker when check_copy ->
          Atomic.set picker_returned true;
          W.Request_context.emit context ~topic:Service.manager_topic
            (Service.Client_state_changed
               { manager with snapshot =
                   { manager.snapshot with selected_graph = None;
                     resident_graphs = []; resident_scopes = [];
                     startup = { manager.snapshot.startup with awaiting_selection = true } } });
          Ok Service.Client_command_completed
        | Client_command (Configure_resident_graphs _) when multi_graph ->
          Ok Service.Client_command_completed
        | Client_command (Focus_resident_graph id) when multi_graph ->
          let selected_scope =
            if G.Uuid.equal id status_other_scope.graph_id then status_other_scope else scope in
          let next =
            { manager with snapshot = { manager.snapshot with
                selected_graph = Some id;
                resident_graphs = [ scope.graph_id; status_other_scope.graph_id ];
                resident_scopes = [ scope; status_other_scope ];
                startup = { manager.snapshot.startup with
                    graph_generation = selected_scope.graph_generation } } } in
          Atomic.set multi_selected_b (G.Uuid.equal id status_other_scope.graph_id);
          Atomic.set multi_b_admitted true;
          W.Request_context.emit context ~topic:Service.manager_topic
            (Service.Client_state_changed next);
          W.Request_context.emit context ~topic:Service.graph_state_topic
            (Service.Graph_state_changed
               { generation = selected_scope.graph_generation; graph_id = Some id;
                 phase = Graph_open; error = None });
          Option.iter (fun registration -> W.Request_context.emit context
            ~topic:(Journal_worker_ids.Worker.Push_topic.of_int 7)
            (Service.Coordination_updates [ Service.Coordination_snapshot
                (coordination_baseline registration) ]))
            (Atomic.get coordination_registration);
          Ok Service.Client_command_completed
        | Client_command _ | Asset_command _ | Asset_command_at _ -> Ok Service.Client_command_completed
        | Acquire_asset_file _ | Acquire_imported_file _ -> Ok (Service.Asset_file None)
        | Coordination_import input
          when check_capture_imports || Option.is_some detail_capture ->
          let graph_generation=input.owner.graph_generation and source=input.source in
          Atomic.set import_targets (Atomic.get import_targets @ [ source.target ]);
          Atomic.set imports_entered (Atomic.get imports_entered @ [ source.title ]);
          if multi_graph then
            Atomic.set multi_import_events
              (Atomic.get multi_import_events @ [ G.Uuid.to_string input.owner.graph_id, source.title ]);
          if source.title = "First attachment" then
            while not (Atomic.get import_release) do
              if
                detail_capture = Some "shutdown-resync"
                && Atomic.compare_and_set resync_armed true false
              then (
                W.Request_context.emit context
                  ~topic:Service.invalidation_topic
                  (Service.Graph_pushes
                     [ scope
                     , Worker_pure_data.Resync_required
                         { generation = "g"; reason = "history gap" } ]);
                Atomic.incr resync_emitted);
              Eio.Time.Mono.sleep (W.Request_context.clock context) 0.001
            done;
          if source.title = "Second attachment"
             && (shutdown_detail || shutdown_capture || multi_graph) then (
            Atomic.set import_second_entered true;
            while not (Atomic.get import_second_release) do
              Eio.Time.Mono.sleep (W.Request_context.clock context) 0.001
            done);
          if source.title = "First attachment"
             && detail_capture <> Some "selection-error"
             && not shutdown_detail
             && not shutdown_capture && not multi_graph
            && ((not
                   (List.mem
                      detail_capture
                      [ Some "retry-imports"; Some "interrupted-imports" ]))
                 || List.length (List.filter (( = ) "First attachment") (Atomic.get imports_entered)) = 1)
          then (
            while not (Atomic.get import_release) do
              Eio.Time.Mono.sleep (W.Request_context.clock context) 0.001
            done;
            Atomic.incr imports_finished;
            if List.mem detail_capture [Some "interrupted-imports"; Some "legacy-interrupted"]
            then Error "Fixture interrupted import"
            else Ok (Service.Coordination_imported{registration=input.registration;owner=input.owner;request_id=input.request_id;result=Error "Fixture first attachment failed"}))
          else
            let module A = Logseq_db_types.Asset_descriptor in
            let durable_path = source.source_file ^ ".durable" in
            let bytes = "synthetic local attachment" in
            Out_channel.with_open_bin durable_path (fun out -> output_string out bytes);
            Atomic.set durable_paths (durable_path :: Atomic.get durable_paths);
            let asset =
              A.create ~uuid:source.asset ~source:(Managed None)
                ~current_checksum:(Some (Logseq_sync_effect_runner.Asset_codec.checksum bytes))
                ~size:(Some (Int64.of_int (String.length bytes))) ~dimensions:None
              |> Result.get_ok
            in
            Atomic.incr imports_finished;
            Ok
              (Service.Coordination_imported{registration=input.registration;owner=input.owner;request_id=input.request_id;result=Ok
                    { operation = source.operation
                    ; graph_generation
                    ; scope={scope with graph_id = input.owner.graph_id; graph_generation}
                    ; target = source.target
                    ; asset
                    ; file_type = source.file_type
                    ; preview = Some ("synthetic-capture-local-lease", durable_path)
                    }})
        | Import_asset _ | Import_asset_at _ | Coordination_import _ -> Error "unexpected import"
        |Coordination_query source->
          let Read.Read_query(budget,query)=source.read in
          Ok(Service.Coordination_queried{registration=source.registration;owner=source.owner;
            request_id=source.request_id;answer=Read.For_worker.answer budget query(sample ~confirmation:false budget query)})
        |Coordination_acknowledge_changes source->
          Atomic.set changes_acknowledged true;
          let batch=source.batch in
          Ok(Service.Coordination_changes_acknowledged{registration=source.registration;owner=source.owner;
            request_id=source.request_id;result=Ok(Read.For_worker.change_ack
              ~ack_owner:(Read.change_batch_session batch) ~generation:batch.generation ~through:batch.through)})
        |Coordination_confirm source->
          let Read.Read_query(budget,query)=source.read in
          let result=if (durable_case=Some `Confirm_failed && Atomic.get typed_status_confirms=1)
            ||(edit_pending && Atomic.get typed_status_confirms=1)
            ||(durable_status=Some `Reconfirm_failed && Atomic.get typed_status_confirms=2)
            then Error(fixture_error "invalidRequest" "Fixture canonical read failed")
            else sample ~confirmation:true budget query in
          Ok(Service.Coordination_confirmed{registration=source.registration;owner=source.owner;
            presentation=source.presentation;request_id=source.request_id;answer=Read.For_worker.answer budget query result})
        |Coordination_mutation source->
          let committed mutation_id=Wire.Committed(Wire.For_worker.commit ~mutation_id
            ~status:Worker_pure_data.V2_applied ~generation:"generation:v1:1:1"
            ~before:"projection:v1:0" ~after:"projection:v1:1")in
          let rejected code message=Wire.Rejected(Logseq_db_worker.Error.create
            ~code ~message ~details:[] |> Result.get_ok)in
          let commit_status mutation_id block value =
            Alcotest.(check string) "status mutation keeps target UUID"
              (G.Uuid.to_string (uuid 1)) (G.Uuid.to_string block);
            Atomic.set status_writes (Atomic.get status_writes @ [ value ]);
            while not (Atomic.get status_release) do
              Eio.Time.Mono.sleep (W.Request_context.clock context) 0.001
            done;
            if status_scenario = Some "failure"
            then rejected ((if durable_status=Some `Conflict then Conflict else Invalid_request)) ("Fixture status write failed")
            else (
              Atomic.set status_value value;
              committed (mutation_id))
          in
          let mutation_id=Wire.mutation_id source.intent in
          let outcome=match source.intent with
            |Wire.Append_intent append when check_capture_imports->
              let value=Wire.append_parameters append in
              let candidate=value.page and root=value.root in
              let journal_day=Logseq_db_worker_contract.Worker_pure_day.value value.day in

              let module Drafts=Journal_platform.Draft_store in
              let store=Drafts.create ~directory:support_directory
                ~binding:{user_id="fixture";managed_sync_origin="https://example.invalid"} in
              let recovered=Result.get_ok(Drafts.load store) in
              let locked=List.exists(fun(draft:Drafts.draft)->
                draft.graph=G.Uuid.to_string source.owner.graph_id
                && Journal_capture.retry_identity_locked draft.capture
                && not(Journal_capture.can_save draft.capture))recovered in
              List.iter(fun(draft:Drafts.draft)->
                List.iter Journal_asset_import.discard_staged_file
                  (Journal_capture.pending_attachments draft.capture))recovered;
              Alcotest.(check bool) "physical Append sees a durable non-editable lock" true locked;
              Atomic.incr capture_append_writes;
              Alcotest.(check int) "the full attachment-only capture has one root" 0(Rrbvec.length root.children);
              let captured={page with uuid=uuid 94321;name=string_of_int journal_day;
                title="Web-created journal page";kind=Journal_page{journal_day}} in
              Alcotest.(check bool) "canonical Web page differs from candidate" true (candidate<>captured.uuid);
              Atomic.set capture_page(Some captured);
              Atomic.set capture_root(Some{uuid=root.block_id;title=root.title;children=[]});
              if multi_graph && Atomic.get multi_b_admitted then
                while not (Atomic.get multi_b_reply_release) do
                  Eio.Time.Mono.sleep (W.Request_context.clock context) 0.001
                done;
              committed (mutation_id)

            |Wire.Mutation_intent intent->(match Wire.mutation_command intent with
            | Wire.Delete_blocks { root; preconditions }
              when Option.is_some delete_scenario ->
              Alcotest.(check string) "delete keeps target UUID"
                (G.Uuid.to_string (uuid 1)) (G.Uuid.to_string root);
              Alcotest.(check (list (pair string string))) "delete preserves revision preconditions"
                [ G.Uuid.to_string root, (if durable_delete=Some `Conflict && Atomic.get typed_status_mutations>1
                  then "canonical-current" else "root") ]
                (List.map (fun (id, revision) -> G.Uuid.to_string id, revision) preconditions.blocks);
              Atomic.incr delete_writes;
              while not (Atomic.get delete_release) do
                Eio.Time.Mono.sleep (W.Request_context.clock context) 0.001
              done;
              if delete_scenario = Some "failure" then
                rejected ((if durable_delete=Some `Conflict then Conflict else Invalid_request)) ("Fixture delete failed")
              else committed (mutation_id)
            | Wire.Set_task_status { block; status; _ }
              when Option.is_some status_scenario ->
              let value =
                List.find_map
                  (fun (slug, (d : G.task_status_definition)) ->
                     if G.Uuid.equal status d.uuid then Some slug else None)
                  status_definitions
                |> Option.value ~default:(G.Uuid.to_string status)
              in
              commit_status mutation_id block (Some value)
            | Wire.Clear_task_status { block; _ }
              when Option.is_some status_scenario ->
              commit_status mutation_id block None
            | Wire.Insert_blocks { parent; roots = [ root ]; initial_task_status; _ }
              when Option.is_some detail_capture ->
              if detail_capture = Some "initial-status" then
                Alcotest.(check (option string)) "selected status is part of the initial write"
                  (Some (G.Uuid.to_string (status_uuid "todo")))
                  (Option.map G.Uuid.to_string initial_task_status);
              Atomic.incr child_attempts;
              while not (Atomic.get child_release) do
                Eio.Time.Mono.sleep (W.Request_context.clock context) 0.001
              done;
              if List.mem detail_capture [ Some "shutdown-reply"; Some "shutdown-mixed" ] then (
                Atomic.set detail_captures (Atomic.get detail_captures @ [ parent, root ]);
                while not (Atomic.get child_reply_release) do
                  Eio.Time.Mono.sleep (W.Request_context.clock context) 0.001
                done;
                committed (mutation_id))
              else if detail_capture = Some "failure" && Atomic.get child_attempts = 1
              then
                rejected (Invalid_request) ("Fixture child write failed")
              else (
                Atomic.set detail_captures (Atomic.get detail_captures @ [ parent, root ]);
                committed (mutation_id))
            | Wire.Insert_blocks { parent; roots = [ root ]; _ }
              when check_capture_imports ->
              let page = Atomic.get capture_page |> Option.get in
              Alcotest.(check string)
                "capture mutation targets its requested journal page"
                (G.Uuid.to_string page.uuid)
                (G.Uuid.to_string parent);
              Atomic.set capture_root (Some root);
              if shutdown_capture then
                while not (Atomic.get capture_reply_release) do
                  Eio.Time.Mono.sleep (W.Request_context.clock context) 0.001
                done;
              committed (mutation_id)
            | _ -> rejected Unsupported_semantics "Unused fixture command")
            |Wire.Append_intent _->rejected Unsupported_semantics "Unused fixture Append"
          in
          Hashtbl.replace durable_outcomes (Wire.encode source.intent) outcome;
          Ok(Service.Coordination_mutation_result{request_id=source.request_id;
            outcome=(if (durable_case=Some `Unknown||capture_case=Some `Unknown||edit_pending)
              && Atomic.get typed_status_mutations=1 then Wire.Unknown else outcome)})))
      ~shutdown:(fun () -> Atomic.set shutdown_called true)
      ()
  in
  let clipboard_requests = ref [] in
  let termination_ready = ref 0 in
  let regions = Hashtbl.create 8 in
  let hooks =
    Application.For_testing.app_with_service
      ?calendar_sampler
      ~on_client:(fun value -> client := Some value)
      ~on_platform_request:(fun request ->
        if Bytes.length request >= 32 && Bytes.get_uint16_le request 6 = 13 then incr termination_ready;
        if Bytes.length request >= 32 && Bytes.get_uint16_le request 6 = 25 then incr delete_notices;
        if Bytes.length request >= 32 && Bytes.get_uint16_le request 6 = 28
        then clipboard_requests := request :: !clipboard_requests)
      ~on_view_region:(fun name ->
        Hashtbl.replace
          regions
          name
          (1 + Option.value (Hashtbl.find_opt regions name) ~default:0))
      service
  in
  let props = Hashtbl.create 512
  and parents = Hashtbl.create 512 in
  let track_teardown = track_json_wire_teardown ~parents (Hashtbl.remove props) in
  let consume encoded =
    if encoded <> ""
    then
      let open Yojson.Safe.Util in
      Yojson.Safe.from_string encoded
      |> member "ops"
      |> to_list
      |> List.iter (fun op ->
        track_teardown op;
        match op |> member "op" |> to_string with
        | "create-node" ->
          Hashtbl.replace
            props
            (op |> member "id" |> to_int)
            [ "_kind", member "kind" op ]
        | "create-extension" ->
          Hashtbl.replace
            props
            (op |> member "id" |> to_int)
            [ "_extension", member "identifier" op ]
        | "set-prop" | "set-extension-prop" ->
          let id = op |> member "id" |> to_int in
          let previous = Option.value (Hashtbl.find_opt props id) ~default:[] in
          let key = op |> member "property" |> to_string in
          if
            key = "payload"
            && List.assoc_opt "_extension" previous = Some (`String "journal-list")
          then (
            let rec check_row row =
              Alcotest.(check bool)
                "production row has no swipe entry"
                true
                (member "swipe" row = `Null);
              match member "children" row with
              | `List children -> List.iter check_row children
              | _ -> ()
            in
            member "value" op
            |> to_string
            |> Yojson.Safe.from_string
            |> member "sections"
            |> to_list
            |> List.iter (fun section ->
              section |> member "rows" |> to_list |> List.iter check_row));
          Hashtbl.replace
            props
            id
            ((key, member "value" op) :: List.remove_assoc key previous)
        | _ -> ())
  in
  let find ?(accept = fun _ -> true) key value =
    let direct = Hashtbl.fold
      (fun id values found ->
         if accept id && List.assoc_opt key values = Some (`String value) then Some id else found)
      props
      None
    in
    match direct with
    | Some _ -> direct
    | None when key = "text" -> Hashtbl.fold (fun id values found ->
        match List.assoc_opt "payload" values with
        | Some (`String payload) ->
          let p = Yojson.Safe.from_string payload in
             if
               accept id
               && List.mem
                    (Yojson.Safe.Util.member "mode" p)
                    [ `String "detail-text"; `String "bounded-text" ]
             && Yojson.Safe.Util.member "text" p = `String value then Some id else found
        | _ -> found) props None
    | None -> None
  in
  let rec ancestor_property id key =
    if
      List.assoc_opt key (Option.value (Hashtbl.find_opt props id) ~default:[])
      = Some (`Bool true)
    then id
    else (
      match Hashtbl.find_opt parents id with
      | Some parent -> ancestor_property parent key
      | None -> failwith ("fixture node has no " ^ key ^ " ancestor"))
  in
  let dispatch event = hooks.dispatch event |> consume in
  let native_bar () =
    Hashtbl.fold (fun id values found ->
      match List.assoc_opt "_extension" values, List.assoc_opt "payload" values with
      | Some (`String "journal-chrome"), Some (`String text) ->
        let json = Yojson.Safe.from_string text in
        if Yojson.Safe.Util.member "mode" json = `String "bottom-bar"
        then Some (id, json) else found
      | _ -> found) props None
  in
  let has_root label =
    match native_bar () with
    | Some (_, json) -> label <> "Capture" || Yojson.Safe.Util.member "active" json = `Bool false
    | None -> Option.is_some (find "accessibility-label" label)
  in
  let press_root label =
    match native_bar () with
    | None -> dispatch (Lui_protocol.Press (Option.get (find "accessibility-label" label)))
    | Some (node, _) ->
      hooks.extension_event node "event"
        (Yojson.Safe.to_string (`Assoc ["id", `Int 1; "payload", `String (String.lowercase_ascii label)]))
      |> consume
  in
  let wait label predicate =
    let deadline = Unix.gettimeofday () +. 5. in
    while (not (predicate ())) && Unix.gettimeofday () < deadline do
      hooks.pump () |> consume;
      Unix.sleepf 0.001
    done;
    Alcotest.(check bool) label true (predicate ())
  in
  let prepare_to_terminate_packet () =
    let packet = Bytes.make 32 '\000' in
    Bytes.blit_string "LJP2" 0 packet 0 4;
    Bytes.set_uint16_le packet 4 2;
    Bytes.set_uint16_le packet 6 12;
    packet
  in
  let prepare_detail_shutdown () =
    Atomic.set import_second_release false;
    hooks.platform_event (Bytes.to_string (prepare_to_terminate_packet ()));
    ignore (hooks.pump () |> consume)
  in
  let open_detail_row () =
    let detail_list =
      Hashtbl.fold
        (fun id values found ->
           match found, List.assoc_opt "_extension" values, List.assoc_opt "payload" values with
           | None, Some (`String "journal-list"), Some (`String payload) ->
             (try
                if Yojson.Safe.Util.(Yojson.Safe.from_string payload |> member "style")
                   = `String "detail"
                then Some id else None
              with _ -> None)
           | found, _, _ -> found)
        props None |> Option.get
    in
    let row_payload =
      Yojson.Safe.to_string
        (`Assoc
            [ "key", `String "open"
            ; "row", `String ("block:" ^ G.Uuid.to_string (uuid 2))
            ])
    in
    let event =
      Yojson.Safe.to_string
        (`Assoc
            [ "type", `String "row_event"
            ; "payload", `String row_payload
            ])
    in
    hooks.extension_event detail_list "event"
      (Yojson.Safe.to_string
         (`Assoc [ "id", `Int 1; "payload", `String event ]))
    |> consume;
    ignore (hooks.pump () |> consume)
  in
  let load_all_favorites label =
    wait label (fun () -> Option.is_some (find "text" "Fixture 48"));
    if Option.is_none (find "text" "Fixture 64")
    then (
      let list_node = Option.get (find "accessibility-identifier" "favorites-native-list") in
      dispatch (Lui_protocol.VisibleRange (list_node,38,50)));
    wait "second Favorite page loaded" (fun () ->
      Option.is_some (find "text" "Fixture 64"))
  in
  let settle_worker () =
    let idle_rounds = ref 0 in
    wait "background hydration completes" (fun () ->
      let client = Option.get !client in
      let metrics = W.Private.metrics (W.Private.pack_client client) in
      if
        metrics.queued_requests = 0
        && metrics.active_request_fibers = 0
        && W.For_testing.pending_output_count client = 0
      then incr idle_rounds
      else idle_rounds := 0;
      !idle_rounds >= 12)
  in
  let startup =
    Logseq_db_worker.Config.create
      ~application_support_directory:support_directory
      ~target:(Managed_sync { base_url = "https://example.invalid" })
      ~compatibility_profile:Logseq_65_33_or_newer
      ~response_budget_bytes:Worker_pure_data.maximum_response_bytes
      ~default_page_size:Worker_pure_data.default_page_size
    |> Result.get_ok
    |> Journal_startup.encode
    |> Result.get_ok
    |> Bytes.to_string
  in
  let startup = if check_asset_scan_owner then "JAS1\007\000" ^ startup else startup in
  Fun.protect
    ~finally:(fun () ->
      Atomic.set initial_feed_release true;
      Atomic.set creator_release true;
      Atomic.set failed_media_recovery_release true;
      Atomic.set coordination_release_allowed true;
      Atomic.set changed_media_fact_release true;
      Atomic.set media_descendant_release true;
      Atomic.set asset_change_release true;
      Atomic.set asset_more_release true;
      Atomic.set delete_release true;
      Atomic.set status_release true;
      Atomic.set status_confirm_release true;
      Atomic.set status_more_release true;
      Atomic.set child_release true;
      Atomic.set child_reply_release true;
      Atomic.set capture_reply_release true;
      Atomic.set multi_b_reply_release true;
      Atomic.set calendar_feed_release true;
      Atomic.set detail_wait_release true;
      Atomic.set import_release true;
      Atomic.set import_second_release true;
      Atomic.set acquire_release true;
      ignore (hooks.dispose ());
      Option.iter Logseq_db_worker_lui.Journal_worker_runtime.stop !client;
      List.iter (fun path -> if Sys.file_exists path then Sys.remove path) (!staged_paths @ Atomic.get durable_paths);
      if owns_support then remove_support support_directory;
      check_fixture_worker_idle ())
    (fun () ->
       hooks.init 2 2 startup |> consume;
       if check_copy || single_graph_shape || check_timeline_metadata || check_capture_imports
          || Option.is_some detail_capture then (
         let json = Yojson.Safe.to_string (`Assoc
           [ "userId", `String account_user;
             "managedSyncOrigin", `String "https://example.invalid" ]) in
         let packet = Bytes.make (32 + String.length json) '\000' in
         Bytes.blit_string "LJP2" 0 packet 0 4;
         Bytes.set_uint16_le packet 4 2;
         Bytes.set_uint16_le packet 6 21;
         Bytes.set_int32_le packet 24 (Int32.of_int (String.length json));
         Bytes.blit_string json 0 packet 32 (String.length json);
         hooks.platform_response (Bytes.to_string packet));
       on_initialized ();
       if check_ios_capture || check_capture_imports || Option.is_some detail_capture
       then (
         let snapshot = { Journal_environment.fallback with platform = "ios" } in
         let payload =
           Journal_environment.encode_json snapshot |> Yojson.Basic.to_string
         in
         let packet = Bytes.make (32 + String.length payload) '\000' in
         Bytes.blit_string "LJP2" 0 packet 0 4;
         Bytes.set_uint16_le packet 4 2;
         Bytes.set_uint16_le packet 6 24;
         Bytes.set_int32_le packet 24 (Int32.of_int (String.length payload));
         Bytes.blit_string payload 0 packet 32 (String.length payload);
         hooks.platform_event (Bytes.to_string packet);
         hooks.pump () |> consume);
       wait "initial feed read" (fun () -> Atomic.get feed_queried);
       for _ = 1 to 3 do
         hooks.pump () |> consume;
         Unix.sleepf 0.001
       done;
       if check_initial_feed then (
         wait "initial feed publishes a prefix before its final read" (fun () ->
           Atomic.get initial_feed_continuation);
         let deadline = Unix.gettimeofday () +. 0.15 in
         while Unix.gettimeofday () < deadline do
           hooks.pump () |> consume;
           Unix.sleepf 0.001
         done;
         Alcotest.(check bool) "partial initial feed stays behind startup loading" true
           (Option.is_none (find "text" "Timeline fixture 0"));
         Alcotest.(check bool) "loading surface survives partial initial feed" true
           (Option.is_some (find "_extension" "journal-chrome"));
         Atomic.set initial_feed_release true);
       wait "Journals mounted" (fun () ->
         has_root "Favorites"
         && Option.is_some (find "text" "Timeline fixture 2"));
       let chrome mode predicate =
         Hashtbl.fold (fun id values found ->
           match List.assoc_opt "_extension" values, List.assoc_opt "payload" values with
           | Some (`String "journal-chrome"), Some (`String text) ->
             let json = Yojson.Safe.from_string text in
             if Yojson.Safe.Util.member "mode" json = `String mode && predicate json
             then Some (id, json) else found
           | _ -> found) props None
       in
       let sheet () = chrome "filter-overlay" (fun json -> Yojson.Safe.Util.member "choices" json <> `Null) in
       let send (node, _) id payload =
         hooks.extension_event node "event"
           (Yojson.Safe.to_string (`Assoc ["id", `Int id; "payload", `String payload])) |> consume in
       let open_sheet () =
         send (Option.get (chrome "filter-trigger" (fun json -> Yojson.Safe.Util.member "enabled" json = `Bool true))) 1 "open";
         wait "filter sheet opens" (fun () -> Option.is_some (sheet ()));
         let presentation = Option.get (sheet ()) in
         presentation, Yojson.Safe.Util.to_int (Yojson.Safe.Util.member "sheetEpoch" (snd presentation)) in
       let list () = Option.get (find "_extension" "journal-list") in
       let request () =
         List.assoc "scroll_request" (Hashtbl.find props (list ()))
         |> Yojson.Safe.Util.to_string |> Yojson.Safe.from_string
       in
       let press label = dispatch (Lui_protocol.Press (Option.get (find "accessibility-label" label))) in
       Option.iter (fun surface ->
         Atomic.set import_release true;
         let detail = surface = `Detail in
         let title = "First attachment" in
         let find_import_adapter () =
           press "Files";
           Hashtbl.fold (fun id values found ->
             match found, List.assoc_opt "_extension" values, List.assoc_opt "payload" values with
             | None, Some (`String "journal-asset-import"), Some (`String payload) ->
               let open Yojson.Safe.Util in
               let request = Yojson.Safe.from_string payload |> member "request" in
               if member "staged" request = `Bool true && (member "id" request |> to_int) > 0
               then Some (id, request) else None
             | _ -> found) props None |> Option.get
         in
         let stage_single_attachment () =
           let adapter, request = find_import_adapter () in
           let path = Filename.temp_file "journal-import-" ".txt" in
           staged_paths := !staged_paths @ [ path ];
           let item =
             `Assoc
               [ "operation", `String (G.Uuid.to_string (uuid 30001))
               ; "asset", `String (G.Uuid.to_string (uuid 31001))
               ; "localMutation", `String (G.Uuid.to_string (uuid 32001))
               ; "metadataMutation", `String (G.Uuid.to_string (uuid 33001))
               ; "path", `String path
               ; "title", `String title
               ; "type", `String "txt"
               ; "sourceIdentity", `String title
               ]
           in
           let batch =
             `Assoc
               [ "action", `String "picked-batch"
               ; "request", request
               ; "items", `List [ item ]
               ]
           in
           hooks.extension_event adapter "event"
             (Yojson.Safe.to_string
                (`Assoc [ "id", `Int 1; "payload", `String (Yojson.Safe.to_string batch) ]))
           |> consume;
           wait "single asset attachment mounts" (fun () ->
             Option.is_some
               (find "accessibility-identifier"
                  ("composer-attachment:" ^ G.Uuid.to_string (uuid 30001))))
         in
         let manifest_path () =
           let owned = Filename.concat support_directory "JournalDrafts-v1" in
           if not (Sys.file_exists owned) then None
           else
             match Sys.readdir owned with
             | [| account |] ->
               let manifest = Filename.concat (Filename.concat owned account) "state.json" in
               if not (Sys.file_exists manifest) then None
               else
                 (try
                    let open Yojson.Safe.Util in
                    let drafts = Yojson.Safe.from_file manifest |> member "drafts" |> to_list in
                    if List.exists (fun draft ->
                      List.map (fun asset -> asset |> member "title" |> to_string)
                        (draft |> member "assets" |> to_list) = [ title ]) drafts
                    then Some manifest else None
                  with _ -> None)
             | _ -> None
         in
         let corrupt_manifest () =
           wait "draft manifest contains the attachment" (fun () ->
             Option.is_some (manifest_path ()));
           let manifest = Option.get (manifest_path ()) in
           let content = In_channel.with_open_bin manifest In_channel.input_all in
           let rec replace_with_directory attempts =
             if attempts = 0 then Alcotest.fail "draft manifest stayed mutable"
             else
               try
                 Unix.mkdir manifest 0o700
               with Unix.Unix_error (Unix.EEXIST, _, _) ->
                 (try Unix.unlink manifest with Unix.Unix_error _ -> ());
                 Unix.sleepf 0.001;
                 replace_with_directory (attempts - 1)
           in
           Unix.unlink manifest;
           replace_with_directory 100;
           manifest, content
         in
         let restore_manifest (manifest, content) =
           (try Unix.rmdir manifest with Unix.Unix_error _ -> ());
           let channel =
             open_out_gen [ Open_wronly; Open_creat; Open_trunc; Open_binary ] 0o600 manifest
           in
           output_string channel content;
           close_out channel
         in
         let send_button () = Option.get (find "accessibility-label" "Send") in
         let retry_button () =
           ancestor_property (Option.get (find "text" "Retry")) "press-enabled"
         in
         let expect_rejected imports =
           wait "draft validation rejection is visible" (fun () ->
             Option.is_some
               (find "text" "Nothing was submitted. Draft storage: Is a directory"));
           for _ = 1 to 20 do hooks.pump () |> consume done;
           Alcotest.(check (list string))
             "rejected draft lock submits no import" imports (Atomic.get imports_entered);
           Alcotest.(check bool) "rejected draft keeps its staged attachment"
             true (Sys.file_exists (List.hd !staged_paths))
         in
         if detail then (
           let label = Option.get (find "text" "Timeline fixture 0") in
           dispatch (Lui_protocol.Press (ancestor_property label "press-enabled"));
           wait "Detail root loads" (fun () ->
             Option.is_some
               (find "accessibility-identifier" ("detail-block:" ^ G.Uuid.to_string (uuid 1))));
           let id, _ =
             Hashtbl.fold (fun id values found ->
               match found, List.assoc_opt "_extension" values, List.assoc_opt "payload" values with
               | None, Some (`String "journal-chrome"), Some (`String payload) ->
                 let json = Yojson.Safe.from_string payload in
                 if Yojson.Safe.Util.member "mode" json = `String "detail-bottom-bar"
                 then Some (id, json) else None
               | _ -> found) props None |> Option.get
           in
           hooks.extension_event id "event" {|{"id":1,"payload":"capture"}|} |> consume;
           wait "Detail Composer opens" (fun () ->
             Option.is_some (find "accessibility-identifier" "journal-append-composer")))
         else (
           press_root "Capture";
           wait "Timeline Composer opens" (fun () ->
             Option.is_some (find "accessibility-identifier" "journal-capture-composer")));
         stage_single_attachment ();
         let saved = corrupt_manifest () in
         dispatch (Lui_protocol.Press (send_button ()));
         expect_rejected [];
         restore_manifest saved;
         dispatch (Lui_protocol.Press (send_button ()));
         wait "accepted submission reaches Worker import" (fun () ->
           List.length (Atomic.get imports_entered) = 1
           && Atomic.get imports_finished = 1);
         Alcotest.(check (list string))
           "accepted submission starts exactly one import"
           [ title ] (Atomic.get imports_entered);
         wait "failed import exposes Retry" (fun () ->
           Option.is_some (find "text" "Retry"));
         let saved = corrupt_manifest () in
         dispatch (Lui_protocol.Press (retry_button ()));
         expect_rejected [ title ];
         restore_manifest saved;
         dispatch (Lui_protocol.Press (retry_button ()));
         wait "accepted retry reaches Worker import" (fun () ->
           List.length (Atomic.get imports_entered) = 2
           && Atomic.get imports_finished = 2);
         Alcotest.(check (list string))
           "accepted retry repeats the same frozen import"
           [ title; title ] (Atomic.get imports_entered);
         Alcotest.(check bool) "accepted retry preserves the frozen target" true
           (match Atomic.get import_targets with
            | [ first; second ] -> G.Uuid.equal first second
            | _ -> false);
         raise Exit) asset_draft_surface;
       let completion token outcome =
         let event = Yojson.Safe.to_string (`Assoc
           ["type", `String "scroll_completed"; "token", token; "outcome", `String outcome]) in
         consume (hooks.extension_event (list ()) "event"
           (Yojson.Safe.to_string (`Assoc ["id", `Int 1; "payload", `String event])))
       in
       if check_filter_dismissal then (
         let open Yojson.Safe.Util in
         let first, first_epoch = open_sheet () in
         send first first_epoch "cancel";
         wait "current Cancel closes the sheet" (fun () -> Option.is_none (sheet ()));
         let second, second_epoch = open_sheet () in
         send second first_epoch "cancel";
         Alcotest.(check bool) "late dismissal leaves the replacement open" true (Option.is_some (sheet ()));
         wait "replacement Apply is enabled" (fun () ->
           Option.exists (fun (_, json) -> member "enabled" json = `Bool true) (sheet ()));
         send second first_epoch "apply";
         Alcotest.(check bool) "stale Apply leaves the replacement open" true (Option.is_some (sheet ()));
         send second second_epoch "apply";
         wait "current Apply closes the replacement" (fun () -> Option.is_none (sheet ())));
       if check_asset_scan_owner || (Option.is_some asset_change && asset_change<>Some `Unconfigured) then (
         if not check_asset_scan_owner then (
           let settings = Option.get (find "_extension" "journal-asset-settings") in
           hooks.extension_event settings "event"
             (Yojson.Safe.to_string (`Assoc ["id", `Int 1; "payload", `String "days:7"])) |> consume);
         wait "offline scan runs through mounted App" (fun () -> Atomic.get offline_scans >= 2);
         if check_asset_scan_owner then (
           dispatch (Lui_protocol.Press (Option.get (find "text" "Diagnostics")));
           wait "startup preference produces an offline status in Diagnostics" (fun () ->
             let completed_scopes =
               Hashtbl.fold (fun _ values count ->
                 if List.assoc_opt "text" values = Some (`String "No managed attachments in this scope")
                 then count + 1 else count) props 0
             in
             Option.is_some (find "text" "Attachment transfers") && completed_scopes = 2)));
       if Option.is_some asset_change then (
         Atomic.set changes_acknowledged false;
         Atomic.set asset_change_armed true;
         Atomic.set publish_block true;
         ignore(W.send(Option.get !client)Service.Get_graph_state);
         let settle timeout predicate =
           let deadline = Unix.gettimeofday () +. timeout in
           while (not (predicate ())) && Unix.gettimeofday () < deadline do
             hooks.pump () |> consume; Unix.sleepf 0.001
           done;
           predicate ()
         in
         let report_stale scenario =
           Printf.printf
             "offline stale diagnostic scenario=%s stale_failures=%d fresh_after_stale=%d recovered=%b ack=%b error_info=%b\n%!"
             scenario
             (Atomic.get asset_stale_failures)
             (Atomic.get asset_fresh_after_stale)
             (Atomic.get asset_stale_recovered)
             (Atomic.get changes_acknowledged)
             (Option.is_some (find "accessibility-label" "Error info"))
         in
         if asset_change=Some `Unconfigured then
           wait "unconfigured Asset does not block Changes" (fun()->Atomic.get changes_acknowledged)
         else if asset_change=Some `Stale then (
           wait "stale asset continuation observed" (fun() ->
             Atomic.get asset_stale_failures >= 1);
           ignore
             (settle 2.0 (fun() ->
                Atomic.get asset_fresh_after_stale >= 1
                && Atomic.get asset_stale_recovered
                && Atomic.get changes_acknowledged));
           for _=1 to 20 do hooks.pump () |> consume;Unix.sleepf 0.001 done;
           report_stale "recovered";
           Alcotest.(check int) "one stale continuation reported" 1
             (Atomic.get asset_stale_failures);
           Alcotest.(check int) "fresh cursor retried after the stale continuation" 1
             (Atomic.get asset_fresh_after_stale);
           Alcotest.(check bool) "stale continuation recovered on its fresh cursor" true
             (Atomic.get asset_stale_recovered);
           Alcotest.(check bool) "handled stale retry completes Changes ACK" true
             (Atomic.get changes_acknowledged);
           Alcotest.(check bool) "handled stale retry leaves no active Error info" true
             (Option.is_none (find "accessibility-label" "Error info"));
           dispatch (Lui_protocol.Press (Option.get (find "text" "Diagnostics")));
           wait "handled retry has no visible offline read error" (fun() ->
             Option.is_some (find "text" "Attachment transfers")
             && Option.is_none
                  (find "text" "The read continuation is no longer current."));
           dispatch
             (Lui_protocol.Press
                (Option.get
                   (find "accessibility-identifier" "journal-diagnostics-close"))))
         else if asset_change=Some `Stale_exhausted then (
           wait "stale asset continuation observed" (fun() ->
             Atomic.get asset_stale_failures >= 1);
           ignore
             (settle 2.0 (fun() ->
                Atomic.get asset_stale_failures >= 2
                && Atomic.get asset_fresh_after_stale >= 1));
           for _=1 to 100 do hooks.pump () |> consume;Unix.sleepf 0.001 done;
           report_stale "exhausted";
           Alcotest.(check int) "exhausted stale reports two failures" 2
             (Atomic.get asset_stale_failures);
           Alcotest.(check int) "exhaustion consumes one fresh-cursor retry" 1
             (Atomic.get asset_fresh_after_stale);
           wait "exhausted stale exposes active Error info" (fun() ->
             Option.is_some (find "accessibility-label" "Error info"));
           dispatch (Lui_protocol.Press (Option.get (find "text" "Diagnostics")));
           wait "exhausted stale error remains visible in Diagnostics" (fun() ->
             Option.is_some
               (find "text" "The read continuation is no longer current."));
           dispatch
             (Lui_protocol.Press (Option.get
                (find "accessibility-identifier" "journal-diagnostics-close"))))
         else (
           wait "actual offline listing is held" (fun()->Atomic.get asset_change_entered);
           for _=1 to 100 do hooks.pump() |> consume;Unix.sleepf 0.001 done;
           Alcotest.(check bool) "Changes ACK waits for offline DTO application" false
             (Atomic.get changes_acknowledged);
           Atomic.set asset_change_release true;
           if asset_change=Some `More then (
             wait "offline More is deferred behind its exact demand" (fun()->Option.is_some(Atomic.get offline_demand));
             for _=1 to 100 do hooks.pump() |> consume;Unix.sleepf 0.001 done;
             Alcotest.(check bool) "deferred offline More retains causal obligation" false
               (Atomic.get changes_acknowledged);
             W.Session_context.emit (Option.get !worker_context) ~topic:Service.asset_topic
               (Service.Asset_notice(scope,Service.Asset_backpressure(Option.get(Atomic.get offline_demand))));
             for _=1 to 100 do hooks.pump() |> consume;Unix.sleepf 0.001 done;
             Alcotest.(check bool) "backpressure preserves the deferred read obligation" false
               (Atomic.get changes_acknowledged);
             W.Session_context.emit (Option.get !worker_context) ~topic:Service.asset_topic
               (Service.Asset_notice(scope,Service.Asset_demand_accepted(Option.get(Atomic.get offline_demand))));
             wait "offline More reaches actual Worker" (fun()->Atomic.get asset_more_entered);
             for _=1 to 100 do hooks.pump() |> consume;Unix.sleepf 0.001 done;
             Alcotest.(check bool) "Changes ACK waits for offline More DTO" false
               (Atomic.get changes_acknowledged);
             Atomic.set asset_more_release true);
           if asset_change=Some `Failure then (
             for _=1 to 100 do hooks.pump() |> consume;Unix.sleepf 0.001 done;
             Alcotest.(check bool) "failed offline read preserves window" false
               (Atomic.get changes_acknowledged);
             let pulls=Atomic.get change_pull_reads in
             Atomic.set publish_block true;
             ignore(W.send(Option.get !client)Service.Get_graph_state);
             wait "failed offline application receives repeated Changes" (fun()->Atomic.get change_pull_reads>pulls);
             for _=1 to 100 do hooks.pump() |> consume;Unix.sleepf 0.001 done;
             Alcotest.(check bool) "offline read failure survives repeated application" false
               (Atomic.get changes_acknowledged))
           else wait "offline DTO application permits Changes ACK" (fun()->Atomic.get changes_acknowledged)));
       let fixture_root_count = Option.value media_rows ~default:timeline_rows in
       if fixture_root_count > 30 then (
         let list_node = Option.get (find "_extension" "journal-list") in
         consume (hooks.extension_event list_node "event"
           (Yojson.Safe.to_string (`Assoc ["id", `Int 1; "payload", `String
             (Yojson.Safe.to_string (`Assoc ["type", `String "visible_range";
               "first", `Int 2; "last", `Int 32]))])));
         wait "remaining bounded Tree page mounts" (fun () ->
           Option.is_some (find "text"
             (Printf.sprintf "Timeline fixture %d" (fixture_root_count - 1)))));
       if check_timeline_metadata then (
         let open Yojson.Safe.Util in
         let rec row_payload node =
           match List.assoc_opt "payload" (Hashtbl.find props node) with
           | Some (`String text) when member "mode" (Yojson.Safe.from_string text) = `String "timeline-row" ->
             node, Yojson.Safe.from_string text
           | _ -> row_payload (Hashtbl.find parents node)
         in
         let metadata n =
           find "text" (Printf.sprintf "Timeline fixture %d" n) |> Option.map row_payload
         in
         let creator_name n name =
           Option.exists (fun (_, payload) ->
             member "creator" payload |> member "name" = `String name) (metadata n)
         in
         wait "Timeline rows receive the original creator name" (fun () ->
           creator_name 0 "Lin" && creator_name 1 "Lin" && Option.is_some (metadata 2));
         let before = List.map (fun n -> Option.get (metadata n)) [ 0; 1; 2 ] in
         let _, first = List.hd before in
         Alcotest.(check (list string)) "Worker tags reach mounted Timeline details in order"
           ordered_tags (member "tags" first |> to_list |> List.map to_string);
         let time =
           Journal_time.of_instant_unix_ms_with ~localtime:Unix.localtime
             ~instant_unix_ms:(timeline_block 0).block.created_at_ms
           |> Result.get_ok |> Journal_time.format_hh_mm
         in
         Alcotest.(check string) "Worker creation time reaches mounted Timeline details"
           time (member "text" first |> to_string);
         Alcotest.(check bool) "the current account has no creator avatar" true
           (member "creator" (snd (List.nth before 2)) = `Null);
         Atomic.set publish_block true;
         ignore (W.send (Option.get !client) Service.Get_graph_state);
         wait "creator refresh reaches Worker" (fun () -> Atomic.get creator_refresh_started);
         hooks.pump () |> consume;
         Hashtbl.clear regions;
         Atomic.set creator_release true;
         wait "creator completion updates both matching rows" (fun () ->
           creator_name 0 "Mei" && creator_name 1 "Mei");
         List.iter (fun name ->
           Alcotest.(check int) ("creator completion does not rebuild " ^ name) 0
             (Option.value (Hashtbl.find_opt regions name) ~default:0))
           [ "root"; "timeline"; "timeline-item-build"; "timeline-item-compare"; "timeline-structure-change" ];
         Alcotest.(check (list int)) "mounted row identity stays stable" (List.map fst before)
           (List.map (fun n -> fst (Option.get (metadata n))) [ 0; 1; 2 ]);
         Alcotest.(check bool) "unrelated row metadata is unchanged" true
           (metadata 2 = Some (List.nth before 2)));
       if check_reselect then (
         Alcotest.(check bool) "mount has no unsolicited scroll" true (request () = `Null);
         let content = List.assoc "payload" (Hashtbl.find props (list ())) in
         Hashtbl.clear regions;
         press "Journals";
         let first = request () in
         Alcotest.(check bool) "reselect requests the first date" true (first <> `Null);
         Alcotest.(check bool) "section target includes empty Today" true
           (Yojson.Safe.Util.(member "row_path" (member "target" first)) = `List []);
         press "Journals";
         Alcotest.(check bool) "pending reselect coalesces" true (request () = first);
         let token = Yojson.Safe.Util.member "token" first in
         completion token "cancelled";
         Alcotest.(check bool) "drag cancellation clears request" true (request () = `Null);
         Alcotest.(check bool) "command cycle preserves serialized content" true
           (List.assoc "payload" (Hashtbl.find props (list ())) = content);
         List.iter (fun name ->
           Alcotest.(check int) ("command cycle does not rebuild " ^ name) 0
             (Option.value (Hashtbl.find_opt regions name) ~default:0))
           [ "timeline"; "timeline-item-compare"; "timeline-structure-change" ];
         press "Journals";
         let second = request () in
         completion token "succeeded";
         Alcotest.(check bool) "stale completion cannot clear newer request" true (request () = second);
         press "Favorites";
         press "Journals";
         Alcotest.(check bool) "returning to Timeline does not replay cancelled request" true (request () = `Null);
         press "Journals";
         let third = request () in
         completion (Yojson.Safe.Util.member "token" third) "succeeded";
         Alcotest.(check bool) "successful completion clears request" true (request () = `Null);
         press "Journals";
         let label = Option.get (find "text" "Timeline fixture 1") in
         dispatch (Lui_protocol.Press (ancestor_property label "press-enabled"));
         wait "Detail loads during pending return" (fun () ->
           Option.is_some (find "accessibility-identifier"
             ("detail-block:" ^ G.Uuid.to_string (uuid 2))));
         let nav = Option.get (find "_extension" "navigation-stack") in
         let payload () =
           let revision = List.assoc "revision" (Hashtbl.find props nav)
             |> Yojson.Safe.Util.to_int in
           Yojson.Safe.to_string (`Assoc ["revision", `Int revision; "length", `Int 0])
         in
         hooks.extension_event nav "path-changed" (payload ()) |> consume;
         hooks.extension_event nav "settled" (payload ()) |> consume;
         Alcotest.(check bool) "Detail cancels without requiring a native completion" true (request () = `Null));
       if check_filter_scroll_epoch then (
         let open Yojson.Safe.Util in
         let request_token () =
           match request () with
           | `Null -> Alcotest.fail "expected Timeline scroll request"
           | json -> member "token" json
         in
         let token_int token =
           match token with
           | `Int token -> Int64.of_int token
           | `Intlit token -> Int64.of_string token
           | _ -> Alcotest.fail "expected integer scroll token"
         in
         let list_ready () =
           Option.is_some (find "_extension" "journal-list")
           && Option.is_some (find "text" "Timeline fixture 2")
         in
         press "Journals";
         let before_filter = request_token () in
         completion before_filter "succeeded";
         wait "prior top scroll completes" (fun () -> request () = `Null);
         let root_reads_before = Atomic.get root_feed_reads in
         let presentation, epoch = open_sheet () in
         send presentation epoch "fortnight";
         wait "fortnight selection updates the sheet" (fun () ->
           Option.exists (fun (_, json) ->
             member "choices" json |> member "times" |> to_list
             |> List.exists (fun choice ->
                  member "id" choice = `String "fortnight" && member "selected" choice = `Bool true))
             (sheet ()));
         send presentation epoch "apply";
         wait "real filter change closes sheet" (fun () -> Option.is_none (sheet ()));
         wait "real filter change reloads filtered feed" (fun () ->
           Atomic.get root_feed_reads > root_reads_before);
         wait "filtered Timeline mounts rows" list_ready;
         Alcotest.(check bool) "filter applied to mounted trigger" true
           (Option.exists (fun (_, json) -> member "level" json = `Int 1)
              (chrome "filter-trigger" (fun _ -> true)));
         press "Journals";
         let after_filter = request_token () in
         Alcotest.(check bool) "top after filter reset advances token" true
           (Int64.compare (token_int after_filter) (token_int before_filter) > 0);
         completion before_filter "cancelled";
         Alcotest.(check bool) "stale pre-filter completion cannot settle new top" true
           (request () <> `Null && request_token () = after_filter);
         completion after_filter "succeeded";
         wait "new top scroll completion clears request" (fun () -> request () = `Null));
       Option.iter (fun mode ->
         let identifier, payload, operation = match mode with
           | `List -> "journal-list", "private-malformed-event", "decodeListEvent"
           | `Row -> "journal-list", {|{"type":"row_event","payload":"private-malformed-event"}|}, "decodeListRowEvent"
           | `Extension -> "journal-chrome", "private-malformed-event", "decodeExtensionEvent" in
         let native = if mode<>`Extension then Option.get (find "_extension" identifier)
           else Hashtbl.fold (fun id values found ->
             match List.assoc_opt "_extension" values, List.assoc_opt "payload" values with
             | Some (`String "journal-chrome"), Some (`String payload) ->
               if Yojson.Safe.Util.member "mode" (Yojson.Safe.from_string payload)=`String "page"
               then Some id else found
             | _ -> found) props None |> Option.get in
         consume (hooks.extension_event native "event" (Yojson.Safe.to_string
           (`Assoc ["id", `Int 1; "payload", `String payload])));
         dispatch (Lui_protocol.Press (Option.get (find "text" "Diagnostics")));
         wait "actual mounted decoder reports to Diagnostics" (fun () ->
           Option.is_some (find "text" operation));
         let expected_cause = if mode = `Extension then "Native event shape is invalid"
           else "Native event JSON syntax is invalid" in
         let expected_message = operation ^ ": Input could not be parsed. Cause: " ^ expected_cause ^ "." in
         Alcotest.(check bool) "decoder preserves safe specific cause" true
           (Option.is_some (find "text" expected_message));
         Alcotest.(check bool) "raw event never becomes diagnostic text" true
           (Option.is_none (find "text" "private-malformed-event"));
         dispatch (Lui_protocol.Press (Option.get
           (find "accessibility-identifier" "journal-diagnostics-close")));
         if mode = `List then (
           let list = Option.get (find "_extension" "journal-list") in
           let duplicate = {|{"type":"visible_range","first":0,"first":1,"last":2}|} in
           consume (hooks.extension_event list "event" (Yojson.Safe.to_string
             (`Assoc ["id", `Int 1; "payload", `String duplicate])));
           dispatch (Lui_protocol.Press (Option.get (find "text" "Diagnostics")));
           wait "same operation retains a later distinct decoding cause" (fun () ->
             Option.is_some (find "text"
               "decodeListEvent: Input could not be parsed. Cause: duplicate JSON field."));
           dispatch (Lui_protocol.Press (Option.get
             (find "accessibility-identifier" "journal-diagnostics-close")));
           let list = Option.get (find "_extension" "journal-list") in
           consume (hooks.extension_event list "event" (Yojson.Safe.to_string
             (`Assoc ["id", `Int 1; "payload", `String "private-malformed-event"])));
           dispatch (Lui_protocol.Press (Option.get (find "text" "Diagnostics")));
           let syntax_occurrences () = Hashtbl.fold (fun _ values count ->
             if List.assoc_opt "text" values = Some (`String expected_message)
             then count+1 else count) props 0 in
           wait "returning to an earlier cause becomes a new latest occurrence" (fun () -> syntax_occurrences ()=2);
           dispatch (Lui_protocol.Press (Option.get
             (find "accessibility-identifier" "journal-diagnostics-close"))))) malformed_native_event;
       if check_pending_changes || check_import_recovery then (
         dispatch (Lui_protocol.Press (Option.get (find "text" "Diagnostics")));
         wait "Diagnostics opens" (fun () ->
           Option.is_some (find "accessibility-identifier" "journal-diagnostics-dialog-page"));
         Alcotest.(check bool) "refactor keeps the original Diagnostics sections" true
           (Option.is_none(find "text" "Pending local changes")
            && Option.is_none(find "text" "Recorded attachment inputs"));
         Alcotest.(check int) "opening Diagnostics does not add recovery reads" 0
           (Atomic.get pending_change_reads + Atomic.get source_reads);
         Alcotest.(check int) "opening Diagnostics does not acknowledge recovery" 0
           (Atomic.get source_acks + Atomic.get typed_status_acks);
         dispatch (Lui_protocol.Press(Option.get(find "accessibility-identifier" "journal-diagnostics-close"))));
       Option.iter (fun scenario ->
         let send_delete () =
           let list = Option.get (find "_extension" "journal-list") in
           let row_payload = Yojson.Safe.to_string (`Assoc
             [ "key", `String "delete"; "row", `String ("block:" ^ G.Uuid.to_string (uuid 1)) ]) in
           let event = Yojson.Safe.to_string (`Assoc
             [ "type", `String "row_event"; "payload", `String row_payload ]) in
           hooks.extension_event list "event" (Yojson.Safe.to_string
             (`Assoc [ "id", `Int 1; "payload", `String event ])) |> consume
         in
         send_delete ();
         Alcotest.(check bool) "pending delete keeps content until commit" true
           (Option.is_some (find "text" "Timeline fixture 0"));
         Alcotest.(check int) "delete never requests an Undo notice" 0 !delete_notices;
         let immediate_deadline = Unix.gettimeofday () +. 0.5 in
         while Atomic.get delete_writes = 0 && Unix.gettimeofday () < immediate_deadline do
           hooks.pump () |> consume; Unix.sleepf 0.001
         done;
         Alcotest.(check int) "delete reaches Worker immediately without an Undo deadline" 1
           (Atomic.get delete_writes);
         send_delete ();
         Alcotest.(check int) "repeated pending row action sends once" 1 (Atomic.get delete_writes);
         Atomic.set delete_release true;
         (match durable_delete with
          | Some `Held->
            wait "delete Confirm is held" (fun()->Atomic.get status_confirm_entered);
            for _=1 to 50 do hooks.pump() |> consume;Unix.sleepf 0.001 done;
            Alcotest.(check bool) "unconfirmed deletion retains content" true(Option.is_some(find "text" "Timeline fixture 0"));
            Alcotest.(check int) "unconfirmed deletion cannot ACK" 0(Atomic.get typed_status_acks);
            Atomic.set status_confirm_release true
          | Some(`Unknown|`Confirm_failed|`Ack_failed)->
            Alcotest.(check bool) "local deletion never exposes user Retry" true
              (Option.is_none(find "accessibility-label" "Retry delete"))
          | _->());
         wait "delete completion updates content or shows failure" (fun () ->
           if scenario = "failure" then Option.is_some (find "text" "Delete failed")
           else Option.is_none (find "text" "Timeline fixture 0"));
         Alcotest.(check bool) "failure preserves block; success removes it" (scenario = "failure")
           (Option.is_some (find "text" "Timeline fixture 0"));
         Alcotest.(check int) "completion cannot leave an Undo notice" 0 !delete_notices;
         if check_durable_delete then (
           wait "delete UI settles through typed durable ACK" (fun()->Atomic.get typed_status_acks=
             (if durable_delete=Some `Ack_failed then 2 else 1));
           Alcotest.(check int) "delete retry keeps immutable mutation"
             (if durable_delete=Some `Unknown then 2 else 1)(Atomic.get typed_status_mutations);
           Alcotest.(check int) "delete confirms actual absence before settlement"
             (if scenario="failure" then 0 else if durable_delete=Some `Confirm_failed then 2 else 1)(Atomic.get typed_status_confirms);
           if durable_delete=Some `Conflict then Alcotest.(check int)
             "rejected deletion reads current canonical target without another Mutate" 1(Atomic.get status_summary_queries);
           let intents=Atomic.get typed_status_intents in
           Alcotest.(check bool) "delete attempts preserve complete immutable intent" true
             (intents<>[] && List.for_all((=)(List.hd intents))intents));
         if scenario = "failure" then (
           dispatch (Lui_protocol.Press (Option.get (find "accessibility-label" "Details")));
           wait "failure details explain recovery" (fun () ->
             Option.is_some (find "text" "The block is kept. Review it before trying Delete again."));
           Alcotest.(check bool) "failure includes worker reason" true
             (Option.is_some(find "text" (if durable_delete=Some `Conflict
               then "The block changed elsewhere. Delete was not applied." else "Fixture delete failed")));
           dispatch (Lui_protocol.Press (Option.get (find "accessibility-identifier" "journal-error-info-close")));
           send_delete ();
           wait "failure releases admission after durable settlement for explicit retry" (fun () ->
             if Atomic.get delete_writes<2 then send_delete();Atomic.get delete_writes = 2))
         else if durable_delete=Some `Reappeared then (
           wait "new canonical block is preserved after committed deletion" (fun()->
             Option.is_some(find "text" "Reappeared after deletion"));
           Alcotest.(check bool) "committed deletion is not reported as unapplied" true
             (Option.is_some(find "text" "Block changed after deletion"));
           Alcotest.(check int) "current block was not destructively replayed" 1(Atomic.get delete_writes))
         else (
           send_delete ();
           Alcotest.(check int) "deleted identity cannot submit again" 1 (Atomic.get delete_writes))) delete_scenario;
       Option.iter (fun scenario ->
            let option tag =
              find
                "accessibility-identifier"
                ("journal-status-sheet-option:"
                 ^ if tag = "clear" then tag else G.Uuid.to_string (status_uuid tag))
            in
         let close () = Option.get (find "accessibility-identifier" "journal-status-close") in
         let send_status ?(block=uuid 1) () =
           let list = Option.get (find "_extension" "journal-list") in
           let row_payload = Yojson.Safe.to_string (`Assoc
             [ "key", `String "status"; "row", `String ("block:" ^ G.Uuid.to_string block) ]) in
           let event = Yojson.Safe.to_string (`Assoc
             [ "type", `String "row_event"; "payload", `String row_payload ]) in
           hooks.extension_event list "event" (Yojson.Safe.to_string
             (`Assoc [ "id", `Int 1; "payload", `String event ])) |> consume
         in
         let open_status () =
           send_status ();
           wait "status sheet opens from actual row action" (fun () -> Option.is_some (option "doing"))
         in
         open_status ();
         let tags = ["backlog"; "todo"; "doing"; "in-review"; "done"; "canceled"; "clear"] in
         List.iter (fun tag ->
           let node = Option.get (option tag) in
           Alcotest.(check bool) "every status is a direct pressable list row" true
             (List.assoc_opt "_kind" (Hashtbl.find props node) = Some (`String "list-item"));
           Alcotest.(check bool) "whole status row has a native press action" true
             (List.assoc_opt "press-enabled" (Hashtbl.find props node) = Some (`Bool true));
                 let expected =
                   match Atomic.get status_value with
                   | None -> tag = "clear"
                   | Some value -> tag = value
                 in
           Alcotest.(check bool) "current option is selected without aliasing other statuses" expected
             (List.assoc_opt "selected" (Hashtbl.find props node) = Some (`Bool true))) tags;
         let current = match Atomic.get status_value with
           | None -> "Current · No status" | Some "doing" -> "Current · Doing"
           | Some "now" -> "Current · Now" | Some "waiting" -> "Current · Waiting"
           | Some "later" -> "Current · Later" | Some value -> value in
         Alcotest.(check bool) "exact current state is visible" true (Option.is_some (find "text" current));
         let apply tag = dispatch (Lui_protocol.Press (Option.get (option tag))) in
         (match scenario with
          | "expanded" ->
            apply "doing";
            Alcotest.(check int) "current status never writes" 0 (List.length (Atomic.get status_writes));
            Alcotest.(check bool) "current status leaves sheet open" true (Option.is_some (option "doing"));
            dispatch (Lui_protocol.Press (close ()))
          | "dismiss" -> dispatch (Lui_protocol.Dismiss (Option.get (find "_kind" "sheet")))
          | "none" | "now" | "waiting" | "later" -> dispatch (Lui_protocol.Press (close ()))
             | "failure" | "duplicate" | "clear" | "select" | "custom" | "pagination" ->
               let target =
                 if scenario = "clear"
                 then "clear"
                 else if scenario = "custom"
                 then "b1000000-0000-4000-8000-000000001000"
                 else if scenario = "pagination"
                 then "b1000000-0000-4000-8000-000000001119"
                 else "done"
               in
               if scenario = "pagination"
               then
                 dispatch
                   (Lui_protocol.Press
                      (Option.get (find "accessibility-identifier" "journal-status-next")));
               let old = Option.get (option target) in
            dispatch (Lui_protocol.Press old);
            Alcotest.(check bool) "selection closes immediately before completion" true (Option.is_none (option "doing"));
            dispatch (Lui_protocol.Press old);
            wait "one real status mutation reaches Worker" (fun () -> Atomic.get status_writes <> []);
            if scenario = "duplicate" then (
              send_status ();
              Alcotest.(check bool) "pending status cannot reopen another operation" true (Option.is_none (option "doing"));
              Atomic.set status_release true);
            (match durable_status with
             | Some `Background_ack->
               wait "ACK returns while another actual resident is selected"(fun()->Atomic.get typed_status_acks=1);
               for _=1 to 100 do hooks.pump() |> consume;Unix.sleepf 0.001 done;
               Atomic.set status_away false;Atomic.set status_presentation 4;
               let context=Option.get !worker_context in
               W.Session_context.emit context ~topic:Service.manager_topic(Service.Client_state_changed(status_focus_manager()));
               W.Session_context.emit context ~topic:(Journal_worker_ids.Worker.Push_topic.of_int 7)
                 (Service.Coordination_updates[Service.Coordination_snapshot
                   (coordination_baseline(Option.get(Atomic.get coordination_registration)))])
             | Some `Reconfirm_failed->
               Alcotest.(check bool) "focus recovery does not expose local Retry" true
                 (Option.is_none(find "accessibility-label" "Retry status"))
             | Some `Paged->
               wait "canonical More request is held" (fun()->Atomic.get status_more_entered);
               for _=1 to 50 do hooks.pump() |> consume;Unix.sleepf 0.001 done;
               Alcotest.(check int) "Partial canonical children cannot ACK" 0(Atomic.get typed_status_acks);
               send_status();
               Alcotest.(check bool) "Partial canonical readback keeps status pending" true(Option.is_none(option "doing"));
               Atomic.set status_more_release true
             | Some `Held->
               wait "actual typed status Confirm is held" (fun()->Atomic.get status_confirm_entered);
               for _=1 to 100 do hooks.pump() |> consume;Unix.sleepf 0.001 done;
               Alcotest.(check int) "held canonical DTO cannot be ACKed" 0(Atomic.get typed_status_acks);
               send_status();
               Alcotest.(check bool) "unconfirmed status cannot start another choice" true(Option.is_none(option "doing"));
               Atomic.set status_confirm_release true
             | Some(`Unknown|`Confirm_failed|`Ack_failed)->
               Alcotest.(check bool) "local status never exposes user Retry" true
                 (Option.is_none(find "accessibility-label" "Retry status"))
             | _->());
            wait "status operation completes" (fun () ->
              if scenario = "failure" then Option.is_some (find "text" "Status not changed")
                 else
                   Atomic.get status_value
                   = if scenario = "clear" then None else Some target);
            if durable_status=Some `Absence then (
              wait "absent confirmed status releases next operation" (fun()->
                send_status ~block:(uuid 2)();Option.is_some(option "doing"));
              dispatch(Lui_protocol.Press(close()))) else (
            wait "status owner accepts another menu after completion" (fun () ->
              if Option.is_none (option "doing") then send_status ();
              Option.is_some (option "doing"));
            Alcotest.(check int) "stale duplicate press submits once" 1 (List.length (Atomic.get status_writes));
               let expected = if scenario = "failure" then "doing" else target in
               if scenario = "pagination"
               then
                 dispatch
                   (Lui_protocol.Press
                      (Option.get (find "accessibility-identifier" "journal-status-next")));
            Alcotest.(check bool) "reopened menu shows the committed status or retains it on failure" true
              (List.assoc_opt "selected" (Hashtbl.find props (Option.get (option expected))) = Some (`Bool true));
            dispatch (Lui_protocol.Press (close ())))
          | _ -> Alcotest.fail "unknown status scenario");
         if List.mem scenario ["expanded"; "dismiss"; "none"; "now"; "waiting"; "later"] then (
           Alcotest.(check bool) "closing removes status UI" true (Option.is_none (option "doing"));
           Alcotest.(check int) "closing never submits" 0 (List.length (Atomic.get status_writes)));
         if Option.is_some durable_status then (
           wait "applied status outcome is durably ACKed" (fun()->Atomic.get typed_status_acks>0);
           Alcotest.(check int) "status UI uses typed durable intent" (if durable_status=Some `Unknown then 2 else 1)
             (Atomic.get typed_status_mutations);
           Alcotest.(check int) "known rejection needs no canonical readback"
             (match durable_status with Some(`Rejected|`Conflict)->0|Some `Confirm_failed->2|Some `Reconfirm_failed->3|Some `Background_ack->2|_->1)
             (Atomic.get typed_status_confirms);
           Alcotest.(check int) "only failed ACK is retried" (if durable_status=Some `Ack_failed || durable_status=Some `Reconfirm_failed || durable_status=Some `Background_ack then 2 else 1)
             (Atomic.get typed_status_acks);
           if durable_status=Some `Conflict then Alcotest.(check int)
             "known conflict uses ordinary canonical read without another write" 1(Atomic.get status_summary_queries);
           let intents=Atomic.get typed_status_intents in
           Alcotest.(check bool) "status retry preserves complete immutable intent" true
             (intents<>[] && List.for_all((=)(List.hd intents))intents))) status_scenario;
       if Option.is_none status_scenario && Option.is_none delete_scenario then (
       if Option.is_some calendar_change then (
         let label () = Hashtbl.fold (fun _ values found ->
           match List.assoc_opt "payload" values with
           | Some (`String payload) ->
             let props = Yojson.Safe.from_string payload in
             let open Yojson.Safe.Util in
             if member "mode" props = `String "header" && member "title" props = `String "2026.09.01"
                    then (
                      match member "text" props with
                      | `String text -> Some text
                      | _ -> None)
                    else found
           | _ -> found) props None in
         Alcotest.(check (option string)) "initial sampled date is today" (Some "today") (label ());
         let lifecycle kind =
           let packet = Bytes.make 48 '\000' in
           Bytes.blit_string "LJP2" 0 packet 0 4;
           Bytes.set_uint16_le packet 4 2;
           Bytes.set_uint16_le packet 6 15;
           Bytes.set_int32_le packet 24 16l;
           Bytes.blit_string "LJP1" 0 packet 32 4;
           Bytes.set_uint16_le packet 36 1;
           Bytes.set_uint16_le packet 38 kind;
           Bytes.set_int64_le packet 40 1L;
           hooks.platform_event (Bytes.to_string packet);
           hooks.pump () |> consume in
         lifecycle 1;
         (match calendar_change with
          | Some `Zone -> calendar_offset := 7_200.
          | Some `Day -> calendar_seconds := !calendar_seconds +. 86_400.
          | None -> ());
         let previous_reads = Atomic.get calendar_feed_reads in
         Atomic.set calendar_refresh_pending true;
         lifecycle 2;
         wait "calendar refresh starts with retained feed" (fun () -> Atomic.get calendar_feed_reads > previous_reads);
         Alcotest.(check bool) "feed is still pending" false (Atomic.get calendar_feed_release);
         Alcotest.(check (option string)) "sampled date updates before feed completion"
           (Some "yesterday") (label ());
         Atomic.set calendar_feed_release true;
         wait "failed refresh exposes current error" (fun () -> Option.is_some (find "accessibility-label" "Error info"));
         Alcotest.(check (option string)) "failed refresh retains the correct date suffix"
           (Some "yesterday") (label ());
         Alcotest.(check bool) "failed refresh keeps the existing Timeline visible" true
           (Option.is_some (find "text" "Timeline fixture 2"));
         Alcotest.(check int) "labels add no feed queries" (previous_reads + 1)
           (Atomic.get calendar_feed_reads));
       if check_detail_wait then (
         Atomic.set detail_fixture true;
         let root_list = Option.get (find "_extension" "journal-list") in
         let label = Option.get (find "text" "Timeline fixture 0") in
         dispatch (Lui_protocol.Press (ancestor_property label "press-enabled"));
         let more_id = "detail-more:" ^ G.Uuid.to_string (uuid 3) in
         wait "second unknown branch mounted" (fun () ->
           Option.is_some (find "accessibility-identifier" more_id));
         Alcotest.(check bool) "idle branch has no wait explanation" true
           (Option.is_none (find "text" "Waiting for another branch to finish"));
         let list = Hashtbl.fold (fun id values found ->
           if id <> root_list && List.assoc_opt "_extension" values = Some (`String "journal-list")
           then Some id else found) props None |> Option.get in
         let range first last = hooks.extension_event list "event"
               (Yojson.Safe.to_string
                  (`Assoc
                      [ "id", `Int 1
                      ; ( "payload"
                        , `String
                            (Yojson.Safe.to_string
                               (`Assoc
                                   [ "type", `String "visible_range"
                                   ; "first", `Int first
                                   ; "last", `Int last
                                   ])) )
                      ]))
             |> consume
           in
         let first_more = Option.get (find "accessibility-identifier"
           ("detail-more:" ^ G.Uuid.to_string (uuid 2))) in
         dispatch (Lui_protocol.Press first_more);
         wait "explicit first branch continuation is pending" (fun () ->
           Atomic.get discovery_reads = [128;128]);
         range 4 5;
         let more = Option.get (find "accessibility-identifier" more_id) in
         Alcotest.(check bool) "other branch stays disabled while first is pending" true
           (List.assoc_opt "enabled" (Hashtbl.find props more) = Some (`Bool false));
         Alcotest.(check bool) "disabled branch explains serialized wait" true
           (Option.is_some (find "text" "Waiting for another branch to finish"));
         Atomic.set detail_wait_release true;
         wait "wait explanation retires with pending read" (fun () ->
           Option.is_none (find "text" "Waiting for another branch to finish"));
         let navigator = Option.get (find "_extension" "navigation-stack") in
         List.iter (fun name ->
           let revision = List.assoc "revision" (Hashtbl.find props navigator)
             |> Yojson.Safe.Util.to_int in
           hooks.extension_event navigator name
             (Yojson.Safe.to_string (`Assoc ["revision", `Int revision; "length", `Int 0]))
           |> consume) ["path-changed"; "settled"];
         wait "wait scenario returns to root before shared checks" (fun () ->
           not (Hashtbl.mem props list));
         Atomic.set detail_fixture false);
       if check_detail_discovery
       then (
         Atomic.set detail_fixture true;
         let root_list = Option.get (find "_extension" "journal-list") in
         let label = Option.get (find "text" "Timeline fixture 0") in
         dispatch (Lui_protocol.Press (ancestor_property label "press-enabled"));
         wait "Detail initial projection mounted" (fun () ->
           Option.is_some
             (find
                "accessibility-identifier"
                ("detail-block:" ^ G.Uuid.to_string (uuid 2))));
         for _ = 1 to 10 do
           hooks.pump () |> consume;
           Unix.sleepf 0.001
         done;
         Alcotest.(check (list int))
           "bounded initial discovery completes before body publication"
           [128]
           (Atomic.get discovery_reads);
         Alcotest.(check bool)
           "authoritative empty child has no More at publication"
           true
           (Option.is_none (find "accessibility-identifier"
              ("detail-more:" ^ G.Uuid.to_string (uuid 2))));
         let list =
           Hashtbl.fold
             (fun id values found ->
                if
                  id <> root_list
                  && List.assoc_opt "_extension" values = Some (`String "journal-list")
                then Some id
                else found)
             props
             None
           |> Option.get
         in
         let range () =
           hooks.extension_event
             list
             "event"
             {|{"id":1,"payload":"{\"type\":\"visible_range\",\"first\":2,\"last\":3}"}|}
           |> consume
         in
         range ();
         wait "first native range preserves completed initial discovery" (fun () ->
           Atomic.get discovery_reads = [ 128 ]);
         wait "authoritative empty child retires More" (fun () ->
           Option.is_none (find "text" "Load more"));
         for _ = 1 to 10 do
           range ();
           hooks.pump () |> consume
         done;
         Alcotest.(check (list int))
           "duplicate native ranges do not reread"
           [ 128 ]
           (Atomic.get discovery_reads);
           Printf.printf
             "FOLLOWUP_APPLICATION initial_staging reads=1 limit=128 repeated_range=10 \
              duplicate_reads=0\n\
              %!";
         let navigator = Option.get (find "_extension" "navigation-stack") in
         let back name =
           let revision =
             List.assoc "revision" (Hashtbl.find props navigator)
             |> Yojson.Safe.Util.to_int
           in
           hooks.extension_event
             navigator
             name
             (Yojson.Safe.to_string
                (`Assoc [ "revision", `Int revision; "length", `Int 0 ]))
           |> consume
         in
         back "path-changed";
         back "settled";
         wait "native Back retires Detail visibility owner" (fun () ->
           not (Hashtbl.mem props list));
         range ();
         hooks.pump () |> consume;
         Alcotest.(check (list int))
           "retired range cannot activate hidden reads"
           [ 128 ]
           (Atomic.get discovery_reads);
         Atomic.set detail_fixture false);
       Option.iter
         (fun scenario ->
            let all key value =
              Hashtbl.fold
                (fun id values ids ->
                   if List.assoc_opt key values = Some (`String value) then id :: ids else ids)
                props []
            in
            let timeline_title n =
              let row = "journal-row-label:" ^ G.Uuid.to_string (uuid (n + 1)) in
              let rec in_row id =
                let values = Option.value (Hashtbl.find_opt props id) ~default:[] in
                match List.assoc_opt "accessibility-identifier" values with
                | Some (`String value) when String.starts_with ~prefix:"journal-row-label:" value ->
                  value = row
                | _ -> Option.fold ~none:false ~some:in_row (Hashtbl.find_opt parents id)
              in
              find ~accept:in_row "text" (Printf.sprintf "Timeline fixture %d" n)
              |> Option.get
            in
            let enter n =
              let label = timeline_title n in
              dispatch (Lui_protocol.Press (ancestor_property label "press-enabled"));
              wait "Detail root loads" (fun () ->
                Option.is_some
                  (find
                     "accessibility-identifier"
                     ("detail-block:" ^ G.Uuid.to_string (uuid (n + 1)))))
            in
            let open_capture () =
              let bar =
                Hashtbl.fold
                  (fun id values found ->
                     match found, List.assoc_opt "_extension" values, List.assoc_opt "payload" values with
                     | None, Some (`String "journal-chrome"), Some (`String payload) ->
                       let json = Yojson.Safe.from_string payload in
                       if Yojson.Safe.Util.member "mode" json = `String "detail-bottom-bar"
                       then Some (id, json)
                       else None
                     | _ -> found)
                  props
                  None
              in
              Alcotest.(check bool)
                "Detail has its own native bottom Capture control"
                true
                (match bar with
                 | Some (_, json) -> Yojson.Safe.Util.member "controls" json = `Bool true
                 | None -> false);
              let id, _ = Option.get bar in
              hooks.extension_event id "event" {|{"id":1,"payload":"capture"}|} |> consume;
              wait "Detail expands the shared Composer" (fun () ->
                Option.is_some (find "accessibility-identifier" "journal-append-composer"));
              wait "Detail hides Capture and scroll controls behind the Composer" (fun () ->
                Hashtbl.fold
                  (fun _ values found ->
                     match found, List.assoc_opt "_extension" values,
                           List.assoc_opt "payload" values with
                     | None, Some (`String "journal-chrome"), Some (`String payload) ->
                       let json = Yojson.Safe.from_string payload in
                       if Yojson.Safe.Util.member "mode" json = `String "detail-bottom-bar"
                       then
                         Some
                           (Yojson.Safe.Util.member "captureAvailable" json = `Bool false
                            && Yojson.Safe.Util.member "visible" json = `Bool false)
                       else found
                     | _ -> found)
                  props None = Some true)
            in
            let send () =
              match find "accessibility-label" "Send" with
              | Some id -> id
              | None -> ancestor_property (Option.get (find "text" "Retry")) "press-enabled"
            in
            let edit text =
              dispatch
                (Lui_protocol.TextChanged
                   (Option.get (find "style-class" "composer-input"), text))
            in
            let collapse () =
              dispatch
                (Lui_protocol.Press
                   (Option.get
                      (find "accessibility-identifier" "journal-composer-dismiss")));
              wait "collapse removes Composer" (fun () ->
                Option.is_none (find "style-class" "composer-input"))
            in
            let back () =
              let nav = Option.get (find "_extension" "navigation-stack") in
              let payload () =
                let revision =
                  List.assoc "revision" (Hashtbl.find props nav)
                  |> Yojson.Safe.Util.to_int
                in
                Yojson.Safe.to_string
                  (`Assoc [ "revision", `Int revision; "length", `Int 0 ])
              in
              hooks.extension_event nav "path-changed" (payload ()) |> consume;
              hooks.extension_event nav "settled" (payload ()) |> consume
            in
            let original_root_content = timeline_title 1 in
            enter 0;
            if check_detail_observation then (
              Alcotest.(check bool) "Detail registers an actual typed observation" true
                (Atomic.get detail_observes>0);
              back ();
              wait "native Back releases the Detail observation" (fun()->Atomic.get detail_releases>0);
              enter 0;
              let notice=Atomic.get detail_observation_notice |> Option.get in
              let invalidate epoch = W.Session_context.emit (Option.get !worker_context)
                ~topic:(Journal_worker_ids.Worker.Push_topic.of_int 8)
                (Service.Coordination_observations(Rrbvec.singleton(Service.Observation_invalidated{notice with epoch}))) in
              (match detail_observation_case with
               | Some `Refresh->
                 Atomic.set detail_observed_title true;invalidate 1L;
                 wait "registered invalidation refresh updates actual Detail" (fun()->Option.is_some(find "text" "Observed root updated"))
               | Some `Missing->
                 open_capture();edit "observation retained source";
                 let released=Atomic.get detail_releases in
                 Atomic.set detail_observed_missing true;invalidate 1L;
                 wait "missing observation remains on the native Detail path" (fun()->
                   Option.is_none(find "accessibility-identifier" ("detail-block:"^G.Uuid.to_string(uuid 1))));
                 Alcotest.(check int) "missing data keeps its registered interest" released(Atomic.get detail_releases);
                 Atomic.set detail_observed_missing false;invalidate 2L;
                 wait "later data recovers the same missing observation" (fun()->
                   Option.is_some(find "accessibility-identifier" ("detail-block:"^G.Uuid.to_string(uuid 1))));
                 wait "recovered observation retains the Composer source" (fun()->
                   Option.is_some(find "text" "observation retained source"));
                 edit "";collapse();back();
                 press_root "Favorites";
                 load_all_favorites "observation recovery refreshes Favorites";
                 wait "temporary observed absence does not permanently hide a favorite" (fun()->
                   Option.is_some(find "accessibility-identifier" ("favorite-open:"^G.Uuid.to_string(uuid 1001))));
                 press_root "Journals";
                 enter 0
               | Some `Failure->
                 let registrations=Atomic.get detail_observes and releases=Atomic.get detail_releases in
                 Atomic.set detail_observed_title true;
                 Atomic.set detail_observed_failure true;invalidate 1L;
                 dispatch(Lui_protocol.Press(Option.get(find "text" "Diagnostics")));
                 wait "observation read failure uses existing Diagnostics" (fun()->Option.is_some(find "text" "Observation sample failed"));
                 dispatch(Lui_protocol.Press(Option.get(find "accessibility-identifier" "journal-diagnostics-close")));
                 Alcotest.(check bool) "refactor adds no observation retry control" true
                   (Option.is_none(find "text" "Retry observation"));
                 Alcotest.(check bool) "failed refresh preserves existing Detail content" true
                   (Option.is_some(find "accessibility-identifier" ("detail-block:"^G.Uuid.to_string(uuid 1))));
                 Alcotest.(check int) "failed read does not unregister" releases(Atomic.get detail_releases);
                 wait "failed observation automatically recovers without another invalidation or registration" (fun()->Option.is_some(find "text" "Observed root updated"));
                 Alcotest.(check int) "read recovery retains exact registration" registrations(Atomic.get detail_observes);
                 Alcotest.(check bool) "successful refresh adds no new Detail feedback" true
                   (Option.is_none(find "text" "Retry observation"))
               | None->()));
            if scenario = "legacy-interrupted" then (
              let adapter = Hashtbl.fold (fun id values found ->
                       match
                         ( List.assoc_opt "_extension" values
                         , List.assoc_opt "payload" values )
                       with
                | Some (`String "journal-asset-import"), Some (`String payload) ->
                  let request = Yojson.Safe.Util.member "request" (Yojson.Safe.from_string payload) in
                  if Yojson.Safe.Util.member "staged" request = `Bool false then Some id else found
                | _ -> found) props None |> Option.get in
              let operation = G.Uuid.to_string (uuid 34001) in
              let path = Filename.temp_file "journal-legacy-import-" ".txt" in
              Fun.protect ~finally:(fun () -> Sys.remove path) (fun () ->
                let picked = `Assoc [
                  "operation",`String operation;"asset",`String (G.Uuid.to_string (uuid 34002));
                  "localMutation",`String (G.Uuid.to_string (uuid 34003));
                  "metadataMutation",`String (G.Uuid.to_string (uuid 34004));
                  "path",`String path;"title",`String "First attachment";"type",`String "txt"] in
                hooks.extension_event adapter "event" (Yojson.Safe.to_string
                          (`Assoc
                              [ "id", `Int 1
                              ; ( "payload"
                                , `String
                                    (Yojson.Safe.to_string
                                       (`Assoc
                                           [ "action", `String "picked"
                                           ; "selection", picked
                                           ])) )
                              ]))
                     |> consume;
                Atomic.set import_release true;
                wait "non-staged interruption requires source reselection" (fun () ->
                  Hashtbl.fold (fun _ values found -> found ||
                    match List.assoc_opt "payload" values with
                    | Some (`String payload) ->
                      let json = Yojson.Safe.from_string payload in
                      Yojson.Safe.Util.member "completion" json = `String operation
                      && (match Yojson.Safe.Util.member "error" json with
                          | `String message ->
                            String.starts_with ~prefix:"Import: Fixture interrupted import" message
                            && String.ends_with ~suffix:"Import outcome is unknown. Select the file again." message
                          | _ -> false)
                    | _ -> false) props false);
                Alcotest.(check bool) "non-staged import cannot offer retained-byte retry" true
                  (Option.is_none (find "accessibility-label" "Retry imports"))));
            Alcotest.(check bool)
              "old Append toolbar action is removed"
              true
              (Option.is_none (find "accessibility-label" "Append"));
            Alcotest.(check bool)
              "old Attach file toolbar action is removed"
              true
              (Option.is_none (find "accessibility-label" "Attach file"));
            open_capture ();
            dispatch (Lui_protocol.Press (send ()));
            edit "  \n ";
            dispatch (Lui_protocol.Press (send ()));
            settle_worker ();
            Alcotest.(check int)
              "empty and whitespace cannot insert a child"
              0
              (Atomic.get child_attempts);
            edit
              (if scenario = "attachment-only" then "" else "Detail child 中文\nsecond line");
            if
              List.mem
                scenario
                [ "attachments"; "shutdown-imports"; "shutdown-reply"; "shutdown-refusal"; "shutdown-mixed"; "shutdown-resync"; "initial-status"; "attachment-only"; "offscreen-attachments"; "selection-error"; "picker-owner"; "retry-imports"; "attachment-limit"; "interrupted-imports" ]
            then (
              dispatch (Lui_protocol.Press (Option.get (find "accessibility-label" "Files")));
              let adapter, request =
                Hashtbl.fold
                  (fun id values found ->
                       match
                         ( List.assoc_opt "_extension" values
                         , List.assoc_opt "payload" values )
                     with
                     | Some (`String "journal-asset-import"), Some (`String payload) ->
                       let open Yojson.Safe.Util in
                       let request = member "request" (Yojson.Safe.from_string payload) in
                       if
                         member "staged" request = `Bool true
                         && member "id" request |> to_int > 0
                       then Some (id, request)
                       else found
                     | _ -> found)
                  props
                  None
                |> Option.get
              in
              let item index title =
                let path = Filename.temp_file "journal-import-" ".txt" in
                staged_paths := !staged_paths @ [ path ];
                `Assoc
                  [ "operation", `String (G.Uuid.to_string (uuid (30000 + index)))
                  ; "asset", `String (G.Uuid.to_string (uuid (31000 + index)))
                  ; "localMutation", `String (G.Uuid.to_string (uuid (32000 + index)))
                    ; ( "metadataMutation"
                      , `String (G.Uuid.to_string (uuid (33000 + index))) )
                  ; "path", `String path
                  ; "title", `String title
                  ; "type", `String "txt"
                  ; "sourceIdentity", `String title
                  ]
              in
              let first = item 1 "First attachment" in
              let second = item 2 "Second attachment" in
              let batch =
                `Assoc
                  [ "action", `String "picked-batch"
                  ; "request", request
                  ; ( "items"
                    , `List (if scenario = "attachment-limit" then
                        first :: second :: List.init 7 (fun i -> item (i + 3) (Printf.sprintf "Extra attachment %d" (i + 3)))
                        else [ first; second ]) )
                  ]
              in
                let batch =
                  if scenario = "selection-error"
                  then (
                    match batch with
                    | `Assoc values ->
                      `Assoc
                        (("error", `String "Fixture partial selection failed") :: values)
                    | _ -> assert false)
                else batch in
              if scenario = "picker-owner" then (
                collapse (); back (); enter 2; open_capture (); edit "Keep other root draft";
                let open Yojson.Safe.Util in
                wait "armed picker stays owned during another Composer" (fun () ->
                  match List.assoc_opt "payload" (Hashtbl.find props adapter) with
                  | Some (`String payload) -> member "id" (member "request" (Yojson.Safe.from_string payload)) = member "id" request
                  | _ -> false));
              hooks.extension_event
                adapter
                "event"
                (Yojson.Safe.to_string
                   (`Assoc
                       [ "id", `Int 1; "payload", `String (Yojson.Safe.to_string batch) ])) |> consume;
              if scenario = "picker-owner" then (
                settle_worker ();
                Alcotest.(check bool) "late selection cannot overwrite other draft" true
                  (Option.is_some (find "text" "Keep other root draft"));
                collapse (); back (); enter 0; open_capture ());
              wait "Detail stages both Composer attachments" (fun () ->
                List.length
                  (all
                     "accessibility-identifier"
                     ("composer-attachment:" ^ G.Uuid.to_string (uuid 30002)))
                = 1);
              if scenario = "attachment-limit" then (
                let check enabled = List.iter (fun label ->
                  let node = Option.get (find "accessibility-label" label) in
                  Alcotest.(check (option bool)) (label ^ " enabled matches capacity")
                    (Some enabled)
                    (Option.map Yojson.Safe.Util.to_bool
                      (List.assoc_opt "enabled" (Hashtbl.find props node)))) ["Files";"Photos";"Camera"] in
                check false;
                Alcotest.(check bool) "cap explains how to add another attachment" true
                  (Option.is_some (find "text" "9 attachments maximum. Remove one to add another."));
                for i = 3 to 9 do
                  dispatch (Lui_protocol.Press (Option.get (find "accessibility-label" (Printf.sprintf "Remove Extra attachment %d" i))))
                done;
                check true;
                Alcotest.(check bool) "removal retires cap feedback" true
                  (Option.is_none (find "text" "9 attachments maximum. Remove one to add another.")));
              if scenario = "selection-error" then (
                wait "partial selection failure is visible on its owner" (fun () -> Option.is_some (find "text" "Fixture partial selection failed"));
                collapse (); back (); enter 2; open_capture ();
                Alcotest.(check bool) "other Detail cannot show prior picker failure" true
                  (Option.is_none (find "text" "Fixture partial selection failed"));
                collapse (); back (); enter 0; open_capture ()));
            collapse ();
            open_capture ();
            if scenario <> "attachment-only"
            then
              Alcotest.(check bool)
                "cancel/reopen retains exact multiline draft"
                true
                (Option.is_some (find "text" "Detail child 中文\nsecond line"));
            if scenario = "navigation"
            then (
              let stale_send = send () in
              back ();
              enter 2;
              dispatch (Lui_protocol.Press stale_send);
              settle_worker ();
              Alcotest.(check int)
                "old root Send cannot submit after navigation"
                0
                (Atomic.get child_attempts);
              open_capture ();
              edit "New root draft");
            if scenario="initial-status"then dispatch(Lui_protocol.Press(Option.get(find "accessibility-label" "Task")));
            dispatch (Lui_protocol.Press (send ()));
            wait "child command is admitted" (fun () -> Atomic.get child_attempts = 1);
            if scenario = "duplicate"
            then (
              dispatch (Lui_protocol.Press (send ()));
              Alcotest.(check int)
                "repeated Send while Saving cannot duplicate"
                1
                (Atomic.get child_attempts);
              Atomic.set child_release true);
            if scenario = "offscreen-attachments"
            then (
              back ();
              enter 2;
              open_capture ();
              edit "Keep new root draft";
              Atomic.set child_release true);
            if scenario = "failure"
            then (
              wait "write failure is visible in Composer" (fun () ->
                Option.is_some (find "text" "Fixture child write failed"));
              wait "known rejected insertion finishes its acknowledgement" (fun()->Atomic.get typed_status_acks=1);
              wait "known rejected outcome reaches the rendered cleanup terminal" (fun()->
                Option.is_none(find "text" "Saving…"));
              collapse ();
              open_capture ();
              dispatch (Lui_protocol.Press (send ())));
            wait "one committed child is retained" (fun () ->
              List.length (Atomic.get detail_captures) = 1);
            let parent, child = List.hd (Atomic.get detail_captures) in
            Alcotest.(check string)
              "Send targets current Detail root"
              (G.Uuid.to_string (uuid (if scenario = "navigation" then 3 else 1)))
              (G.Uuid.to_string parent);
            Alcotest.(check string)
              "child preserves source or attachment-only friendly title"
              (if scenario = "navigation"
               then "New root draft"
               else if scenario = "attachment-only"
               then "First attachment"
               else "Detail child 中文\nsecond line")
              child.title;
            if scenario = "shutdown-reply" then (
              prepare_detail_shutdown ();
              Atomic.set child_reply_release true);
            if scenario = "shutdown-mixed" then (
              prepare_detail_shutdown ();
              Alcotest.(check int)
                "held Detail reply delays termination before ordinary read"
                0 !termination_ready;
              Alcotest.(check bool)
                "held Detail reply delays host teardown before ordinary read"
                false (Atomic.get host_closed);
              open_detail_row ();
              for _ = 1 to 20 do hooks.pump () |> consume done;
              Alcotest.(check bool)
                "ordinary Detail read during shutdown does not report a failure"
                true (Option.is_none (find "text" "Unable to open block"));
              Alcotest.(check int)
                "ordinary read cancellation delays termination-ready"
                0 !termination_ready;
              Alcotest.(check bool)
                "ordinary read cancellation keeps host open"
                false (Atomic.get host_closed);
              Alcotest.(check (list string))
                "ordinary read cancellation admits no import"
                [] (Atomic.get imports_entered);
              Atomic.set child_reply_release true);
            if scenario = "shutdown-refusal" then (
              wait "first import reaches Worker" (fun () ->
                Atomic.get imports_entered <> []);
              prepare_detail_shutdown ();
              Alcotest.(check int)
                "Detail accepted batch delays termination while first import is held"
                0 !termination_ready;
              Alcotest.(check bool)
                "Detail accepted batch delays host teardown while first import is held"
                false (Atomic.get host_closed);
              open_detail_row ());
            if !staged_paths <> []
            then (
              wait "first import reaches Worker" (fun () ->
                Atomic.get imports_entered <> []);
              Alcotest.(check (list string))
                "second import waits for first terminal result"
                [ "First attachment" ]
                (Atomic.get imports_entered);
              if shutdown_detail then (
                if scenario = "shutdown-imports" then (
                  Atomic.set import_second_release false;
                  hooks.platform_event (Bytes.to_string (prepare_to_terminate_packet ()));
                  for _ = 1 to 20 do hooks.pump () |> consume done);
                if scenario = "shutdown-resync" then (
                  Atomic.set import_second_release false;
                  hooks.platform_event (Bytes.to_string (prepare_to_terminate_packet ()));
                  for _ = 1 to 20 do hooks.pump () |> consume done;
                  let reads_before = Atomic.get graph_info_queries in
                  Atomic.set resync_armed true;
                  wait "public resync push delivered during termination" (fun () ->
                    Atomic.get resync_emitted = 1);
                  for _ = 1 to 40 do hooks.pump () |> consume done;
                  Alcotest.(check int)
                    "cancelled Graph_info read does not reach Worker"
                    reads_before (Atomic.get graph_info_queries);
                  Alcotest.(check bool)
                    "resync push during termination keeps graph open"
                    true (Option.is_none (find "accessibility-identifier" "logseq-graph-open-failed"));
                  Alcotest.(check bool)
                    "resync push during termination avoids terminal surface"
                    true (Option.is_none (find "text" "Unable to open journal")));
                Alcotest.(check int)
                  "accepted batch delays termination-ready while first import is held"
                  0 !termination_ready;
                Alcotest.(check bool)
                  "accepted batch delays host teardown while first import is held"
                  false (Atomic.get host_closed);
                Alcotest.(check int)
                  "held first import has not settled"
                  0 (Atomic.get imports_finished);
                Alcotest.(check (list string))
                  "only accepted first import is in flight"
                  [ "First attachment" ]
                  (Atomic.get imports_entered);
                Alcotest.(check bool)
                  "both accepted staged sources remain owned"
                  true (List.for_all Sys.file_exists !staged_paths));
              Atomic.set import_release true;
              if shutdown_detail then (
                wait "last accepted import is in flight after first settles" (fun () ->
                  Atomic.get import_second_entered);
                for _ = 1 to 20 do hooks.pump () |> consume done;
                Alcotest.(check int)
                  "inflight last item delays termination-ready"
                  0 !termination_ready;
                Alcotest.(check bool)
                  "inflight last item delays host teardown"
                  false (Atomic.get host_closed);
                Alcotest.(check int)
                  "first settled while last item remains in flight"
                  1 (Atomic.get imports_finished);
                Alcotest.(check (list string))
                  "accepted batch order reaches both imports once"
                  [ "First attachment"; "Second attachment" ]
                  (Atomic.get imports_entered);
                Alcotest.(check bool)
                  "settled first source is cleaned while last staged source remains owned"
                  true
                  (match !staged_paths with
                   | [ first; second ] -> not (Sys.file_exists first) && Sys.file_exists second
                   | _ -> false);
                Atomic.set import_second_release true);
              wait "both imports finish" (fun () -> Atomic.get imports_finished = 2);
              if shutdown_detail then (
                wait "termination-ready follows accepted import drainage" (fun () ->
                  !termination_ready = 1);
                wait "host change follows accepted import drainage" (fun () ->
                  Atomic.get host_closed);
                for _ = 1 to 10 do hooks.pump () |> consume done;
                Alcotest.(check int)
                  "termination-ready is emitted once after drainage"
                  1 !termination_ready;
                Alcotest.(check (list string))
                  "each accepted import is requested once"
                  [ "First attachment"; "Second attachment" ]
                  (Atomic.get imports_entered);
                Alcotest.(check int)
                  "both accepted imports settle once"
                  2 (Atomic.get imports_finished);
                Alcotest.(check bool)
                  "successful accepted imports release both staged sources"
                  true (List.for_all (fun path -> not (Sys.file_exists path)) !staged_paths);
                if List.mem scenario [ "shutdown-reply"; "shutdown-mixed" ] then (
                  Alcotest.(check int)
                    "exactly one mutation is sent for the accepted attachment save"
                    1 (Atomic.get child_attempts);
                  Alcotest.(check int)
                    "committed child effect happens once"
                    1 (List.length (Atomic.get detail_captures)));
                if List.mem scenario [ "shutdown-refusal"; "shutdown-mixed"; "shutdown-resync" ] then
                  Alcotest.(check bool)
                    (if scenario = "shutdown-mixed"
                     then "mixed read cancellation preserves both durable originals"
                     else if scenario = "shutdown-resync"
                     then "resync cancellation preserves both durable originals"
                     else "Detail refusal preserves both durable originals")
                    true (List.for_all Sys.file_exists (Atomic.get durable_paths)));
              if List.mem scenario ["retry-imports";"interrupted-imports"]
              then (
                wait "failed import retains Details" (fun()->Option.is_some(find "accessibility-label" "Details"));
                Alcotest.(check bool) "local import has no user Retry" true
                  (Option.is_none(find "accessibility-label" "Retry imports"));
                dispatch(Lui_protocol.Press(Option.get(find "accessibility-label" "Details")));
                wait "retained imports keep existing entry" (fun()->Option.is_some(find "text" "Your journal entry and other attachments are kept."));
                dispatch (Lui_protocol.Press (Option.get (find "accessibility-label" "Close")));
                let rec navigation_page id =
                  let values = Option.value (Hashtbl.find_opt props id) ~default:[] in
                  if List.assoc_opt "_extension" values = Some (`String "navigation-page")
                  then List.assoc_opt "entry-id" values
                  else Option.bind (Hashtbl.find_opt parents id) navigation_page
                in
                let root_actions =
                  Option.get (find "accessibility-identifier" "root-operation-actions")
                in
                Alcotest.(check (option string))
                  "root feedback is retained inside the native root page"
                  (Some "root")
                  (Option.map Yojson.Safe.Util.to_string (navigation_page root_actions));
                let detail_actions =
                  all "accessibility-label" "Details"
                  |> List.find (fun id -> navigation_page id <> Some (`String "root"))
                in
                Alcotest.(check bool)
                  "Detail feedback belongs to its native destination"
                  true
                  (match navigation_page detail_actions with
                   | Some (`String entry) -> entry <> "root"
                   | _ -> false);
                let rec inset_owner id =
                  let values = Option.value (Hashtbl.find_opt props id) ~default:[] in
                  if List.assoc_opt "_kind" values = Some (`String "edge-inset")
                  then id
                  else inset_owner (Hashtbl.find parents id)
                in
                let root_inset = inset_owner root_actions in
                let root_body =
                  Hashtbl.fold
                    (fun id parent found ->
                       if
                         parent = root_inset
                         && List.assoc_opt "_kind" (Hashtbl.find props id)
                            = Some (`String "stack")
                       then Some id
                       else found)
                    parents
                    None
                  |> Option.get
                in
                let rec inside_body id =
                  id = root_body
                  || Option.fold
                       ~none:false
                       ~some:inside_body
                       (Hashtbl.find_opt parents id)
                in
                let root_content = timeline_title 1 in
                Alcotest.(check bool)
                  "root feedback reserves space for the retained page content"
                  true
                  (inside_body root_content);
                Alcotest.(check int)
                  "showing feedback preserves the original root content node"
                  original_root_content
                  root_content;
                Alcotest.(check bool)
                  "failed import keeps its own staged file"
                  true
                  (Sys.file_exists (List.hd !staged_paths));
                let retained_root = root_content in
                back ();
                Alcotest.(check int)
                  "Back retains the root feedback owner and its unresolved error"
                  root_actions
                  (Option.get (find "accessibility-identifier" "root-operation-actions"));
                Alcotest.(check int)
                  "feedback updates retain the root content"
                  retained_root
                  (timeline_title 1);
                enter 0;
                dispatch (Lui_protocol.Press detail_actions);
                settle_worker ();
                Alcotest.(check int)
                  "retired Detail feedback cannot start an import retry"
                  2
                  (Atomic.get imports_finished);
                Alcotest.(check bool) "local import error has no retry controls" true
                  (all "accessibility-label" "Retry imports" = []);
                Alcotest.(check int) "no implicit Import replay creates another child" 1(Atomic.get child_attempts));
              if not (List.mem scenario [ "retry-imports"; "interrupted-imports"; "selection-error"; "shutdown-imports"; "shutdown-reply"; "shutdown-refusal"; "shutdown-mixed"; "shutdown-resync" ]) then (
                wait "failed import offers explicit discard" (fun () -> Option.is_some (find "accessibility-label" "Dismiss"));
                dispatch (Lui_protocol.Press (Option.get (find "accessibility-label" "Dismiss"))));
              if List.mem scenario ["retry-imports";"interrupted-imports"] then (
                Alcotest.(check bool) "Unknown input retains its original source" true(Sys.file_exists(List.hd !staged_paths));
                Alcotest.(check bool) "successful independent input releases staging" true
                  (not(Sys.file_exists(List.nth !staged_paths 1))))
              else wait "all staging files are released" (fun()->List.for_all(fun p->not(Sys.file_exists p))!staged_paths);
              Alcotest.(check (list string))
                "imports target the newly appended child"
                (List.init 2 (fun _ -> G.Uuid.to_string child.uuid))
                (List.map G.Uuid.to_string (Atomic.get import_targets));
              if scenario = "offscreen-attachments"
              then
                Alcotest.(check bool)
                  "old completion preserves new root Composer"
                  true
                  (Option.is_some (find "text" "Keep new root draft")));
            if scenario <> "offscreen-attachments"
            then (
              wait "completion closes the entire Detail Composer after durable ACK" (fun () ->
                Option.is_none (find "accessibility-identifier" "journal-append-composer"));
              Alcotest.(check int) "child UI consumed each durable outcome" (if scenario="failure" then 2 else 1)
                (Atomic.get typed_status_acks);
              Alcotest.(check int) "child writes use the typed channel" (if scenario="failure" then 2 else 1)
                (Atomic.get typed_status_mutations);
              Alcotest.(check bool) "child completion used canonical confirmation" true (Atomic.get typed_status_confirms>=1);
              if scenario = "selection-error" then (
                open_capture ();
                Alcotest.(check bool) "completed Detail retires picker failure" true
                  (Option.is_none (find "text" "Fixture partial selection failed"));
                collapse (); back ();
                press_root "Capture";
                wait "Timeline Composer opens" (fun () -> Option.is_some (find "accessibility-identifier" "journal-capture-composer"));
                Alcotest.(check bool) "Detail picker failure cannot leak to Timeline" true
                  (Option.is_none (find "text" "Fixture partial selection failed")))))
         detail_capture;
       if Option.is_none detail_capture then (
       if check_navigation
       then (
         let root_list = Option.get (find "_extension" "journal-list") in
         let root_label = Option.get (find "text" "Timeline fixture 1") in
         Hashtbl.clear regions;
         dispatch (Lui_protocol.Press (ancestor_property root_label "press-enabled"));
         wait "Detail reaches its actual block" (fun () ->
           Option.is_some
             (find
                "accessibility-identifier"
                ("detail-block:" ^ G.Uuid.to_string (uuid 2))));
         Alcotest.(check bool)
           "covered Timeline retains its original native List node"
           true
           (Hashtbl.mem props root_list);
         Alcotest.(check bool)
           "covered Timeline retains its original row text node"
           true
           (Hashtbl.mem props root_label);
         let navigator = Option.get (find "_extension" "navigation-stack") in
         let native_event name length =
           let revision =
             List.assoc "revision" (Hashtbl.find props navigator)
             |> Yojson.Safe.Util.to_int
           in
           hooks.extension_event
             navigator
             name
             (Yojson.Safe.to_string
                (`Assoc [ "revision", `Int revision; "length", `Int length ]))
           |> consume
         in
         if check_detail_row_action
         then (
           let list =
             Hashtbl.fold
               (fun id values result ->
                  if
                    id <> root_list
                    && List.assoc_opt "_extension" values = Some (`String "journal-list")
                  then Some id
                  else result)
               props
               None
             |> Option.get
           in
           let payload =
             Yojson.Safe.to_string
               (`Assoc
                   [ "key", `String "open"
                   ; "row", `String ("block:" ^ G.Uuid.to_string (uuid 2))
                   ])
           in
           hooks.extension_event
             list
             "event"
             (Yojson.Safe.to_string
                (`Assoc
                    [ "id", `Int 1
                    ; ( "payload"
                      , `String
                          (Yojson.Safe.to_string
                             (`Assoc
                                 [ "type", `String "row_event"
                                 ; "payload", `String payload
                                 ])) )
                    ]))
           |> consume;
           wait "native context menu pushes another Detail entry" (fun () ->
             List.assoc "path" (Hashtbl.find props navigator)
             |> Yojson.Safe.Util.to_string
             |> String.split_on_char ','
             |> List.length
             |> ( = ) 2));
         if check_covered_update
         then (
           let unchanged = Option.get (find "text" "Timeline fixture 2") in
           Hashtbl.clear regions;
           Atomic.set publish_block true;
           ignore (W.send (Option.get !client) Service.Get_graph_state);
           wait "covered target receives real Worker change" (fun () ->
             Hashtbl.fold
               (fun _ values count ->
                  if List.assoc_opt "text" values = Some (`String "Updated covered row")
                        ||
                        match List.assoc_opt "payload" values with
                        | Some (`String payload) ->
                          let p = Yojson.Safe.from_string payload in
                          List.mem
                            (Yojson.Safe.Util.member "mode" p)
                            [ `String "detail-text"; `String "bounded-text" ]
                          && Yojson.Safe.Util.member "text" p = `String "Updated covered row"
                        | _ -> false
                  then count + 1
                  else count)
               props
               0
             = 2);
           List.iter
             (fun name ->
                Alcotest.(check int)
                  ("covered update keeps " ^ name ^ " builder idle")
                  0
                  (Option.value (Hashtbl.find_opt regions name) ~default:0))
             [ "root"; "timeline" ];
           Alcotest.(check int)
             "covered data rebuilds one Timeline row"
             1
             (Option.value (Hashtbl.find_opt regions "timeline-row") ~default:0);
           Alcotest.(check int)
             "covered data notifies one indexed row"
             1
             (Option.value (Hashtbl.find_opt regions "timeline-item-notify") ~default:0);
           Alcotest.(check bool)
             "unrelated row node survives covered update"
             true
             (Hashtbl.mem props unchanged);
           Alcotest.(check bool)
             "native List survives covered update"
             true
             (Hashtbl.mem props root_list);
           Hashtbl.clear regions);
         native_event "path-changed" 0;
         native_event "settled" 0;
         Alcotest.(check bool)
           "native Back retains Timeline List identity"
           true
           (Hashtbl.mem props root_list);
         List.iter
           (fun name ->
              Alcotest.(check int)
                ("push/pop does not rebuild " ^ name)
                0
                (Option.value (Hashtbl.find_opt regions name) ~default:0))
           [ "root"; "timeline"; "timeline-row" ]);
       if check_copy
       then (
         let send_copy ?(key = "copy") list row =
           let payload =
             Yojson.Safe.to_string (`Assoc [ "key", `String key; "row", `String row ])
           in
           let action =
             Yojson.Safe.to_string
               (`Assoc [ "type", `String "row_event"; "payload", `String payload ])
           in
           hooks.extension_event
             list
             "event"
             (Yojson.Safe.to_string (`Assoc [ "id", `Int 1; "payload", `String action ]))
           |> consume
         in
         let check_clipboard text send =
           clipboard_requests := [];
           send ();
           wait ("menu copies " ^ text) (fun () -> !clipboard_requests <> []);
           let request = List.hd !clipboard_requests in
           let json =
             Bytes.sub_string request 32 (Bytes.length request - 32)
             |> Yojson.Safe.from_string
           in
           Alcotest.(check string)
             "copied menu target"
             text
             Yojson.Safe.Util.(json |> member "text" |> to_string)
         in
         let list = Option.get (find "_extension" "journal-list") in
         let row = "block:" ^ G.Uuid.to_string (uuid 2) in
         let reference = "[[" ^ G.Uuid.to_string (uuid 2) ^ "]]" in
         check_clipboard "Timeline fixture 1" (fun () -> send_copy list row);
         check_clipboard reference (fun () -> send_copy ~key:"copy-reference" list row);
         clipboard_requests := [];
         send_copy list row;
         send_copy list row;
         wait "replacement ignores cancelled request response" (fun () ->
           !clipboard_requests <> []);
         press_root "Favorites";
         load_all_favorites "copy Favorites loaded";
         clipboard_requests := [];
         let favorite_row_node=Option.get (find "accessibility-identifier"
           ("favorite-open:" ^ G.Uuid.to_string (uuid 1001))) in
         let rec below id node = id=node || match Hashtbl.find_opt parents node with
           | Some parent->below id parent | None->false in
         let copy=Option.get (find ~accept:(below favorite_row_node) "text" "Copy") in
         dispatch (Lui_protocol.Press copy);
         wait "LUI Favorites menu reaches clipboard" (fun () -> !clipboard_requests<>[]);
         let copy_reference = Option.get
           (find ~accept:(below favorite_row_node) "text" "Copy reference") in
         check_clipboard reference (fun () -> dispatch (Lui_protocol.Press copy_reference));
         let page_row=Option.get (find "accessibility-identifier"
           ("favorite-open:" ^ G.Uuid.to_string (uuid 1000))) in
         Alcotest.(check bool) "page favorite has no Copy menu" false
           (Option.is_some (find ~accept:(below page_row) "text" "Copy"));
         press_root "Journals";
         let root_list = Option.get (find "_extension" "journal-list") in
         Atomic.set detail_fixture true;
         let label = Option.get (find "text" "Timeline fixture 0") in
         dispatch (Lui_protocol.Press (ancestor_property label "press-enabled"));
         wait "copy Detail loaded" (fun () ->
           Option.is_some
             (find
                "accessibility-identifier"
                ("detail-block:" ^ G.Uuid.to_string (uuid 1))));
         Alcotest.(check (option int)) "ordinary Detail first-page budget"
           (Some 128) (Atomic.get detail_initial_limit);
         let detail_list =
           Hashtbl.fold
             (fun id values found ->
                if
                  id <> root_list
                  && List.assoc_opt "_extension" values = Some (`String "journal-list")
                then Some id
                else found)
             props
             None
           |> Option.get
         in
         check_clipboard "Timeline fixture 1" (fun () -> send_copy detail_list row);
         check_clipboard reference (fun () -> send_copy ~key:"copy-reference" detail_list row);
         let current_root = ref (uuid 1) in
         let rec under owner id =
           id = owner || match Hashtbl.find_opt parents id with
           | None -> false | Some parent -> under owner parent
         in
         let rec chrome mode id =
           let values = Option.value (Hashtbl.find_opt props id) ~default:[] in
           match List.assoc_opt "payload" values with
           | Some (`String payload) when Yojson.Safe.Util.member "mode" (Yojson.Safe.from_string payload) = `String mode -> id
           | _ -> chrome mode (Hashtbl.find parents id)
         in
         let detail_body root = Hashtbl.fold (fun id values found ->
           match List.assoc_opt "_extension" values, List.assoc_opt "payload" values with
           | Some (`String "journal-list"), Some (`String payload) ->
             let open Yojson.Safe.Util in
             let p = Yojson.Safe.from_string payload in
             (match p |> member "sections" |> to_list with
              | section :: _ -> (match section |> member "rows" |> to_list with
                | row :: _ when member "style" p = `String "detail"
                  && member "key" row = `String ("block:" ^ G.Uuid.to_string root) -> Some id
                | _ -> found)
              | _ -> found)
           | _ -> found) props None in
         let current_body () =
           Option.get (detail_body !current_root)
         in
         let find_current key value =
           let rec owning_inset id =
             let values = Option.value (Hashtbl.find_opt props id) ~default:[] in
             if List.assoc_opt "edge" values = Some (`String "bottom")
             then id else owning_inset (Hashtbl.find parents id)
           in
           let owner = owning_inset (current_body ()) in
           Hashtbl.fold (fun id values found ->
             if under owner id && List.assoc_opt key values = Some (`String value)
             then Some id else found) props None
         in
         let header_copy () =
           let owner = chrome "detail" (current_body ()) in
           let trigger = Option.get (Hashtbl.fold (fun id values found ->
             if under owner id && List.assoc_opt "accessibility-label" values = Some (`String "Block options")
             then Some id else found) props None) in
           let under id = under trigger id in
           let entries = Hashtbl.fold (fun id values acc ->
             if under id && List.mem_assoc "text" values then
               (id, List.assoc "text" values) :: acc else acc) props [] in
           Alcotest.(check int) "Detail menu has only Copy" 1 (List.length entries);
           match entries with
           | [ (id, `String "Copy") ] -> id
           | _ -> Alcotest.fail "Detail menu must contain only Copy"
         in
         let respond_copy copied =
           let json = Yojson.Safe.to_string (`Assoc [ "copied", `Bool copied ]) in
           let response = Bytes.make (32 + String.length json) '\000' in
           Bytes.blit_string "LJP2" 0 response 0 4;
           Bytes.set_uint16_le response 4 2;
           Bytes.set_uint16_le response 6 29;
           Bytes.set_int32_le response 24 (Int32.of_int (String.length json));
           Bytes.blit_string json 0 response 32 (String.length json);
           hooks.platform_response (Bytes.to_string response)
         in
         let copy_header expected =
           clipboard_requests := [];
           dispatch (Lui_protocol.Press (header_copy ()));
           wait "Detail Copy progress" (fun () ->
             Option.is_some (find_current "text" "Copying block and descendants…"));
           wait "Detail header reaches shared clipboard chain" (fun () -> !clipboard_requests <> []);
           let request = List.hd !clipboard_requests in
           let json = Bytes.sub_string request 32 (Bytes.length request - 32) |> Yojson.Safe.from_string in
           Alcotest.(check string) "header targets current Detail subtree" expected
             Yojson.Safe.Util.(json |> member "text" |> to_string)
         in
         copy_header "Timeline fixture 0\n  - Timeline fixture 1";
         respond_copy true;
         wait "Detail Copy success after host acknowledgement" (fun () ->
           Option.is_some (find_current "text" "Copied block and descendants"));
         copy_header "Timeline fixture 0\n  - Timeline fixture 1";
         let retired_copy = header_copy () in
         let payload = Yojson.Safe.to_string (`Assoc [ "key", `String "open"; "row", `String row ]) in
         let action = Yojson.Safe.to_string (`Assoc [ "type", `String "row_event"; "payload", `String payload ]) in
         hooks.extension_event detail_list "event"
           (Yojson.Safe.to_string (`Assoc [ "id", `Int 1; "payload", `String action ])) |> consume;
         wait "nested Detail has its own root" (fun () ->
           Option.is_some (detail_body (uuid 2)));
         current_root := uuid 2;
         respond_copy false;
         for _ = 1 to 5 do hooks.pump () |> consume done;
         Alcotest.(check bool) "old failure never becomes a new Detail/global notice" true
           (Option.is_none (find "text" "Copy failed"));
         Alcotest.(check bool) "old success is scoped to its Detail" true
           (Option.is_none (find_current "text" "Copied block and descendants"));
         clipboard_requests := [];
         dispatch (Lui_protocol.Press retired_copy);
         for _ = 1 to 5 do hooks.pump () |> consume done;
         Alcotest.(check int) "retired toolbar cannot copy previous root" 0 (List.length !clipboard_requests);
         copy_header "Timeline fixture 1";
         respond_copy false;
         wait "Detail Copy failure remains visible" (fun () ->
           Option.is_some (find_current "text" "Copy failed: Clipboard write was not acknowledged."));
         copy_header "Timeline fixture 1";
         respond_copy true;
         wait "retry succeeds without the previous failure" (fun () ->
           Option.is_some (find_current "text" "Copied block and descendants")
           && Option.is_none (find_current "text" "Copy failed: Clipboard write was not acknowledged."));
         Atomic.set coordination_release_entered false;
         Atomic.set coordination_release_allowed false;
         let packet = Bytes.make 32 '\000' in
         Bytes.blit_string "LJP2" 0 packet 0 4;
         Bytes.set_uint16_le packet 4 2;
         Bytes.set_uint16_le packet 6 12;
         hooks.platform_event (Bytes.to_string packet);
         wait "termination unregister reaches Worker" (fun () -> Atomic.get coordination_release_entered);
         wait "termination also closes legacy selection" (fun () -> Atomic.get picker_returned);
         for _ = 1 to 5 do hooks.pump () |> consume done;
         Alcotest.(check int) "no termination-ready before unregister ACK" 0 !termination_ready;
         Atomic.set coordination_release_allowed true;
         wait "termination-ready follows exact unregister ACK" (fun () -> !termination_ready = 1);
         for _ = 1 to 5 do hooks.pump () |> consume done;
         Alcotest.(check int) "termination-ready is emitted once" 1 !termination_ready)
       else if Option.is_some media_rows
       then (
         let count = Option.get media_rows in
         let all key value =
           Hashtbl.fold
             (fun id values ids ->
                if List.assoc_opt key values = Some (`String value)
                   || (key = "text" && match List.assoc_opt "payload" values with
                          | Some (`String payload) ->
                            let p = Yojson.Safe.from_string payload in
                            List.mem
                              (Yojson.Safe.Util.member "mode" p)
                              [ `String "detail-text"; `String "bounded-text" ]
                         && Yojson.Safe.Util.member "text" p = `String value
                       | _ -> false)
                then id :: ids
                else ids)
             props
             []
         in
         let settle () =
           for _ = 1 to 12 do
             hooks.pump () |> consume;
             Unix.sleepf 0.001
           done
         in
         let list_node = Option.get (find "_extension" "journal-list") in
         for n = 0 to count - 1 do
           let label =
             Option.get (find "text" (Printf.sprintf "Timeline fixture %d" n))
           in
           dispatch (Lui_protocol.Appear (ancestor_property label "appear-enabled"));
           wait "metadata delivered to mounted root" (fun () ->
             List.mem (List.nth roots n) (Atomic.get queried));
           settle ()
         done;
         let waiting = all "text" "Waiting for file" in
         Alcotest.(check int)
           "one mounted asset slot per root"
           count
           (List.length waiting);
         let shown_count = if shared_media then 2 else 1 in
         let rec within node ancestor =
           node = ancestor
           ||
           match Hashtbl.find_opt parents node with
           | None -> false
           | Some parent -> within parent ancestor
         in
         let rec waiting_for_row node =
           match
             List.find_opt (fun id -> within id node) (all "text" "Waiting for file")
           with
           | Some id -> id
           | None -> waiting_for_row (Hashtbl.find parents node)
         in
         for n = 0 to shown_count - 1 do
           let title =
             Option.get (find "text" (Printf.sprintf "Timeline fixture %d" n))
           in
           let id = waiting_for_row title in
           dispatch (Lui_protocol.Appear (ancestor_property id "appear-enabled"));
           wait "foreground demand delivered" (fun () ->
             List.length (Atomic.get demands) = n + 1);
           settle ()
         done;
         settle ();
         Alcotest.(check bool) "visible media uses typed demand admission" true(Atomic.get typed_asset_demands>=shown_count);
         let title_ids =
           List.init count (fun n ->
             let title = Printf.sprintf "Timeline fixture %d" n in
             title, Option.get (find "text" title))
         in
         let publish availability =
           let delivered = Atomic.get media_delivered in
           Atomic.set
             media_notices
             (List.map
                (fun (consumer, asset) ->
                   Service.Asset_availability { consumer; asset; descriptor=media_descriptor asset; availability })
                (Atomic.get demands));
           ignore (W.send (Option.get !client) Service.Get_graph_state);
           wait "public media notices delivered" (fun () ->
             Atomic.get media_delivered = delivered + shown_count)
         in
         let check_isolated label =
           List.iter
             (fun name ->
                Alcotest.(check int)
                  (label ^ " " ^ name)
                  0
                  (Option.value (Hashtbl.find_opt regions name) ~default:0))
             [ "root"; "timeline"; "timeline-row" ];
           Alcotest.(check bool)
             (label ^ " retained native list")
             true
             (Hashtbl.mem props list_node);
           List.iter
             (fun (title, id) ->
                Alcotest.(check bool)
                  (label ^ " retains row text " ^ title)
                  true
                  (let values = Hashtbl.find props id in
                   List.assoc_opt "text" values = Some (`String title)
                   || match List.assoc_opt "payload" values with
                      | Some (`String payload) ->
                        Yojson.Safe.Util.member "text" (Yojson.Safe.from_string payload) = `String title
                      | _ -> false))
             title_ids
         in
         let check_media_counts label changed =
           List.iter
             (fun (name, expected) ->
                Alcotest.(check int)
                  (label ^ " " ^ name)
                  expected
                  (Option.value (Hashtbl.find_opt regions name) ~default:0))
             [ "media-structure-compare", changed
             ; "media-structure-notify", 0
             ; "media-structure-build", 0
             ; "media-item-compare", changed
             ; "media-item-notify", changed
             ; "media-item-build", changed
             ];
           check_isolated label
         in
         let record label =
           Printf.printf "MEDIA_PHASE N=%d shared=%b %s" count shared_media label;
           Hashtbl.to_seq regions
           |> List.of_seq
           |> List.sort compare
           |> List.iter (fun (name, n) -> Printf.printf " %s=%d" name n);
           Printf.printf "\n%!"
         in
         if check_point_read_owner then (
           if check_media_change_ack then (
             Atomic.set changes_acknowledged false;
             Atomic.set hold_changed_media_fact true;
             if media_change_descendant then (
               Atomic.set media_reference_changed true;
               Atomic.set fail_media_listings media_descendant_failure;
               Atomic.set hold_media_descendant true));
           Atomic.set publish_block true;
           ignore(W.send(Option.get !client)Service.Get_graph_state);
           wait "resource dependency point read reaches actual Worker" (fun()->Atomic.get point_reads>0);
           if check_media_change_ack then (
             wait "actual Media Facts reply is held" (fun()->Atomic.get changed_media_fact_entered);
             wait "other actual graph consumers remain live" (fun()->Atomic.get changed_other_fact_completed>0);
             for _=1 to 100 do hooks.pump() |> consume;Unix.sleepf 0.001 done;
             Alcotest.(check bool) "Changes ACK waits for Media DTO application" false
               (Atomic.get changes_acknowledged);
             Atomic.set changed_media_fact_release true;
             if media_change_descendant then (
               wait "Media DTO actually plans its typed listing descendant" (fun()->Atomic.get media_descendant_entered);
               for _=1 to 100 do hooks.pump() |> consume;Unix.sleepf 0.001 done;
               Alcotest.(check bool) "Changes ACK waits for the derived Media listing" false
                 (Atomic.get changes_acknowledged);
               Atomic.set media_descendant_release true);
             if media_change_failure || media_descendant_failure then (
               Alcotest.(check bool) "local Media failure offers no Retry" true
                 (Option.is_none(find "text" "Retry attachments"));
               if media_change_retire then (
                 wait "automatic Media recovery is genuinely in flight" (fun()->Atomic.get failed_media_recovery_entered);
                 Alcotest.(check bool) "unapplied recovery keeps Changes unACKed" false(Atomic.get changes_acknowledged);
                 hooks.extension_event list_node "event"
                   (Yojson.Safe.to_string(`Assoc["id",`Int 1;"payload",`String
                     (Yojson.Safe.to_string(`Assoc["type",`String "visible_range";"first",`Int 2;"last",`Int(count+1)]))])) |> consume;
                 Atomic.set failed_media_recovery_release true;
                 let pulls=Atomic.get change_pull_reads in
                 Atomic.set publish_block true;
                 ignore(W.send(Option.get !client)Service.Get_graph_state);
                 wait "retirement receives another actual Changes delivery" (fun()->Atomic.get change_pull_reads>pulls);
                 wait "retired interest no longer blocks Changes" (fun()->Atomic.get changes_acknowledged))
               else wait "automatic Media recovery applies before Changes ACK" (fun()->Atomic.get changes_acknowledged))
             else wait "Changes ACK progresses after Media DTO and descendants apply"
               (fun()->Atomic.get changes_acknowledged))
         ) else if check_media_rebind then (
           Atomic.set acquire_release true;
           publish(Service.Asset.Ready "before-rebind");
           wait "ordinary file is rendered before binding retirement" (fun()->
             Option.is_some(find "path" "/tmp/targeted-media.png"));
           let old=Option.get(Atomic.get coordination_registration) in
           let before=Atomic.get typed_asset_demands and acquired=Atomic.get acquire_entered in
           Atomic.set coordination_release_entered false;
           Atomic.set coordination_release_allowed false;
           W.Session_context.emit(Option.get !worker_context)
             ~topic:(Journal_worker_ids.Worker.Push_topic.of_int 7)
             (Service.Coordination_updates[Coordination_revoked(old,"synthetic authority handover")]);
           wait "old binding reaches real unregister" (fun()->Atomic.get coordination_release_entered);
           wait "retired binding cannot leave an ordinary old file rendered" (fun()->
             Option.is_none(find "path" "/tmp/targeted-media.png"));
           Atomic.set coordination_release_allowed true;
           wait "a distinct binding registers without changing UI scope" (fun()->
             Option.exists((<>)old)(Atomic.get coordination_registration));
           wait "visible ordinary media renews its typed demand without appearance replay" (fun()->
             Atomic.get typed_asset_demands=before+shown_count);
           let consumer,asset=List.hd(Atomic.get demands) in
           W.Session_context.emit(Option.get !worker_context) ~topic:Service.asset_topic
             (Service.Asset_notice(scope,Asset_availability{consumer;asset;descriptor=media_descriptor asset;availability=Ready "after-rebind"}));
           wait "new binding acquires a new actual display lease" (fun()->
             Atomic.get acquire_entered=acquired+1 && Option.is_some(find "path" "/tmp/targeted-media.png")))
         else match media_navigation with
         | Some scenario ->
           let native_range first last =
             hooks.extension_event
               list_node
               "event"
               (Yojson.Safe.to_string
                  (`Assoc
                      [ "id", `Int 1
                      ; ( "payload"
                        , `String
                            (Yojson.Safe.to_string
                               (`Assoc
                                   [ "type", `String "visible_range"
                                   ; "first", `Int first
                                   ; "last", `Int last
                                   ])) )
                      ]))
             |> consume;
             settle ()
           in
           let native_path length =
             let navigator = Option.get (find "_extension" "navigation-stack") in
             let payload () =
               let revision =
                 List.assoc "revision" (Hashtbl.find props navigator)
                 |> Yojson.Safe.Util.to_int
               in
               Yojson.Safe.to_string
                 (`Assoc [ "revision", `Int revision; "length", `Int length ])
             in
             hooks.extension_event navigator "path-changed" (payload ()) |> consume;
             (* Swift completes with the latest owner reply revision, since
                path-changed synchronously publishes a new authoritative path. *)
             hooks.extension_event navigator "settled" (payload ()) |> consume;
             settle ()
           in
           let previews () = all "_extension" "journal-image-preview" in
           let preview_has_path id =
             let open Yojson.Safe.Util in
             match List.assoc_opt "payload" (Hashtbl.find props id) with
             | Some (`String json) ->
               Yojson.Safe.from_string json
               |> member "items"
               |> to_list
               |> List.exists (fun item ->
                 member "path" item = `String "/tmp/targeted-media.png")
             | _ -> false
           in
           let files () =
             all "path" "/tmp/targeted-media.png"
             @ List.filter preview_has_path (previews ())
           in
           let dismiss_preview node =
             hooks.extension_event
               node
               "event"
               (Yojson.Safe.to_string
                  (`Assoc [ "id", `Int 1; "payload", `String {|{"type":"dismiss"}|} ]))
             |> consume
           in
           let push () =
             if
               List.mem
                 scenario
                 [ `Detail_range_exit
                 ; `Detail_range_reentry
                 ; `Detail_shared
                 ; `Detail_pending
                 ; `Detail_offscreen
                 ; `Detail_graph
                 ; `Detail_preview
                 ]
             then Atomic.set detail_fixture true;
             let title = List.assoc "Timeline fixture 0" title_ids in
             dispatch (Lui_protocol.Press (ancestor_property title "press-enabled"));
             settle ()
           in
           let appear_with_ancestors id boundary =
             let rec chain id result =
               if id = boundary
               then result
               else (
                 let result =
                   if
                     List.assoc_opt
                       "appear-enabled"
                       (Option.value (Hashtbl.find_opt props id) ~default:[])
                     = Some (`Bool true)
                   then id :: result
                   else result
                 in
                 match Hashtbl.find_opt parents id with
                 | None -> result
                 | Some parent -> chain parent result)
             in
             let nodes = chain id [] in
             let nodes = if scenario = `Leaf_first then List.rev nodes else nodes in
             List.iter (fun node -> dispatch (Lui_protocol.Appear node)) nodes
           in
           let appear_detail () =
             let detail_list =
               List.find (fun id -> id <> list_node) (all "_extension" "journal-list")
             in
             List.iter
               (fun id ->
                  if within id detail_list then appear_with_ancestors id detail_list)
               (files ());
             settle ()
           in
           publish (Ready "fixture-ready");
           wait "Acquire has entered" (fun () -> Atomic.get acquire_entered >= 1);
           if scenario = `Opening
           then (
             push ();
             native_range 0 (count + 1);
             native_path 0);
           let stale_acquire = scenario = `Late || scenario = `Late_graph in
           if scenario = `Late then native_range 2 (count + 1);
           if scenario = `Late_graph
           then (
             push ();
             W.Session_context.emit
               (Option.get !worker_context)
               ~topic:Service.graph_state_topic
               (Service.Graph_state_changed
                  { generation = 2
                  ; graph_id = Some (uuid 900)
                  ; phase = Graph_open
                  ; error = None
                  });
             settle ());
           Atomic.set acquire_release true;
           if stale_acquire
           then (
             wait "retired acquire releases returned file" (fun () ->
               Atomic.get released_files = 1);
             Alcotest.(check int)
               "retired acquire cannot publish path"
               0
               (List.length (files ())))
           else (
             wait "navigation retains Acquire completion" (fun () ->
               List.length (files ()) = shown_count);
             let ready_ids = files () in
             let acquired = Atomic.get acquire_entered in
             let assert_ready label =
               Alcotest.(check int)
                 (label ^ " releases no retained file")
                 0
                 (Atomic.get released_files);
               Alcotest.(check int)
                 (label ^ " releases no retained demand")
                 0
                 (Atomic.get released_demands);
               Alcotest.(check int)
                 (label ^ " does not reacquire")
                 acquired
                 (Atomic.get acquire_entered);
               List.iter
                 (fun id ->
                    Alcotest.(check bool)
                      (label ^ " preserves original ready leaf")
                      true
                      (Hashtbl.mem props id))
                 ready_ids;
               check_isolated label
             in
             Hashtbl.clear regions;
             assert_ready "Acquire across navigation";
             match scenario with
             | `Ready | `Opening ->
               for _ = 1 to 3 do
                 push ();
                 assert_ready "covered ready Timeline";
                 native_range 0 (count + 1);
                 native_path 0;
                 assert_ready "natural Back without appearance replay"
               done
             | `Detail_range_exit
             | `Detail_range_reentry
             | `Detail_shared
             | `Detail_pending
             | `Detail_offscreen
             | `Detail_graph
             | `Detail_preview ->
               push ();
               wait "Detail with child mounts" (fun () ->
                 List.length (all "_extension" "journal-list") = 2);
               appear_detail ();
               let detail_list =
                 List.find (fun id -> id <> list_node) (all "_extension" "journal-list")
               in
               let child_label () =
                 List.find
                   (fun id -> within id detail_list)
                   (all "text" "Timeline fixture 1")
               in
               if scenario = `Detail_shared
               then (
                 let timeline_child =
                   List.find
                     (fun id -> within id list_node)
                     (all "text" "Timeline fixture 1")
                 in
                 appear_with_ancestors (waiting_for_row timeline_child) list_node);
               let hidden = waiting_for_row (child_label ()) in
               appear_with_ancestors hidden detail_list;
               wait "child has real demand" (fun () ->
                 List.length (Atomic.get demands) = 2);
               let consumer, asset =
                 List.find
                   (fun (_, asset) -> not (G.Uuid.equal asset (uuid 20000)))
                   (Atomic.get demands)
               in
               let child_ready ?(consumer=consumer) () =
                 W.Session_context.emit
                   (Option.get !worker_context)
                   ~topic:Service.asset_topic
                   (Service.Asset_notice
                      ( scope
                      , Service.Asset_availability
                          { consumer; asset; descriptor=media_descriptor asset; availability = Ready "child-ready" } ))
               in
               let matching_child_files () =
                 Hashtbl.fold(fun id fields found->
                   match List.assoc_opt "accessibility-identifier" fields with
                   |Some(`String identifier) when String.starts_with ~prefix:"journal-media:" identifier->
                     let logical=String.sub identifier 14(String.length identifier-14) in
                     if String.ends_with ~suffix:(":"^logical)consumer
                     then id::found else found
                   |_->found)props []
               in
               let child_files()=List.filter(fun id->within id detail_list)(matching_child_files()) in
               if scenario = `Detail_pending then Atomic.set acquire_release false;
               child_ready ();
               wait "child Acquire entered" (fun () -> Atomic.get acquire_entered = 2);
               if scenario <> `Detail_pending
               then
                 wait "child Ready acquired" (fun () -> List.length (child_files ()) = 1);
               let old_leaf =
                 if scenario = `Detail_pending then hidden else List.hd (child_files ())
               in
               if scenario = `Detail_preview
               then (
                 dispatch (Lui_protocol.Press old_leaf);
                 settle ();
                 Alcotest.(check int) "child preview opens" 1 (List.length (previews ())));
               native_range 2 (count + 1);
               let before_released = Atomic.get released_files in
               let before_demands = Atomic.get released_demands in
               let detail_event payload =
                 hooks.extension_event
                   detail_list
                   "event"
                   (Yojson.Safe.to_string
                      (`Assoc
                          [ "id", `Int 1
                          ; "payload", `String (Yojson.Safe.to_string payload)
                          ]))
                 |> consume;
                 settle ()
               in
               let child_range visible =
                 detail_event
                   (`Assoc
                       [ "type", `String "visible_range"
                       ; "first", `Int 0
                       ; "last", `Int (if visible then 2 else 1)
                       ])
               in
               child_range false;
               if scenario = `Detail_preview
               then (
                 Alcotest.(check int) "offscreen preview retains its child lease"
                   0 (Atomic.get released_files - before_released);
                 Alcotest.(check int) "offscreen child keeps its open preview"
                   1 (List.length (previews ()));
                 dismiss_preview (List.hd (previews ()));
                 settle ());
               if scenario = `Detail_pending
               then (
                 Alcotest.(check int)
                   "pending retired child cannot publish a file"
                   2
                   (List.length (files ()));
                 Atomic.set acquire_release true);
               if scenario = `Detail_shared
               then (
                 Alcotest.(check int)
                   "Timeline owner retains shared child lease"
                   0
                   (Atomic.get released_files - before_released);
                 Alcotest.(check bool)
                   "shared asset stays Ready in Timeline"
                   true
                   (List.exists
                      (fun id -> within id list_node)
                      (matching_child_files ()));
                 native_range 3 (count + 1));
               wait "retired child releases last file" (fun () ->
                 Atomic.get released_files - before_released = 1);
               Alcotest.(check int)
                 "retired child releases last demand once"
                 1
                 (Atomic.get released_demands - before_demands);
                   Printf.printf
                     "REVIEW_RANGE_EXIT acquired=%d released=%d range_release_delta=%d \
                      files=%d\n\
                      %!"
                 (Atomic.get acquire_entered)
                 (Atomic.get released_files)
                 (Atomic.get released_files - before_released)
                 (List.length (files ()));
               dispatch (Lui_protocol.Appear old_leaf);
               child_ready ();
               settle ();
               Alcotest.(check int)
                 "removed leaf and late Ready cannot reacquire"
                 2
                 (Atomic.get acquire_entered);
               if scenario = `Detail_preview
               then
                 Alcotest.(check int)
                   "dismissed offscreen child removes preview path"
                   0
                   (List.length (previews ()));
               if scenario = `Detail_range_reentry
               then (
                 child_range true;
                 wait "visible child remounts" (fun () ->
                   all "text" "Timeline fixture 1"
                   |> List.exists (fun id -> within id detail_list));
                 appear_with_ancestors (waiting_for_row (child_label ())) detail_list;
                 wait "visible child sends one new demand" (fun () ->
                   List.length (Atomic.get demands) = 3);
                 let fresh_consumer=List.find(fun(_,id)->G.Uuid.equal id asset)(Atomic.get demands) |> fst in
                 child_ready ~consumer:fresh_consumer ();
                 wait "visible child acquires fresh lease" (fun () ->
                   Atomic.get acquire_entered = 3 && List.length (child_files ()) = 1);
                 Alcotest.(check bool)
                   "visible child gets a fresh native leaf"
                   true
                   (List.hd (child_files ()) <> old_leaf);
                 child_range false;
                 wait "second range exit releases fresh child lease" (fun () ->
                   Atomic.get released_files = before_released + 2));
               if scenario = `Detail_graph
               then (
                 Atomic.set graph_generation 2;
                 ignore (W.send (Option.get !client) Service.Get_graph_state);
                 wait "graph invalidation removes all old paths" (fun () -> files () = []);
                 wait "graph invalidation releases remaining root" (fun () ->
                   Atomic.get released_files = 2);
                 child_ready ();
                 settle ();
                 Alcotest.(check int)
                   "old child notice cannot cross graph"
                   2
                   (Atomic.get acquire_entered))
               else (
                 native_path 0;
                 wait "entry retirement releases remaining root" (fun () ->
                   Atomic.get released_files = if scenario = `Detail_range_reentry then 3 else 2))
             | `Preview_offscreen
             | `Preview_navigation
             | `Preview_detail_pop
             | `Preview_graph
             | `Preview_invalidated
             | `Preview_repeat
             | `Preview_replaced
             | `Preview_duplicate ->
               let image =
                 if scenario = `Preview_detail_pop
                 then (
                   push ();
                   appear_detail ();
                   let detail_list =
                     List.find
                       (fun id -> id <> list_node)
                       (all "_extension" "journal-list")
                   in
                   List.find (fun id -> within id detail_list) (files ()))
                 else List.hd (files ())
               in
               let open_preview () =
                 dispatch (Lui_protocol.Press image);
                 settle ();
                 List.hd (previews ())
               in
               let preview = open_preview () in
               Alcotest.(check bool)
                 "preview publishes acquired path"
                 true
                 (preview_has_path preview);
               if scenario = `Preview_repeat
               then
                 for _ = 1 to 3 do
                   dismiss_preview (List.hd (previews ()));
                   settle ();
                   Alcotest.(check int)
                     "closing preview keeps visible row file"
                     0
                     (Atomic.get released_files);
                   ignore (open_preview ())
                 done;
               if scenario = `Preview_navigation
               then (
                 push ();
                 appear_detail ());
               if scenario = `Preview_invalidated
               then (
                 publish
                   (Service.Asset.Failed
                      { failure = Network; attempts = 1; retry_scheduled = false });
                 settle ();
                 Alcotest.(check bool)
                   "late Failed retains successful preview URL"
                   true
                   (List.mem preview (previews ()) && preview_has_path preview);
                 Alcotest.(check int)
                   "late Failed releases no successful file"
                   0
                   (Atomic.get released_files);
                 Alcotest.(check int)
                   "late Failed releases no preview demand"
                   0
                   (Atomic.get released_demands);
                 Alcotest.(check int)
                   "late Failed cannot reacquire successful file"
                   acquired
                   (Atomic.get acquire_entered))
               else (
                 native_range 2 (count + 1);
                 settle ();
                 Alcotest.(check int)
                   "open preview retains valid file reference"
                   0
                   (Atomic.get released_files);
                 Alcotest.(check int)
                   "open preview retains its demand"
                   0
                   (Atomic.get released_demands);
                 Alcotest.(check int)
                   "preview reuses current acquired file"
                   acquired
                   (Atomic.get acquire_entered));
               if scenario = `Preview_duplicate
               then (
                 ignore (open_preview ());
                 Alcotest.(check int)
                   "repeated offscreen selection retains its lease"
                   0
                   (Atomic.get released_files);
                 Alcotest.(check bool)
                   "repeated selection publishes valid preview"
                   true
                   (List.for_all preview_has_path (previews ())));
               if scenario = `Preview_replaced
               then (
                 let reads = List.length (Atomic.get queried) in
                 Atomic.set changes_acknowledged false;
                 Atomic.set media_checksum 'b';
                 Atomic.set media_metadata_changed true;
                 W.Session_context.emit
                   (Option.get !worker_context)
                   ~topic:Service.invalidation_topic
                   (Service.Graph_pushes [scope, Worker_pure_data.Changes_available {generation="g";through="p2"}]);
                 wait "metadata changes acknowledged" (fun () ->
                   Atomic.get changes_acknowledged);
                 settle ();
                 Alcotest.(check bool)
                   "same UUID metadata retains preview URL"
                   true
                   (List.mem preview (previews ()) && preview_has_path preview);
                 Alcotest.(check int)
                   "metadata window does not read successful File again"
                   reads
                   (List.length (Atomic.get queried));
                 Alcotest.(check int)
                   "metadata window releases no file"
                   0
                   (Atomic.get released_files);
                 Alcotest.(check int)
                   "metadata window releases no demand"
                   0
                   (Atomic.get released_demands);
                 Alcotest.(check int)
                   "metadata window cannot reacquire successful file"
                   acquired
                   (Atomic.get acquire_entered));
               if scenario = `Preview_graph
               then (
                 Atomic.set graph_generation 2;
                 ignore (W.send (Option.get !client) Service.Get_graph_state);
                 wait "graph retirement clears preview and row paths" (fun () ->
                   files () = []))
               else if scenario = `Preview_detail_pop
               then native_path 0
               else (
                 let current = previews () in
                 List.iter (fun node -> dismiss_preview node) current;
                 settle ();
                 if scenario = `Preview_navigation
                 then (
                   Alcotest.(check int)
                     "closing preview retains Detail owner"
                     0
                     (Atomic.get released_files);
                   native_path 0);
                 if scenario = `Preview_invalidated then native_range 2 (count + 1));
               wait "closing last preview releases file" (fun () ->
                 Atomic.get released_files = 1);
               Alcotest.(check int)
                 "closed preview leaves no path"
                 0
                 (List.length (files ()));
               Alcotest.(check int)
                 "closed preview releases demand once"
                 1
                 (Atomic.get released_demands);
               dismiss_preview preview;
               publish (Ready "fixture-ready");
               settle ();
               Alcotest.(check int)
                 "duplicate dismissal and stale Ready cannot reacquire"
                 acquired
                 (Atomic.get acquire_entered);
               Alcotest.(check int)
                 "duplicate dismissal releases exactly once"
                 1
                 (Atomic.get released_files)
             | `Restore_early ->
               push ();
               wait "Detail mounts" (fun () ->
                 List.length (all "_extension" "journal-list") = 2);
               appear_detail ();
               native_range 2 (count + 1);
               Alcotest.(check int)
                 "Detail retains root after Timeline offscreen"
                 0
                 (Atomic.get released_files);
               native_range 0 (count + 1);
               List.iter
                 (fun id ->
                    if within id list_node then appear_with_ancestors id list_node)
                 (files ());
               settle ();
               native_path 0;
               Printf.printf
                 "REVIEW_EARLY_RETURN releases=%d demands_released=%d files=%d\n%!"
                 (Atomic.get released_files)
                 (Atomic.get released_demands)
                 (List.length (files ()));
               Alcotest.(check int)
                 "visible returning Timeline retains acquired lease"
                 0
                 (Atomic.get released_files);
               Alcotest.(check int)
                 "visible returning Timeline stays Ready"
                 shown_count
                 (List.length (files ()));
               Alcotest.(check int)
                 "returning Timeline preserves its demand"
                 0
                 (Atomic.get released_demands);
               Alcotest.(check int)
                 "returning Timeline does not reacquire"
                 acquired
                 (Atomic.get acquire_entered);
               List.iter
                 (fun id ->
                    Alcotest.(check bool)
                      "returning Timeline keeps original ready leaf"
                      true
                      (Hashtbl.mem props id))
                 ready_ids
             | `Owners | `Leaf_first ->
               push ();
               wait "Detail mounts" (fun () ->
                 List.length (all "_extension" "journal-list") = 2);
               appear_detail ();
               let detail_list =
                 List.find (fun id -> id <> list_node) (all "_extension" "journal-list")
               in
               hooks.extension_event
                 detail_list
                 "event"
                 (Yojson.Safe.to_string
                    (`Assoc
                        [ "id", `Int 1
                        ; ( "payload"
                          , `String
                              (Yojson.Safe.to_string
                                 (`Assoc
                                     [ "type", `String "row_event"
                                     ; ( "payload"
                                       , `String
                                           (Yojson.Safe.to_string
                                              (`Assoc
                                                  [ "key", `String "open"
                                                  ; ( "row"
                                                    , `String
                                                        ("block:"
                                                         ^ G.Uuid.to_string (uuid 1)) )
                                                  ])) )
                                     ])) )
                        ]))
               |> consume;
               wait "same block has two distinct entries" (fun () ->
                 List.length (all "_extension" "journal-list") = 3);
               let upper =
                 List.find
                   (fun id -> id <> list_node && id <> detail_list)
                   (all "_extension" "journal-list")
               in
               List.iter
                 (fun id -> if within id upper then appear_with_ancestors id upper)
                 (files ());
               settle ();
               native_range 2 (count + 1);
               Alcotest.(check int)
                 "covered entries keep one shared controller acquire"
                 acquired
                 (Atomic.get acquire_entered);
               Alcotest.(check int)
                 "root offscreen cannot release live Detail lease"
                 0
                 (Atomic.get released_files);
               native_path 1;
               Alcotest.(check int)
                 "one retired entry preserves other Detail lease"
                 0
                 (Atomic.get released_files);
               native_path 0;
               wait "last presentation releases shared root lease" (fun () ->
                 Atomic.get released_files = 1);
               Alcotest.(check int)
                 "last owner releases one demand"
                 1
                 (Atomic.get released_demands);
               Alcotest.(check int) "released path is absent" 0 (List.length (files ()))
             | `Offscreen | `Shared ->
               native_range 2 (count + 1);
               wait "true offscreen releases exactly one file" (fun () ->
                 Atomic.get released_files = 1);
               Alcotest.(check int)
                 "true offscreen releases one consumer"
                 1
                 (Atomic.get released_demands);
               Alcotest.(check int)
                 "other shared-root consumer survives"
                 (shown_count - 1)
                 (List.length (files ()));
               publish (Ready "fixture-ready");
               settle ();
               Alcotest.(check int)
                 "old offscreen Ready cannot reacquire"
                 acquired
                 (Atomic.get acquire_entered)
             | `Late | `Late_graph -> assert false
             | `Disposed ->
               let module Session = Logseq_db_worker_lui.Journal_worker_session in
               let config = Journal_startup.decode (Bytes.of_string startup) |> Result.get_ok in
               let session = Session.acquire Headless service config |> Result.get_ok in
               Fun.protect
                 ~finally:(fun () ->
                   Atomic.set coordination_release_allowed true;
                   Session.release session Headless)
                 (fun () ->
                   settle_worker ();
                   let registration = Option.get (Atomic.get coordination_registration) in
                   Atomic.set coordination_release_entered false;
                   Atomic.set coordination_release_allowed false;
                   ignore (hooks.dispose ());
                   wait "disposal admits unregister before any headless pump"
                     (fun () -> Atomic.get coordination_release_entered);
                   Alcotest.(check int) "disposing removes native root" 0 (hooks.root_node ());
                   let released = ref false in
                   let unsubscribe = Session.subscribe session ~wakeup:ignore (function
                     | W.Response { outcome = Completed (Service.Coordination_released id); _ }
                       when id = registration -> released := true
                     | _ -> ()) in
                   Fun.protect ~finally:unsubscribe (fun () ->
                     Atomic.set coordination_release_allowed true;
                     wait "headless pump receives the exact unregister acknowledgement"
                       (fun () -> Session.pump session; !released);
                     Alcotest.(check bool) "coordinator retired while worker remains alive" true
                       (Atomic.get coordination_registration = None && not (Atomic.get shutdown_called));
                     Alcotest.(check int) "retired coordinator cannot remount the UI" 0
                       (hooks.root_node ())))
             | `Graph ->
               push ();
               Atomic.set graph_generation 2;
               ignore (W.send (Option.get !client) Service.Get_graph_state);
               wait "graph switch releases all retained leases" (fun () ->
                 Atomic.get released_files = shown_count);
               wait "graph switch removes old paths" (fun () -> files () = []);
               publish (Ready "fixture-ready");
               settle ();
               Alcotest.(check int)
                 "old graph Ready cannot reacquire"
                 acquired
                 (Atomic.get acquire_entered))
         | None ->
           Hashtbl.clear regions;
           publish
             (Service.Asset.Failed
                { failure = Network; attempts = 1; retry_scheduled = false });
           settle ();
           wait "Failed updates only the demanded slots" (fun () ->
             List.length (all "text" "Unable to download file") = shown_count);
           settle ();
           record "failed";
           check_media_counts "Failed" shown_count;
           Hashtbl.clear regions;
           let failed = Option.get (find "text" "Unable to download file") in
           let failed_parent = Hashtbl.find parents failed in
           let retry =
             List.find
               (fun id -> Hashtbl.find_opt parents id = Some failed_parent)
               (all "text" "Retry")
           in
           dispatch (Lui_protocol.Press retry);
           wait "Retry sends a real asset retry command" (fun () ->
             Atomic.get retries = 1);
           wait "Retry restores waiting presentation" (fun () ->
             List.length (all "text" "Unable to download file") = shown_count - 1);
           settle ();
           record "retry";
           check_media_counts "Retry" 1;
           Hashtbl.clear regions;
           publish (Ready "fixture-ready");
           wait "Ready enters real Acquire before completion" (fun () ->
             Atomic.get acquire_entered >= 1
             && List.length (all "text" "Loading") = shown_count);
           settle ();
           record "ready";
           check_media_counts "Ready" shown_count;
           Alcotest.(check int)
             "Acquire held: file is not installed yet"
             0
             (List.length (all "path" "/tmp/targeted-media.png"));
           Hashtbl.clear regions;
           Atomic.set acquire_release true;
           wait "Acquire completion installs file" (fun () ->
             List.length (all "path" "/tmp/targeted-media.png") = shown_count);
           settle ();
           record "acquired";
           check_media_counts "Acquire" shown_count;
           let acquired = Atomic.get acquire_entered in
           Hashtbl.clear regions;
           publish (Ready "fixture-ready");
           settle ();
           record "duplicate";
           check_media_counts "duplicate Ready" 0;
           Alcotest.(check int)
             "duplicate Ready does not reacquire"
             acquired
             (Atomic.get acquire_entered);
           List.iter
             (fun name ->
                Alcotest.(check int)
                  ("duplicate " ^ name)
                  0
                  (Option.value (Hashtbl.find_opt regions name) ~default:0))
             [ "media-structure-notify"
             ; "media-structure-build"
             ; "media-item-notify"
             ; "media-item-build"
             ];
           press_root "Favorites";
           wait "unmount removes acquired images" (fun () ->
             all "path" "/tmp/targeted-media.png" = []);
           Hashtbl.clear regions;
           publish (Ready "fixture-ready");
           settle ();
           Alcotest.(check int)
             "unmounted late Ready cannot recreate images"
             0
             (List.length (all "path" "/tmp/targeted-media.png"));
           Atomic.set graph_generation 2;
           ignore (W.send (Option.get !client) Service.Get_graph_state);
           settle ();
           wait "graph reset releases acquired leases" (fun () ->
             Atomic.get released_files >= shown_count);
           publish (Ready "fixture-ready");
           settle ();
           Alcotest.(check int)
             "old generation notice cannot reacquire"
             acquired
             (Atomic.get acquire_entered))
       else (
         if check_capture_imports
         then (
           press_root "Capture";
           dispatch (Lui_protocol.Press (Option.get (find "accessibility-label" "Files")));
           let adapter =
             Hashtbl.fold
               (fun id values found ->
                      match
                        ( List.assoc_opt "_extension" values
                        , List.assoc_opt "payload" values )
                  with
                  | Some (`String "journal-asset-import"), Some (`String payload) ->
                    let request =
                      Yojson.Safe.from_string payload |> Yojson.Safe.Util.member "request"
                    in
                    if
                      Yojson.Safe.Util.(member "id" request |> to_int) > 0
                      && Yojson.Safe.Util.member "staged" request = `Bool true
                    then Some id
                    else found
                  | _ -> found)
               props
               None
             |> Option.get
           in
           let request =
             List.assoc "payload" (Hashtbl.find props adapter)
             |> Yojson.Safe.Util.to_string
             |> Yojson.Safe.from_string
             |> Yojson.Safe.Util.member "request"
           in
           let item index title =
             let path = Filename.temp_file "journal-import-" ".txt" in
             staged_paths := !staged_paths @ [ path ];
             `Assoc
               [ "operation", `String (G.Uuid.to_string (uuid (30000 + index)))
               ; "asset", `String (G.Uuid.to_string (uuid (31000 + index)))
               ; "localMutation", `String (G.Uuid.to_string (uuid (32000 + index)))
               ; "metadataMutation", `String (G.Uuid.to_string (uuid (33000 + index)))
               ; "path", `String path
               ; "title", `String title
               ; "type", `String "txt"
               ; "sourceIdentity", `String title
               ]
           in
           let first = item 1 "First attachment" in
           let second = item 2 "Second attachment" in
           let batch =
             `Assoc
               [ "action", `String "picked-batch"
               ; "request", request
               ; "items", `List [ first; second ]
               ]
           in
           hooks.extension_event
             adapter
             "event"
             (Yojson.Safe.to_string
                (`Assoc [ "id", `Int 1; "payload", `String (Yojson.Safe.to_string batch) ]))
           |> consume;
           Alcotest.(check bool)
             "picker batch mounts pending attachment"
             true
             (Option.is_some
                (find
                   "accessibility-identifier"
                   ("composer-attachment:" ^ G.Uuid.to_string (uuid 30001))));
           before_capture_send ();
           dispatch (Lui_protocol.Press (Option.get (find "accessibility-label" "Send")));
           if check_draft_write_failure then (
             for _=1 to 100 do hooks.pump() |> consume;Unix.sleepf 0.001 done;
             Alcotest.(check int) "failed durable lock dispatches no physical mutation" 0
               (Atomic.get capture_append_writes);
             Alcotest.(check bool) "failed durable lock is visibly explained" true
               (Option.is_some (find "text" "Nothing was submitted. Draft storage: Is a directory"));
             raise Exit);
           if multi_graph then (
              wait "A first attachment import is in flight" (fun () ->
                List.length (Atomic.get imports_entered) = 1
                && Atomic.get imports_finished = 0);
              dispatch (Lui_protocol.Press (Option.get (find "text" "Switch graph")));
              let picker_id =
                "graph-picker:" ^ G.Uuid.to_string status_other_scope.graph_id
              in
              wait "graph B row mounts in picker" (fun () ->
                Option.is_some (find "accessibility-identifier" picker_id));
              dispatch
                (Lui_protocol.Press
                   (Option.get (find "accessibility-identifier" picker_id)));
              wait "graph B is selected" (fun () -> Atomic.get multi_selected_b);
              let b_owner : Service.timeline_scope =
                { startup = { account_generation = 1; presentation_generation = 1 }
                ; graph_id = status_other_scope.graph_id
                ; graph_generation = 2
                }
              in
              ignore (W.send (Option.get !client) (Service.Get_graph_state_at b_owner));
              wait "graph B timeline mounts" (fun () ->
                Option.is_some (find "text" "Graph B timeline fixture 1"));
              Hashtbl.to_seq props |> Seq.iter (fun (id, values) ->
                match List.assoc_opt "_extension" values, List.assoc_opt "payload" values with
                | Some (`String "journal-chrome"), Some (`String text) ->
                  (try
                     if Yojson.Safe.Util.(Yojson.Safe.from_string text |> member "mode")
                        = `String "bottom-bar"
                     then
                       hooks.extension_event id "event"
                         (Yojson.Safe.to_string
                            (`Assoc [ "id", `Int 1; "payload", `String "capture" ]))
                       |> consume
                   with _ -> ())
                | _ -> ());
              wait "B composer opens" (fun () ->
                Option.is_some
                  (find "accessibility-identifier" "journal-capture-composer"));
              dispatch (Lui_protocol.Press (Option.get (find "accessibility-label" "Files")));
              let adapter =
                Hashtbl.fold
                  (fun id values found ->
                     match
                       List.assoc_opt "_extension" values, List.assoc_opt "payload" values
                     with
                     | Some (`String "journal-asset-import"), Some (`String payload) ->
                       let request =
                         Yojson.Safe.from_string payload
                         |> Yojson.Safe.Util.member "request"
                       in
                       if
                         Yojson.Safe.Util.(member "id" request |> to_int) > 0
                         && Yojson.Safe.Util.member "staged" request = `Bool true
                       then Some id
                       else found
                     | _ -> found)
                  props None
                |> Option.get
              in
              let request =
                List.assoc "payload" (Hashtbl.find props adapter)
                |> Yojson.Safe.Util.to_string |> Yojson.Safe.from_string
                |> Yojson.Safe.Util.member "request"
              in
              let prior_staged = List.length !staged_paths in
              let batch =
                `Assoc
                  [ "action", `String "picked-batch"
                  ; "request", request
                  ; "items", `List [ item 101 "First attachment"; item 102 "Second attachment" ]
                  ]
              in
              hooks.extension_event adapter "event"
                (Yojson.Safe.to_string
                   (`Assoc
                       [ "id", `Int 1
                       ; "payload", `String (Yojson.Safe.to_string batch)
                       ]))
              |> consume;
              let b_paths =
                List.filteri (fun index _ -> index >= prior_staged) !staged_paths
              in
              wait "B stages both Composer attachments" (fun () ->
                Option.is_some
                  (find "accessibility-identifier"
                     ("composer-attachment:" ^ G.Uuid.to_string (uuid 30102))));
              dispatch (Lui_protocol.Press (Option.get (find "accessibility-label" "Send")));
              wait "B mutation reaches service while reply is held" (fun () ->
                Atomic.get capture_append_writes = 2);
              hooks.platform_event (Bytes.to_string (prepare_to_terminate_packet ()));
              ignore (hooks.pump () |> consume);
              Alcotest.(check int)
                "B pending attachment save delays termination-ready"
                0 !termination_ready;
              Alcotest.(check bool)
                "B pending attachment save delays host change"
                false (Atomic.get multi_host_requested);
              Alcotest.(check bool)
                "B pending attachment save keeps host open"
                false (Atomic.get host_closed);
              Atomic.set import_second_release false;
              Atomic.set import_release true;
              wait "A second import enters while offscreen" (fun () ->
                Atomic.get import_second_entered);
              ignore (hooks.pump () |> consume);
              Alcotest.(check bool)
                "held A second import still delays host change"
                false (Atomic.get multi_host_requested);
              Atomic.set import_second_release true;
              wait "A both imports finish offscreen" (fun () ->
                Atomic.get imports_finished = 2);
              wait "A offscreen imports release both A staged sources" (fun () ->
                List.for_all (fun path -> not (Sys.file_exists path))
                  (List.filteri (fun index _ -> index < prior_staged) !staged_paths));
              ignore (hooks.pump () |> consume);
              Alcotest.(check int)
                "offscreen A completion cannot emit termination-ready while B reply is held"
                0 !termination_ready;
              Alcotest.(check bool)
                "offscreen A completion cannot start host change while B reply is held"
                false (Atomic.get multi_host_requested);
              Alcotest.(check bool)
                "offscreen A completion cannot close host while B reply is held"
                false (Atomic.get host_closed);
              Alcotest.(check int)
                "no B import is admitted before reply release"
                2 (List.length (Atomic.get imports_entered));
              Alcotest.(check bool)
                "B accepted staged sources remain owned while reply is held"
                true (List.for_all Sys.file_exists b_paths);
              Atomic.set multi_b_reply_release true;
              wait "both B accepted imports finish after reply release" (fun () ->
                Atomic.get imports_finished = 4);
              wait "termination-ready follows both graphs' accepted imports" (fun () ->
                !termination_ready = 1);
              wait "host change follows both graphs' accepted imports" (fun () ->
                Atomic.get host_closed);
              settle_worker ();
              Alcotest.(check int) "both graphs' accepted saves commit once each"
                2 (Atomic.get capture_append_writes);
              Alcotest.(check (list (pair string string)))
                "both graphs import both accepted attachments in order"
                [ G.Uuid.to_string (uuid 900), "First attachment"
                ; G.Uuid.to_string (uuid 900), "Second attachment"
                ; G.Uuid.to_string (uuid 901), "First attachment"
                ; G.Uuid.to_string (uuid 901), "Second attachment"
                ]
                (Atomic.get multi_import_events);
              wait "both graphs release all accepted staged sources" (fun () ->
                List.for_all (fun path -> not (Sys.file_exists path)) !staged_paths);
              Alcotest.(check int) "both graphs keep all durable originals"
                4 (List.length (Atomic.get durable_paths));
           ) else (
           (match capture_case with
            | Some (`Held|`Edit_pending|`Reopen_pending)->
              wait "Capture canonical read is held" (fun()->Atomic.get status_confirm_entered);
              Alcotest.(check bool) "ordinary Saving retains original composer" true
                (Option.is_none(find "text" "The entry may already be saved. Choose a status and retry to confirm it before editing."));
              Alcotest.(check int) "unapplied canonical result cannot ACK" 0(Atomic.get typed_status_acks);
              Alcotest.(check int) "unapplied canonical result cannot import" 0(Atomic.get imports_finished);
              Alcotest.(check bool) "held canonical result keeps staged attachments" true
                (List.for_all Sys.file_exists !staged_paths);
              Alcotest.(check bool) "held result retains Composer" true
                (Option.is_some(find "accessibility-identifier" "journal-capture-composer"));
              if edit_pending then (
                let editor=Option.get(find "style-class" "composer-input")in
                dispatch(Lui_protocol.TextChanged(editor,"New draft while original settles"));
                wait "pending native composer accepts newer text"(fun()->
                  Option.is_some(find "text" "New draft while original settles"));
                dispatch(Lui_protocol.Press(Option.get(find "accessibility-label" "Send")));
                Alcotest.(check int) "pending draft cannot issue another physical creation" 1(Atomic.get capture_append_writes));
              Atomic.set status_confirm_release true;
              if capture_case=Some `Reopen_pending then (
                settle_worker();
                Alcotest.(check bool) "failed original confirmation has not started imports"true(Atomic.get imports_entered=[]);
                Atomic.set host_closed true;Atomic.set status_presentation 2;
                let context=Option.get !worker_context in
                let push state graph=
                  Atomic.set latest_error_manager state;
                  W.Session_context.emit context ~topic:Service.manager_topic(Service.Client_state_changed state);
                  W.Session_context.emit context ~topic:Service.graph_state_topic(Service.Graph_state_changed graph);
                  W.Session_context.emit context ~topic:(Journal_worker_ids.Worker.Push_topic.of_int 7)
                    (Service.Coordination_updates[Service.Coordination_snapshot
                      (coordination_baseline(Option.get(Atomic.get coordination_registration)))])in
                let closed={manager with snapshot={manager.snapshot with selected_graph=None;resident_graphs=[];resident_scopes=[];
                  startup={manager.snapshot.startup with awaiting_selection=true;graph_generation=2;presentation_generation=2}}}in
                push closed {Logseq_db_worker.graph_id=None;generation=2;phase=Graph_closed;error=None};
                wait "actual closed-owner snapshot retires the graph surface"(fun()->Option.is_some(find "accessibility-identifier"
                  ("graph-picker:" ^ G.Uuid.to_string scope.graph_id)));
                for _=1 to 600 do hooks.pump() |> consume;Unix.sleepf 0.001 done;
                Alcotest.(check int) "retired owner timer cannot issue another confirmation"1(Atomic.get typed_status_confirms);
                Atomic.set host_closed false;Atomic.set graph_generation 2;Atomic.set status_presentation 4;
                let fresh={scope with graph_generation=2}in
                let reopened={manager with snapshot={manager.snapshot with selected_graph=Some scope.graph_id;
                  resident_graphs=[scope.graph_id];resident_scopes=[fresh];
                  startup={manager.snapshot.startup with awaiting_selection=false;graph_generation=2;presentation_generation=4}}}in
                push reopened {Logseq_db_worker.graph_id=Some scope.graph_id;generation=2;phase=Graph_open;error=None})
            | Some (`Ack_failed|`Unknown)->
              wait "Capture automatically reconciles its original operation" (fun()->
                Atomic.get imports_entered <> []);
              Alcotest.(check bool) "local recovery has no user Retry" true
                (Option.is_none(find "text" "Retry"))
            | Some (`Shutdown_imports | `Shutdown_filter) ->
              wait "Capture Append effect is committed while reply is held" (fun()->
                Atomic.get capture_append_writes = 1);
              Atomic.set import_second_release false;
              hooks.platform_event (Bytes.to_string (prepare_to_terminate_packet ()));
              ignore (hooks.pump () |> consume);
              Atomic.set capture_reply_release true
            | None|Some (`Paged|`Closed_import|`Closed_failed_import|`Multigraph_shutdown)->());
           (try wait "first attachment enters actual Worker handler" (fun () ->
             Atomic.get imports_entered <> []) with error->
             if capture_case=Some `Reopen_pending then (
               Option.iter(fun id->dispatch(Lui_protocol.Press id))(find "text" "Diagnostics");
               for _=1 to 5 do hooks.pump() |> consume done);
             Printf.eprintf "CAPTURE retry mutations=%d confirms=%d acks=%d texts=%s\n%!"
               (Atomic.get typed_status_mutations)(Atomic.get typed_status_confirms)(Atomic.get typed_status_acks)
               (Hashtbl.fold(fun _ values texts->match List.assoc_opt "text" values with
                 | Some(`String text)->text::texts|_->texts)props[] |> String.concat " | ");
             raise error);
           Alcotest.(check int) "Capture performs exactly one physical Append" 1(Atomic.get capture_append_writes);
           if edit_pending then (
             if capture_case=Some `Reopen_pending then (
               wait "new binding resumes the retained original creation"(fun()->Atomic.get typed_status_acks=1);
               wait "settled new owner exposes the existing Capture action"(fun()->has_root "Capture");
               press_root "Capture");
             wait "late original ACK preserves the edited native draft"(fun()->
               Option.is_some(find "text" "New draft while original settles"));
             Alcotest.(check bool) "original durable payload never uses the newer buffer" true
               (List.for_all(fun intent->match intent with
                 |Logseq_db_worker_contract.Worker_pure_mutation.Append_intent append->
                   (Logseq_db_worker_contract.Worker_pure_mutation.append_parameters append).root.title="First attachment"|_->false)(Atomic.get typed_status_intents)));
           Alcotest.(check int) "canonical Capture was ACKed before imports" (if capture_case=Some `Ack_failed then 2 else 1)
             (Atomic.get typed_status_acks);
           if shutdown_capture then (
             Alcotest.(check int)
               "Capture reply handoff delays termination-ready while first import is held"
               0 !termination_ready;
             Alcotest.(check bool)
               "Capture reply handoff delays host teardown while first import is held"
               false (Atomic.get host_closed);
             Alcotest.(check (list string))
               "Capture first accepted import is in flight once"
               [ "First attachment" ]
               (Atomic.get imports_entered);
             Alcotest.(check bool)
               "Capture stages both accepted sources while first import is held"
               true (List.for_all Sys.file_exists !staged_paths);
             if capture_case = Some `Shutdown_filter then (
               let open Yojson.Safe.Util in
               let chrome mode predicate =
                 Hashtbl.fold (fun id values found ->
                   match List.assoc_opt "_extension" values, List.assoc_opt "payload" values with
                   | Some (`String "journal-chrome"), Some (`String text) ->
                     (try
                        let json = Yojson.Safe.from_string text in
                        if member "mode" json = `String mode && predicate json
                        then Some (id, json) else found
                      with _ -> found)
                   | _ -> found) props None
               in
               let send (node, _) id payload =
                 hooks.extension_event node "event"
                   (Yojson.Safe.to_string (`Assoc [ "id", `Int id; "payload", `String payload ]))
                 |> consume
               in
               let reads_before = Atomic.get calendar_feed_reads in
               let trigger = Option.get (chrome "filter-trigger" (fun _ -> true)) in
               send trigger 1 "open";
               wait "filter overlay opens during shutdown" (fun () ->
                 Option.is_some (chrome "filter-overlay" (fun json -> member "choices" json <> `Null)));
               let sheet, sheet_json =
                 Option.get (chrome "filter-overlay" (fun json -> member "choices" json <> `Null))
               in
               let epoch = to_int (member "sheetEpoch" sheet_json) in
               send (sheet, sheet_json) epoch "fortnight";
               ignore (hooks.pump () |> consume);
               send (sheet, sheet_json) epoch "apply";
               ignore (hooks.pump () |> consume);
               wait "filter overlay closes after public change during shutdown" (fun () ->
                 Option.is_none (chrome "filter-overlay" (fun json -> member "choices" json <> `Null)));
               for _ = 1 to 40 do hooks.pump () |> consume done;
               Alcotest.(check int)
                 "filter change during termination does not reach Worker"
                 reads_before (Atomic.get calendar_feed_reads);
               Alcotest.(check bool)
                 "filter change during termination keeps graph open"
                 true (Option.is_none (find "accessibility-identifier" "logseq-graph-open-failed"));
               Alcotest.(check bool)
                 "filter change during termination avoids terminal surface"
                 true (Option.is_none (find "text" "Unable to open journal"));
               Alcotest.(check (list string))
                 "filter change during termination admits no new import"
                 [ "First attachment" ] (Atomic.get imports_entered);
               Alcotest.(check int)
                 "filter change during termination delays termination-ready"
                 0 !termination_ready;
               Alcotest.(check bool)
                 "filter change during termination keeps host open"
                 false (Atomic.get host_closed));
             Atomic.set import_release true;
             wait "Capture last accepted import is in flight after first settles" (fun () ->
               Atomic.get import_second_entered);
             Alcotest.(check int)
               "inflight last Capture item delays termination-ready"
               0 !termination_ready;
             Alcotest.(check bool)
               "inflight last Capture item delays host teardown"
               false (Atomic.get host_closed);
             Alcotest.(check int)
               "Capture first settled while last item remains in flight"
               1 (Atomic.get imports_finished);
             Atomic.set import_second_release true;
             wait "Capture both imports finish" (fun () ->
               Atomic.get imports_finished = 2);
             wait "Capture termination-ready follows accepted import drainage" (fun () ->
               !termination_ready = 1);
             wait "Capture host change follows accepted import drainage" (fun () ->
               Atomic.get host_closed);
             settle_worker ();
             Alcotest.(check int)
               "Capture termination-ready is emitted once after drainage"
               1 !termination_ready;
             Alcotest.(check int)
               "Capture performs exactly one physical Append for the accepted save"
               1 (Atomic.get capture_append_writes);
             Alcotest.(check (list string))
               "Capture imports both accepted attachments once in order"
               [ "First attachment"; "Second attachment" ]
               (Atomic.get imports_entered);
             Alcotest.(check int)
               "Capture both accepted imports settle once"
               2 (Atomic.get imports_finished);
             Alcotest.(check bool)
               "Capture successful accepted imports release both staged sources"
               true (List.for_all (fun path -> not (Sys.file_exists path)) !staged_paths);
             Alcotest.(check bool) "Capture durable originals remain present" true
               (List.for_all Sys.file_exists (Atomic.get durable_paths)))
           else if List.mem capture_case [Some `Closed_import;Some `Closed_failed_import] then (
             let completed=capture_case=Some `Closed_failed_import in
             if completed then (Atomic.set import_release true;
               wait "Unknown import reaches visible retry feedback" (fun()->Atomic.get imports_finished=2
                 && Option.is_some(find "accessibility-label" "Error info")));
             if completed then (
               dispatch(Lui_protocol.Press(Option.get(find "text" "Switch graph")));
               wait "Unknown Import graph exposes resident Close" (fun()->Option.is_some(find "accessibility-identifier"
                 ("graph-resident-remove:" ^ G.Uuid.to_string scope.graph_id)));
               dispatch(Lui_protocol.Press(Option.get(find "accessibility-identifier"
                 ("graph-resident-remove:" ^ G.Uuid.to_string scope.graph_id))));
               wait "retained Unknown source does not block actual host preparation" (fun()->Atomic.get host_closed);
               wait "closed current resident leaves the shared picker model" (fun()->Option.is_none(find "accessibility-identifier"
                 ("graph-resident-remove:" ^ G.Uuid.to_string scope.graph_id))))
             else (
               let closed={manager with snapshot={manager.snapshot with selected_graph=None;
                 resident_graphs=[];resident_scopes=[];
                 startup={manager.snapshot.startup with awaiting_selection=true;graph_generation=2}}} in
               W.Session_context.emit(Option.get !worker_context) ~topic:Service.manager_topic(Service.Client_state_changed closed));
             for _=0 to 40 do hooks.pump() |> consume;Unix.sleepf 0.001 done;
             if not completed then Alcotest.(check int) "retired graph import has not completed its source preparation" 0(Atomic.get imports_finished);
             Alcotest.(check bool) "closing graph retains a typed in-flight or Unknown import source" true
               (if completed then Sys.file_exists(List.hd !staged_paths) else List.for_all Sys.file_exists !staged_paths);
             if not completed then (
               Atomic.set import_release true;
               wait "retired source handler reaches its actual terminal outcome" (fun()->Atomic.get imports_finished=1);
               for _=0 to 20 do hooks.pump() |> consume;Unix.sleepf 0.001 done;
               Alcotest.(check bool) "unknown import retains the original source for reconciliation" true
                 (List.for_all Sys.file_exists !staged_paths)))
           else (
           Atomic.set import_probe true;
           ignore (W.send (Option.get !client) Service.Get_graph_state);
           wait "second Worker lane reaches ordered request barrier" (fun () ->
             Atomic.get import_probed);
           Alcotest.(check (list string))
             "second import waits for first terminal response"
             [ "First attachment" ]
             (Atomic.get imports_entered);
           Alcotest.(check bool)
             "in-flight and queued staging files remain owned"
             true
             (List.for_all Sys.file_exists !staged_paths);
           Atomic.set import_release true;
           wait "second attachment continues after first failure" (fun () ->
             Atomic.get imports_finished = 2);
           wait "success releases staging while failure retains retry bytes" (fun () ->
             match !staged_paths with
             | [failed; successful] -> Sys.file_exists failed && not (Sys.file_exists successful)
             | _ -> false);
           settle_worker ();
           Alcotest.(check bool) "durable original remains present" true
             (List.for_all Sys.file_exists (Atomic.get durable_paths));
           Alcotest.(check int) "Capture retains local lease before any upload" 0
             (Atomic.get released_files);
           Alcotest.(check (list string))
             "batch preserves picker order"
             [ "First attachment"; "Second attachment" ]
             (Atomic.get imports_entered);
           wait "first failure exposes Error info after later success" (fun () ->
             Option.is_some (find "accessibility-label" "Error info"));
           dispatch
             (Lui_protocol.Press (Option.get (find "accessibility-label" "Error info")));
           wait "Error info retains the first batch failure" (fun () ->
             Option.is_some (find "text" "Fixture first attachment failed"));
           dispatch (Lui_protocol.Press (Option.get (find "accessibility-label" "Close")));
           dispatch (Lui_protocol.Press (Option.get (find "accessibility-label" "Dismiss")));
           wait "explicit discard releases failed retry bytes" (fun () ->
             List.for_all (fun path -> not (Sys.file_exists path)) !staged_paths)));
         );
         if check_ios_capture
         then (
           let bar_id = Option.get (native_bar ()) |> fst in
           let check_destination active =
             let current_id, json = Option.get (native_bar ()) in
             Alcotest.(check int) "bar identity survives navigation" bar_id current_id;
             Alcotest.(check bool) "native selection updates on the same bar" active
               (Yojson.Safe.Util.member "active" json |> Yojson.Safe.Util.to_bool)
           in
           press_root "Favorites";
           check_destination true;
           press_root "Journals";
           check_destination false;
           press_root "Capture";
           let capture_status_checks exit =
             let rendered label =
               Option.is_some (find "text" label)
               || Option.is_some (find "accessibility-label" label)
             in
             Alcotest.(check bool) "Capture opens with the bot query still loading" true
               (Option.is_some (find "style-class" "composer-input")
                && rendered "Loading bots…");
             dispatch
               (Lui_protocol.Press
                  (Option.get (find "accessibility-label" "Task")));
             Alcotest.(check bool) "Task opens its own capture-draft status sheet" true
               (Option.is_some
                  (find "accessibility-identifier" "journal-status-sheet-page:capture-draft"));
             settle_worker ();
             (match exit with
              | `Close ->
                dispatch
                  (Lui_protocol.Press
                     (Option.get
                        (find "accessibility-identifier" "journal-status-close")))
              | `Select ->
                let tag = G.Uuid.to_string (status_uuid "todo") in
                dispatch
                  (Lui_protocol.Press
                     (Option.get
                        (find "accessibility-identifier"
                           ("journal-status-sheet-option:" ^ tag)))));
             Alcotest.(check bool)
               (match exit with
                | `Close -> "closing the status sheet publishes the settled bot result"
                | `Select -> "choosing a status publishes the settled bot result")
               true
               (Option.is_some (find "style-class" "composer-input")
                && rendered "Retry loading bots");
             Alcotest.(check bool) "settled bot fallback replaces the loading label" false
               (rendered "Loading bots…")
           in
           (match capture_status_exit with
            | Some exit -> capture_status_checks exit
            | None ->
           let label = Option.get (find "text" "Timeline fixture 1") in
           dispatch (Lui_protocol.Appear (ancestor_property label "appear-enabled"));
           for _ = 1 to 10 do
             hooks.pump () |> consume;
             Unix.sleepf 0.001
           done;
           Alcotest.(check bool)
             "iOS composer persists after opening and settling"
             true
             (Option.is_some (find "style-class" "composer-input"));
           let editor = Option.get (find "style-class" "composer-input") in
           Alcotest.(check (option bool)) "multiline composer requests Return"
             (Some false)
             (Option.map Yojson.Safe.Util.to_bool
                (List.assoc_opt "submit-on-enter" (Hashtbl.find props editor)));
           Hashtbl.clear regions;
           dispatch (Lui_protocol.TextChanged (editor, "iOS persistent draft"));
           for _ = 1 to 10 do
             hooks.pump () |> consume;
             Unix.sleepf 0.001
           done;
           Alcotest.(check bool)
             "iOS edit is delivered and persists"
             true
             (Option.is_some (find "text" "iOS persistent draft"));
           Alcotest.(check int)
             "iOS draft does not rebuild Timeline"
             0
             (Option.value (Hashtbl.find_opt regions "timeline") ~default:0);
           let dismiss_capture () =
             let dismiss =
               Hashtbl.fold
                 (fun id values found ->
                    if
                      List.assoc_opt "press-enabled" values = Some (`Bool true)
                      &&
                      match List.assoc_opt "grow" values with
                      | Some (`Int 1) | Some (`Float 1.) -> true
                      | _ -> false
                    then Some id
                    else found)
                 props
                 None
             in
             dispatch (Lui_protocol.Press (Option.get dismiss));
             wait "iOS collapse removes editor" (fun () ->
               Option.is_none (find "style-class" "composer-input"))
           in
           dismiss_capture ();
           press_root "Capture";
           for _ = 1 to 10 do
             hooks.pump () |> consume;
             Unix.sleepf 0.001
           done;
           Alcotest.(check bool)
             "iOS reopen retains latest draft"
             true
             (Option.is_some (find "text" "iOS persistent draft"));
           dismiss_capture ()));
         let connecting () =
           Hashtbl.fold
             (fun _ values found ->
                match
                  List.assoc_opt "_extension" values, List.assoc_opt "payload" values
                with
                | Some (`String "journal-chrome"), Some (`String payload) ->
                  let open Yojson.Safe.Util in
                  let json = Yojson.Safe.from_string payload in
                  found
                  || (member "mode" json = `String "page"
                      && member "connecting" json = `Bool true)
                | _ -> found)
             props
             false
         in
         let publish sync_phase =
           Atomic.set publish_phase (Some sync_phase);
           ignore (W.send (Option.get !client) Service.Get_graph_state)
         in
         if check_chrome
         then (
           Hashtbl.clear regions;
           publish Service.Connecting;
           wait "page chrome observes Connecting" connecting;
           Alcotest.(check int)
             "Connecting does not construct Timeline"
             0
             (Option.value (Hashtbl.find_opt regions "timeline") ~default:0);
           Alcotest.(check int)
             "Connecting does not construct Timeline rows"
             0
             (Option.value (Hashtbl.find_opt regions "timeline-row") ~default:0));
         if check_error_control
         then (
           Alcotest.(check bool)
             "error control initially absent"
             true
             (Option.is_none (find "accessibility-label" "Error info"));
           let list_node = Option.get (find "_extension" "journal-list") in
           Hashtbl.clear regions;
           Atomic.set publish_error (Some (Some "Fixture sync error"));
           ignore (W.send (Option.get !client) Service.Get_graph_state);
           wait "new manager error exposes current Error info action" (fun () ->
             Option.is_some (find "accessibility-label" "Error info"));
           Alcotest.(check int)
             "error control does not construct Timeline"
             0
             (Option.value (Hashtbl.find_opt regions "timeline") ~default:0);
           Alcotest.(check int)
             "chrome error preserves list identity"
             list_node
             (Option.get (find "_extension" "journal-list"));
           dispatch
             (Lui_protocol.Press (Option.get (find "accessibility-label" "Error info")));
           wait "current Error info action opens latest error" (fun () ->
             Option.is_some (find "text" "Fixture sync error"));
           dispatch
             (Lui_protocol.Press
                (Option.get (find "accessibility-identifier" "journal-error-info-close")));
           Hashtbl.clear regions;
           Atomic.set publish_error (Some None);
           ignore (W.send (Option.get !client) Service.Get_graph_state);
           wait "cleared error removes control" (fun () ->
             Option.is_none (find "accessibility-label" "Error info"));
           Alcotest.(check int)
             "clearing error does not construct Timeline"
             0
             (Option.value (Hashtbl.find_opt regions "timeline") ~default:0);
           let issue attention message =
             Atomic.set publish_error (Some message);
             Atomic.set publish_attention (Some attention);
             ignore (W.send (Option.get !client) Service.Get_graph_state);
             settle_worker ();
             for _ = 1 to 10 do hooks.pump () |> consume; Unix.sleepf 0.001 done
           in
           issue (Some Service.Transient_connection) (Some "Synthetic connection timeout");
           Alcotest.(check bool) "transient connection does not expose error control" true
             (Option.is_none (find "accessibility-label" "Error info"));
           Alcotest.(check bool) "transient connection does not show short error notice" true
             (Option.is_none (find "text" "Synthetic connection timeout"));
           issue (Some Service.Requires_attention) (Some "Synthetic integrity failure");
           wait "integrity failure requires attention" (fun () ->
             Option.is_some (find "accessibility-label" "Error info"));
           for n = 1 to 40 do
             issue (Some Service.Transient_connection) (Some ("Synthetic connection reset " ^ string_of_int n))
           done;
           Alcotest.(check bool) "transient repetition cannot hide integrity attention" true
             (Option.is_some (find "accessibility-label" "Error info"));
           dispatch (Lui_protocol.Press (Option.get (find "accessibility-label" "Error info")));
           wait "error details retain serious cause during transient interruption" (fun () ->
             Option.is_some (find "text" "Synthetic integrity failure"));
           dispatch (Lui_protocol.Press (Option.get (find "accessibility-identifier" "journal-error-info-close")));
           issue None None;
           wait "matching recovery clears attention" (fun () ->
             Option.is_none (find "accessibility-label" "Error info"));
           List.iter (fun message ->
             issue (Some Service.Requires_attention) (Some message);
             wait "security/authentication failures remain visible" (fun () ->
               Option.is_some (find "accessibility-label" "Error info"));
             issue None None)
             ["Synthetic TLS certificate failure"; "Synthetic authentication needs sign-in"];
           issue None (Some "Synthetic unknown failure");
           wait "unknown classification is conservative" (fun () ->
             Option.is_some (find "accessibility-label" "Error info"));
           Atomic.set graph_generation 2;
           issue (Some Service.Transient_connection) (Some "Synthetic new-graph timeout");
           wait "new graph does not inherit serious attention" (fun () ->
             Option.is_none (find "accessibility-label" "Error info"));
           Atomic.set graph_generation 3;
           Atomic.set reported_graph_generation (Some 2);
           issue (Some Service.Requires_attention) (Some "Synthetic new-scope integrity failure");
           Atomic.set reported_graph_generation (Some 3);
           Atomic.set publish_delayed_graph true;
           ignore (W.send (Option.get !client) Service.Get_graph_state);
           settle_worker ();
           for _ = 1 to 10 do hooks.pump () |> consume; Unix.sleepf 0.001 done;
           wait "manager-first graph replacement preserves its own attention" (fun () ->
             Option.is_some (find "accessibility-label" "Error info"));
           dispatch (Lui_protocol.Press (Option.get (find "accessibility-label" "Error info")));
           wait "manager-first graph notice preserves the new reason" (fun () ->
             Option.is_some (find "text" "Synthetic new-scope integrity failure"));
           dispatch (Lui_protocol.Press (Option.get (find "accessibility-identifier" "journal-error-info-close")));
           Atomic.set graph_generation 4;
           Atomic.set reported_graph_generation None;
           issue None None;
           wait "healthy replacement clears previous graph attention" (fun () ->
             Option.is_none (find "accessibility-label" "Error info"));
           Atomic.set graph_generation 5;
           Atomic.set publish_graph_first true;
           issue (Some Service.Requires_attention) (Some "Synthetic graph-first TLS failure");
           wait "graph-first replacement receives its own attention" (fun () ->
             Option.is_some (find "accessibility-label" "Error info")));

         if check_generation
         then (
           let previous = Option.get (find "_extension" "journal-list") in
           Atomic.set graph_generation 2;
           ignore (W.send (Option.get !client) Service.Get_graph_state);
           wait "graph generation replaces native list identity" (fun () ->
             match find "_extension" "journal-list" with
             | Some current ->
               current <> previous && Option.is_some (find "text" "Timeline fixture 2")
             | None -> false));
         if check_favorite_targets then
           Alcotest.(check bool) "Timeline root retains Capture" true
             (Option.is_some (find "accessibility-identifier" "journal-capture-open"));
         if check_draft then
           press_root "Capture";
         if not(List.mem capture_case [Some `Closed_import;Some `Closed_failed_import] || shutdown_capture || multi_graph) then (
         if check_visible
         then (
           Hashtbl.clear regions;
           let list_node = Option.get (find "_extension" "journal-list") in
           hooks.extension_event
             list_node
             "event"
             {|{"id":1,"payload":"{\"type\":\"visible_range\",\"first\":1,\"last\":2}"}|}
           |> consume;
           Alcotest.(check int)
             "visible demand does not construct Timeline"
             0
             (Option.value (Hashtbl.find_opt regions "timeline") ~default:0));
         Hashtbl.clear regions;
         press_root "Favorites";
         load_all_favorites "Favorites loaded";
         settle_worker ();
         if check_favorite_targets then (
           Alcotest.(check bool) "Favorites root omits Capture" true
             (Option.is_none (find "accessibility-identifier" "journal-capture-open"));
           let original=Option.get (find "accessibility-identifier" "favorites-native-list") in
           List.iter (fun n ->
             let row=Option.get (find "accessibility-identifier"
               ("favorite-open:" ^ G.Uuid.to_string (uuid (1000+n)))) in
             dispatch (Lui_protocol.Press row);
             wait "Favorites opens exact page or outline target" (fun () ->
               Option.is_some (find "accessibility-identifier"
                 ("detail-block:" ^ G.Uuid.to_string (favorite_target_uuid n))));
             Alcotest.(check bool) "Favorites page and outline detail retain Capture" true
               (Option.is_some (find "accessibility-identifier" "journal-detail-capture-open"));
             let navigator=Option.get (find "_extension" "navigation-stack") in
             List.iter (fun event ->
               let revision=List.assoc "revision" (Hashtbl.find props navigator)
                 |> Yojson.Safe.Util.to_int in
               hooks.extension_event navigator event (Yojson.Safe.to_string
                 (`Assoc ["revision",`Int revision;"length",`Int 0])) |> consume)
               ["path-changed";"settled"];
             wait "native Back returns to Favorites" (fun () ->
               find "accessibility-identifier" "favorites-native-list" = Some original);
             Alcotest.(check bool) "Back to Favorites still omits root Capture" true
               (Option.is_none (find "accessibility-identifier" "journal-capture-open"))) [0;1];
           press_root "Journals";
           wait "Timeline Capture returns after native Back" (fun () ->
             Option.is_some (find "accessibility-identifier" "journal-capture-open"));
           press_root "Favorites");
         if check_chrome
         then (
           Hashtbl.clear regions;
           publish Service.Current;
           wait "Favorites chrome clears Connecting" (fun () -> not (connecting ()));
           Alcotest.(check int)
             "Current does not construct Favorites"
             0
             (Option.value (Hashtbl.find_opt regions "favorites") ~default:0));
         if check_hidden
         then
           Alcotest.(check int)
             "hidden Timeline is not constructed"
             0
             (Option.value (Hashtbl.find_opt regions "timeline") ~default:0);
         if check_draft
         then (
           let editor = Option.get (find "style-class" "composer-input") in
           Hashtbl.clear regions;
           dispatch (Lui_protocol.TextChanged (editor, "first"));
           Alcotest.(check bool)
             "input is delivered to composer"
             true
             (Option.is_some (find "text" "first"));
           Alcotest.(check int)
             "draft input does not construct Favorites"
             0
             (Option.value (Hashtbl.find_opt regions "favorites") ~default:0);
           let journals = Option.get (find "accessibility-label" "Journals") in
           dispatch (Lui_protocol.Press journals);
           let editor = Option.get (find "style-class" "composer-input") in
           Hashtbl.clear regions;
           dispatch (Lui_protocol.TextChanged (editor, "second"));
           Alcotest.(check bool)
             "second edit uses current draft"
             true
             (Option.is_some (find "text" "second"));
           Alcotest.(check int)
             "draft input does not construct Timeline"
             0
             (Option.value (Hashtbl.find_opt regions "timeline") ~default:0);
           let favorites = Option.get (find "accessibility-label" "Favorites") in
           dispatch (Lui_protocol.Press favorites));
         if check_detail
         then (
           let journals = Option.get (find "accessibility-label" "Journals") in
           dispatch (Lui_protocol.Press journals);
           let text = Option.get (find "text" "Timeline fixture 1") in
           dispatch (Lui_protocol.Press (ancestor_property text "press-enabled"));
           wait "Detail loaded" (fun () ->
             Option.is_some
               (find
                  "accessibility-identifier"
                  ("detail-block:" ^ G.Uuid.to_string (List.nth roots 1))));
           dispatch
             (Lui_protocol.Press
                (let scope = Option.get (find "accessibility-identifier" "journal-detail-capture-open") in
                 let rec under id =
                   id = scope || Option.fold ~none:false ~some:under (Hashtbl.find_opt parents id)
                 in
                 Hashtbl.fold (fun id values found ->
                   if under id && List.assoc_opt "accessibility-label" values = Some (`String "Capture")
                   then Some id else found) props None |> Option.get));
           let editor = Option.get (find "style-class" "composer-input") in
           Alcotest.(check bool)
             "append sheet title is present"
             true
             (Option.is_some (find "text" "Append"));
           Hashtbl.clear regions;
           dispatch (Lui_protocol.TextChanged (editor, "child draft"));
           Alcotest.(check bool)
             "append sheet title survives subscribed edit"
             true
             (Option.is_some (find "text" "Append"));
           Alcotest.(check bool)
             "append input uses current draft"
             true
             (Option.is_some (find "text" "child draft"));
           Alcotest.(check int)
             "append input does not construct retained Timeline"
             0
             (Option.value (Hashtbl.find_opt regions "timeline") ~default:0);
           Alcotest.(check int)
             "append input does not construct outline"
             0
             (Option.value (Hashtbl.find_opt regions "detail") ~default:0));
         if (not check_detail) && not check_generation
         then (
           let before=Atomic.get queried in
           let list_node=Option.get (find "accessibility-identifier" "favorites-native-list") in
           dispatch (Lui_protocol.VisibleRange (list_node,64,65));
           for _=1 to 5 do hooks.pump () |> consume done;
           Alcotest.(check int) "Favorites has no media body or lease acquisition" 0
             (if Option.is_some (find "path" "/tmp/targeted-media.png") then 1 else 0);
           Alcotest.(check bool) "Favorites visible range does not hydrate media roots" true
             (Atomic.get queried=before)))))));
  if check_point_read_owner then (
    Alcotest.(check bool) "media fixture actually exercised listing reads" true(Atomic.get media_listings>0);
    Alcotest.(check bool) "resource fixture actually exercised dependency point reads" true (Atomic.get point_reads>0);
    ())

;;

let test_reference_outer_terminals cancel =
  let module W = Logseq_db_worker_lui.Journal_worker in
  let module G = Logseq_db_types.Graph_types in
  let uuid n =
    G.Uuid.of_string (Printf.sprintf "83000000-0000-4000-8000-%012d" n) |> Result.get_ok
  in
  let targets = Array.init 8 (fun n -> uuid (n + 1)) in
  let attempts = Array.init 8 (fun _ -> Atomic.make 0) in
  let worker_ids = Array.init 4 (fun _ -> Atomic.make None) in
  let release = Atomic.make false in
  let refresh = Atomic.make false in
  let late_returns = Atomic.make 0 in
  let terminal_count = ref 0 in
  let client = ref None in
  let page : G.page =
    { uuid = uuid 100
    ; name = "20260901"
    ; title = "Sep 1st, 2026"
    ; kind = Journal_page { journal_day = 20260901 }
    ; created_at_ms = 1_788_192_000_000L
    ; updated_at_ms = 1_788_192_000_000L
    ; recycled = false
    ; tags = []
    ; properties = []
    }
  in
  let source =
    String.concat
      " | "
      (Array.to_list targets |> List.map (fun id -> "[[" ^ G.Uuid.to_string id ^ "]]"))
  in
  let block : G.block =
    { uuid = uuid 200
    ; title = source
    ; parent = page.uuid
    ; page = page.uuid
    ; order = "a"
    ; created_at_ms = 1_788_192_000_000L
    ; updated_at_ms = 1_788_192_000_000L
    ; refs = []
    ; tags = []
    ; properties = []
    ; reactions = []
    ; bot_authored = false
    }
  in
  let record block : Worker_pure_data.block_record =
    { block; task_status = None; rendered_page_title = page.title; tag_titles = [] }
  in
  let manager : Service.state =
    { snapshot =
        { sync_phase = Current
        ; catalog = []
    ; resident_graphs=[];resident_scopes=[]
        ; selected_graph = Some (uuid 900)
        ; applied_server_t = Some (server_cursor_of_int 0)
        ; unlock = Logseq_sync_pure_reducer.Core.Unlock_inactive
        ; timeline_presentation_pending = false
        ; startup =
            { authenticated = true; local_access=Service.Local_available; network_phase=Service.Online_by_user
            ; catalog_loading = false
            ; awaiting_selection = false
            ; restoring_local = false
            ; bootstrapping = false
            ; awaiting_e2ee_password = false
            ; failure = None
            ; account_generation = 1
            ; graph_generation = 1
            ; presentation_generation = 1
            }
        ; last_error_attention = None; last_error = None
        ; local_deletion = None
        }
    ; diagnostics = { groups = [] }
    }
  in
  let manager=fixture_with_scope manager in
  let scope=fixture_scope manager (uuid 900) in
  let graph_state : Logseq_db_worker.graph_state =
    { generation = 1; graph_id = Some (uuid 900); phase = Graph_open; error = None }
  in
  let service =
    W.Service.create
      ~push_topic_count:9
      ~concurrency:(Concurrent { max_in_flight = 16 })
      ~init:(fun context _ ->
        W.Session_context.emit
          context
          ~topic:Service.manager_topic
          (Service.Client_state_changed manager);
        Ok ())
      ~handle:(fixture_observations (fun context () request ->
        match request with
        | Coordination_prepare_host_change _ | Coordination_apply_host_change _ | Coordination_confirm_host_change _ | Coordination_finalize_asset_demand _ | Coordination_finalize_observation _ | Coordination_quiesce_writers _ | Coordination_import _ | Coordination_recover_import_inputs _ | Coordination_confirm_import_input _ | Coordination_acknowledge_import_input _ | Coordination_asset_demand _ | Coordination_release_asset_demand _ -> Error "Unused typed asset fixture command"
        | Register_coordination registration -> Ok(Service.Coordination_registered(fixture_coordination manager registration))
        | Release_coordination registration -> Ok(Service.Coordination_released registration)
        | Coordination_observe _ | Coordination_refresh_observation _ | Coordination_release_observation _ ->
          Error "Observation is not used by this fixture"
        | Coordination_mutation _ | Coordination_confirm _ | Coordination_recover_mutations _ | Coordination_acknowledge_mutation _ -> Error "Unused durable coordination fixture"
        | Service.Inspect_local_copy _ | Service.Delete_local_copy _ -> Error "Unused fixture local-copy query"
        | Service.Get_timeline_unread _ -> Ok (Service.Timeline_unread Rrbvec.empty)
        | Service.Get_graph_state | Get_graph_state_at _ ->
          if Atomic.exchange refresh false
          then
            W.Request_context.emit
              context
              ~topic:Service.invalidation_topic
              (Service.Graph_pushes [scope, Worker_pure_data.Changes_available {generation="g";through="r2"}]);
          Ok (Service.Graph_state graph_state)
        | Client_command _ | Asset_command _ | Asset_command_at _ | Release_asset_file _ ->
          Ok Service.Client_command_completed
        | Acquire_asset_file _ | Acquire_imported_file _ -> Ok (Service.Asset_file None)
        | Import_asset _ | Import_asset_at _ -> Error "unused import"
        |Coordination_acknowledge_changes source->
          let batch=source.batch in
          Ok(Service.Coordination_changes_acknowledged{registration=source.registration;owner=source.owner;
            request_id=source.request_id;result=Ok(Read.For_worker.change_ack
              ~ack_owner:(Read.change_batch_session batch) ~generation:batch.generation ~through:batch.through)})
        |Coordination_query source->
          let Read.Read_query(budget,query)=source.read in
          let module F=Read.For_worker in
          let owner=F.read_budget_owner budget in
          let next cursor=Option.map(fun cursor->F.continuation ~owner ~budget ~key:(Read.query_key budget query) ~cursor)cursor in
          let fixture_error code message=Read.Service_failed(code^": "^message)in
          let completed :type a. a Read.query -> (a,Read.error)result -> (Service.response,string)result=
            fun query result->Ok(Service.Coordination_queried{registration=source.registration;owner=source.owner;
              request_id=source.request_id;answer=F.answer budget query result})in
          (match query with

           | Read.Outline_block {uuid=target;_}
             when not (Array.exists (G.Uuid.equal target) targets) ->
             completed query
               (Ok
                  (if G.Uuid.equal target block.uuid
                   then Worker_pure_data.V2_present_block { value = record block; revision = "root" }
                   else Worker_pure_data.V2_missing_block { uuid = target; revision = "p" }))
           | Read.Page {uuid=target;_}
             when Array.exists (G.Uuid.equal target) targets ->
             let index =
               Array.to_list targets
               |> List.mapi (fun i id -> i, id)
               |> List.find (fun (_, id) -> G.Uuid.equal id target)
               |> fst
             in
             let attempt = Atomic.fetch_and_add attempts.(index) 1 in
             if index < 4 && attempt = 0
             then (
               Atomic.set worker_ids.(index) (Some (W.Request_context.request_id context));
               let wait () =
                 while not (Atomic.get release) do
                   Eio.Time.Mono.sleep (W.Request_context.clock context) 0.001
                 done
               in
               if cancel
               then (
                 Eio.Cancel.protect wait;
                 Atomic.incr late_returns;
                 completed query
                   (Ok
                      (Worker_pure_data.V2_present_page
                         { page = { page with uuid = target; title = "Late cancelled target"; kind = Ordinary_page }
                         ; revision = "old"
                         })))
               else (
                 wait ();
                 Error "Injected outer Worker failure"))
             else
               completed query
                 (Ok
                    (Worker_pure_data.V2_present_page
                       { page = { page with uuid = target; title = Printf.sprintf "Fresh target %d" index; kind = Ordinary_page }
                       ; revision = "fresh"
                       }))
           | Read.Graph_info ->
             completed query
               ((Ok(F.graph_info ~graph_uuid:(uuid 900) ~graph_name:("Fixture") ~schema:({ major = 65; minor = 33 }) ~admission_facts:([]) ~journal_title_format:(None) ~limits:({ response_budget_bytes = Worker_pure_data.maximum_response_bytes
                      ; outbox_max_records = 4096
                      ; outbox_max_bytes = 8388608
                      ; change_max_items = 4096
                      ; change_max_bytes = 1048576
                      ; dispatcher_capacity = 256
                      ; wire_batch_max_bytes = 262144
                      }) ~generation:("g") ~projection_revision:("p"))))
           | Read.Timeline_read {query=(Read.Timeline.Dates _ as timeline);_} ->
             completed query (Ok (Ok (fixture_timeline_packet budget timeline
               ~items:[ Worker_pure_data.{ page; journal_day = 20260901; revision = "p" } ] ~next:None)))
           | Read.Timeline_read {query=(Read.Timeline.Roots _ as timeline);_} ->
             completed query (Ok (Ok (fixture_timeline_packet budget timeline
               ~items:[ { Worker_pure_data.value = record block; revision = "root"; depth = 0; parent = page.uuid } ]
               ~next:None)))
           | Read.Timeline_read {query=(Read.Timeline.Preview_children _ as timeline);_} ->
             completed query (Ok (Ok (fixture_timeline_packet budget timeline ~items:[] ~next:None)))
           | Read.Timeline_check receipts -> completed query (Ok (fixture_timeline_check budget receipts))
           | Read.Child_members{parent;_} ->
             completed query ((Ok(F.children ~parent:(parent) ~revision_scope:(Worker_pure_data.V2_children_revision parent) ~scope_revision:("children") ~items:([]) ~next:(next (None)))))
           | Read.Changes{generation;after} ->
             completed query
               ((Ok(F.change_batch ~change_owner:owner ~generation:(generation) ~from_exclusive:(after) ~through:("r2") ~next:(None) ~windows:([ { id = "r2"
                        ; predecessor = "p"
                        ; successor = "r2"
                        ; block_uuids = Array.to_list (Array.sub targets 0 4)
                        ; page_uuids = []
                        ; structure_interests = []
                        }
                      ]))))
           | Read.Assets _ ->
             completed query
               ((Ok(F.asset_listing ~generation:("g") ~projection_revision:("p") ~items:([]) ~next:(next (None)))))
           | _ ->
             completed query
               ((Error(fixture_error ("InvalidRequest") ("unused fixture query"))))
)))
      ~shutdown:(fun () -> ())
      ()
  in
  let sampler =
    Journal_calendar.Sampler.create
      ~clock:(fun () -> 1_788_192_000.)
      ~localtime:Unix.gmtime
      ()
  in
  let hooks =
    Application.For_testing.app_with_service
      ~calendar_sampler:sampler
      ~on_client:(fun value ->
        client := Some value;
        W.on_event value (function
          | W.Response { outcome = Failed _ | Cancelled; _ } -> incr terminal_count
          | _ -> ()))
      service
  in
  let texts = Hashtbl.create 128 in
  let track_teardown = track_json_wire_teardown (Hashtbl.remove texts) in
  let saw_late = ref false in
  let consume encoded =
    if encoded <> ""
    then
      let open Yojson.Safe.Util in
      Yojson.Safe.from_string encoded
      |> member "ops"
      |> to_list
      |> List.iter (fun op ->
        track_teardown op;
        match op |> member "op" |> to_string with
        | ("set-prop" | "set-extension-prop")
          when member "property" op = `String "text"
               || (member "property" op = `String "payload"
                   && member "text" (Yojson.Safe.from_string (member "value" op |> to_string)) <> `Null) ->
          let text =
            if member "property" op = `String "text" then member "value" op |> to_string
            else member "text" (Yojson.Safe.from_string (member "value" op |> to_string)) |> to_string in
          if
            List.exists
              (fun value -> String.trim value = "Late cancelled target")
              (String.split_on_char '|' text)
          then saw_late := true;
          Hashtbl.replace texts (member "id" op |> to_int) text
        | _ -> ())
  in
  let wait label predicate =
    let deadline = Unix.gettimeofday () +. 5. in
    while (not (predicate ())) && Unix.gettimeofday () < deadline do
      consume (hooks.pump ());
      Unix.sleepf 0.001
    done;
    if not (predicate ())
    then
      Printf.eprintf
        "reference timeout=%s attempts=[%s] terminals=%d\n%!"
        label
        (String.concat
           ";"
           (Array.to_list attempts |> List.map (fun a -> string_of_int (Atomic.get a))))
        !terminal_count;
    Alcotest.(check bool) label true (predicate ())
  in
  let startup =
    Logseq_db_worker.Config.create
      ~application_support_directory:"/tmp/journal-reference-terminal-fixture"
      ~target:(Managed_sync { base_url = "https://example.invalid" })
      ~compatibility_profile:Logseq_65_33_or_newer
      ~response_budget_bytes:Worker_pure_data.maximum_response_bytes
      ~default_page_size:Worker_pure_data.default_page_size
    |> Result.get_ok
    |> Journal_startup.encode
    |> Result.get_ok
    |> Bytes.to_string
  in
  Fun.protect
    ~finally:(fun () ->
      Atomic.set release true;
      ignore (hooks.dispose ());
      Option.iter Logseq_db_worker_lui.Journal_worker_runtime.stop !client)
    (fun () ->
       consume (hooks.init 2 2 startup);
       wait "four accepted reference reads occupy hydration window" (fun () ->
         Array.for_all (fun id -> Option.is_some (Atomic.get id)) worker_ids);
       Alcotest.(check int)
         "remaining references wait for slots"
         0
         (Atomic.get attempts.(4));
       if cancel
       then
         Array.iter
           (fun id ->
              W.cancel (Option.get !client) ~request_id:(Option.get (Atomic.get id)))
           worker_ids;
       Atomic.set release true;
       wait "four real Worker outer terminals delivered" (fun () -> !terminal_count >= 4);
       wait "queued references resume after four terminal outcomes" (fun () ->
         Array.for_all (fun attempt -> Atomic.get attempt = 1) attempts);
       if cancel
       then
         Alcotest.(check int)
           "cancelled handlers attempted late return"
           4
           (Atomic.get late_returns);
       Atomic.set refresh true;
       ignore (W.send (Option.get !client) Service.Get_graph_state);
       wait "terminated targets can be read again" (fun () ->
         Array.for_all (fun attempt -> Atomic.get attempt = 2) (Array.sub attempts 0 4));
       let expected =
         String.concat " | " (List.init 8 (Printf.sprintf "[[Fresh target %d]]"))
       in
       wait "resolved label recovers after termination and refresh" (fun () ->
         Hashtbl.fold (fun _ text found -> found || text = expected) texts false);
       Alcotest.(check bool) "late cancelled completion never rendered" false !saw_late)
;;

let with_timeline_media_row run =
  let block =
    Journal_model.create
      ~id:"84000000-0000-4000-8000-000000000001"
      ~page_id:"84000000-0000-4000-8000-000000000002"
      ~journal_day:20260908
      ~parent_id:None
      ~sibling_order:"a"
      ~source:(String.make 300 'x')
      ~task_state:Journal_model.No_status
      ~child_count:0
      ~creation_time:
        (Journal_time.create
           ~instant_unix_ms:1_788_825_600_000L
           ~local_day:20260908
           ~local_minute_of_day:0
         |> Result.get_ok)
      ~revision:"fixture"
      ~last_mutation_id:"84000000-0000-4000-8000-000000000003"
    |> Result.get_ok
  in
  let entry = { Journal_graph_projection.block; child_summaries = [] } in
  let batches = ref [] in
  let texts = Hashtbl.create 32 in
  let track_teardown = track_wire_teardown (Hashtbl.remove texts) in
  let backend : Lui_protocol.backend =
    { backend_profile = Lui_protocol.profile IOS SwiftUIHost
    ; apply_batch =
        (fun batch ->
          batches := batch :: !batches;
          List.iter
            (fun op ->
               track_teardown op;
               match op with
               | Lui_protocol.SetProp (id, TextValue, StringValue text) ->
                 Hashtbl.replace texts id text
               | Lui_protocol.SetExtensionProp (id, "payload", StringValue json) ->
                 (match Yojson.Basic.Util.member "text" (Yojson.Basic.from_string json) with
                  | `String text -> Hashtbl.replace texts id text | _ -> ())
               | _ -> ())
            batch.ops;
          true)
    }
  in
  let dispatch = Journal_view.Event.Handler.create (fun _ -> ()) in
  let app =
    Lui_app.create_with_extensions
      backend
      Journal_lui_native.registry
      ((Result.get_ok (Journal_routes.Test.initial ())), 1)
      (fun _ next -> next)
      (fun _ source _ ->
         Lui_elements.dyn
           ~equal:( == )
           (fun (routes, graph_generation) ->
              Journal_view.mount
                (Application.For_testing.timeline_media_row
                   ~routes
                   ~graph_generation
                   entry
                   dispatch))
           source)
  in
  let find_text text =
    Hashtbl.fold
      (fun id value result -> if value = text then Some id else result)
      texts
      None
    |> function
    | Some id -> id
    | None -> Alcotest.failf "Missing rendered text: %s" text
  in
  let update routes graph_generation =
    batches := [];
    ignore (Lui_app.send app (routes, graph_generation));
    ignore (Lui_app.flush app)
  in
  let ops () =
    List.concat_map (fun (batch : Lui_protocol.patch_batch) -> batch.ops) !batches
  in
  Fun.protect
    ~finally:(fun () -> ignore (Lui_app.dispose app))
    (fun () ->
       Alcotest.(check bool) "mounted" true (Lui_app.start app);
       ignore (Lui_app.flush app);
       run app block find_text update ops)
;;

let test_timeline_media_identity_across_detail_routes () =
  List.iter
    (fun destination ->
       with_timeline_media_row (fun _ block find_text update ops ->
         let initial =
           (Journal_routes.Test.step (Result.get_ok (Journal_routes.Test.initial ())) (Select_destination destination)).next
         in
         update initial 1;
         let source = Journal_model.source block in
         let original = find_text source in
         let loading =
           (open_detail_fixture initial ~block_id:(Journal_model.id block) ~request_generation:10L)
         in
         let loaded =
           (Journal_routes.Test.step loading (Detail_loaded (10L, { root = block; children = { blocks = []; continuation = None } }))).next
         in
         let failed =
           (Journal_routes.Test.step loading (Detail_failed { block_id = None; request_generation = 10L; stale_cursor = false; missing = false; message = "Retry" })).next
         in
         let missing =
           (Journal_routes.Test.step loading (Detail_failed { block_id = None; request_generation = 10L; stale_cursor = false; missing = true; message = "Block unavailable" })).next
         in
         let reopened =
           (open_detail_fixture loaded ~block_id:(Journal_model.id block) ~request_generation:11L)
         in
         List.iter
           (fun (label, routes) ->
              update routes 1;
              Alcotest.(check int)
                (label ^ " retains text identity")
                original
                (find_text source);
              let drops =
                List.filter
                  (function
                    | Lui_protocol.DropNode _ | DetachSubtree _ -> true
                    | _ -> false)
                  (ops ())
              in
              Alcotest.(check int)
                (label ^ " drops no retained media nodes")
                0
                (List.length drops))
           [ "loading", loading
           ; "loaded", loaded
           ; "failed", failed
           ; "missing", missing
           ; "reopened", reopened
           ; ( "runtime replacement while Detail is retained"
             , (Journal_routes.Test.step loaded Runtime_replaced).next )
           ; "back", (Journal_routes.Test.step reopened Back).next
           ]))
    [ Journal_routes.Journals; Favorites ]
;;

let test_timeline_media_bounded_body_and_owner_replacement () =
  with_timeline_media_row (fun _ block find_text update ops ->
    let initial = Result.get_ok (Journal_routes.Test.initial ()) in
    let no_expansion () =
      Alcotest.(check bool) "no local expansion action" false
        (List.exists (function
          | Lui_protocol.SetProp (_, TextValue, StringValue ("Show more" | "Show less")) -> true
          | _ -> false) (ops ())) in
    no_expansion ();
    let loading =
      (open_detail_fixture initial ~block_id:(Journal_model.id block) ~request_generation:10L)
    in
    update loading 1;
    no_expansion ();
    update (Journal_routes.Test.step loading Back).next 1;
    no_expansion ();
    let original = find_text (Journal_model.source block) in
    update initial 2;
    Alcotest.(check bool)
      "new graph/runtime generation replaces the row body"
      true
      (original <> find_text (Journal_model.source block));
    no_expansion ();
    let journals = find_text (Journal_model.source block) in
    update (Journal_routes.Test.step initial (Select_destination Favorites)).next 2;
    Alcotest.(check bool)
      "Favorites is an independent presentation owner"
      true
      (journals <> find_text (Journal_model.source block)))
;;

let with_chrome_payloads initial build run =
  let payloads = Hashtbl.create 16 in
  let track = track_wire_teardown (Hashtbl.remove payloads) in
  let backend : Lui_protocol.backend =
    { backend_profile = Lui_protocol.profile IOS SwiftUIHost
    ; apply_batch = (fun batch ->
        List.iter (fun op ->
          track op;
          match op with
          | Lui_protocol.SetExtensionProp (id, "payload", StringValue value) ->
            Hashtbl.replace payloads id (Yojson.Safe.from_string value)
          | _ -> ()) batch.Lui_protocol.ops;
        true)
    }
  in
  let app = Lui_app.create_with_extensions backend Journal_lui_native.registry
      initial (fun _ next -> next)
      (fun _ signal _ -> Lui_elements.dyn ~equal:( = )
        (fun state -> Journal_view.mount (build state)) signal)
  in
  Fun.protect ~finally:(fun () -> ignore (Lui_app.dispose app)) (fun () ->
    Alcotest.(check bool) "chrome mounts" true (Lui_app.start app);
    ignore (Lui_app.flush app);
    run app payloads)
;;

let test_detail_page_property_value_presentation () =
  let module G = Logseq_db_types.Graph_types in
  let id n = Printf.sprintf "86000000-0000-4000-8000-%012d" n in
  let uuid n = G.Uuid.of_string (id n) |> Result.get_ok in
  let property : G.property_summary =
    { ident="user.property/summary"; uuid=uuid 4; title="Summary"
    ; schema={property_type=Node;cardinality=One;hidden=false;public=false}
    ; values=[Entity_value (uuid 3)]; values_truncated=false } in
  let marker : G.property_summary =
    { property with ident="logseq.property/created-from-property"
    ; schema={property.schema with hidden=true}; values=[Entity_value (uuid 4)] } in
  let make n ~parent_id ~source ~properties ~child_count =
    Journal_model.create_on_page ~id:(id n) ~page_id:(id 1) ~journal_day:None
      ~parent_id ~sibling_order:"a" ~source ~task_state:No_status ~child_count
      ~revision:"r1" ~last_mutation_id:(id 9)
      ~creation_time:(Journal_time.create ~instant_unix_ms:0L ~local_day:20260908
        ~local_minute_of_day:0 |> Result.get_ok)
    |> Result.get_ok |> fun block -> Journal_model.with_properties block ~properties in
  List.iter (fun page_root ->
    let root_id = if page_root then 1 else 2 in
    let root=make root_id ~parent_id:None ~source:"Selected root"
      ~properties:[property] ~child_count:1 in
    let child=make 3 ~parent_id:(if page_root then None else Some (id root_id))
      ~source:"Property value body" ~properties:[marker] ~child_count:0 in
    let routes=open_detail_fixture (Result.get_ok (Journal_routes.Test.initial ())) ~block_id:(id root_id) ~request_generation:1L
      |> fun routes -> (Journal_routes.Test.step routes (Detail_loaded (1L, {root;children={blocks=[child];continuation=None}}))).next in
    let routes, reads=route_graph_requests routes Load_initial in
    let routes=List.fold_left (fun routes -> function
      | Journal_graph_request.Load_detail request ->
        Alcotest.(check string) "prepare the property's complete leaf body"
          (id 3) request.block_id;
        (Journal_routes.Test.step routes (Detail_loaded (request.request_generation, {root=child;children={blocks=[];continuation=None}}))).next
      | _ -> Alcotest.fail "unexpected initial detail request") routes reads in
    Alcotest.(check bool) "initial body is prepared before rendering" true
      (Option.is_some (Journal_routes.detail routes));
    let texts=Hashtbl.create 16 in
    let track=track_wire_teardown (Hashtbl.remove texts) in
    let backend : Lui_protocol.backend =
      {backend_profile=Lui_protocol.profile IOS SwiftUIHost
      ;apply_batch=(fun batch -> List.iter (fun op -> track op; match op with
        | Lui_protocol.SetProp(id,TextValue,StringValue text) -> Hashtbl.replace texts id text
        | Lui_protocol.SetExtensionProp(id,"payload",StringValue json) ->
          (match Yojson.Safe.Util.member "text" (Yojson.Safe.from_string json) with
           | `String text -> Hashtbl.replace texts id text | _ -> ())
        | _ -> ()) batch.Lui_protocol.ops; true)} in
    let app=Lui_app.create_with_extensions backend Journal_lui_native.registry ()
      (fun () () -> ()) (fun _ _ _ -> Application.For_testing.detail_page
        ~routes ~write_enabled:false (fun _ -> ())
        |> Journal_view.View.Body.Private.to_widget |> Journal_view.mount) in
    Fun.protect ~finally:(fun () -> ignore (Lui_app.dispose app)) (fun () ->
      Alcotest.(check bool) "property detail mounts" true (Lui_app.start app);
      ignore (Lui_app.flush app);
      let count text=Hashtbl.fold (fun _ value n -> if text=value then n+1 else n) texts 0 in
      Alcotest.(check int) "owned value keeps its property name" 0 (count "Property");
      Alcotest.(check int) "owned value appears under one named field" 1 (count "Summary");
      Alcotest.(check int) "property value body appears once" 1 (count "Property value body")))
    [true;false]
;;

let test_favorite_page_uses_shared_reference_lookup () =
  let module W = Logseq_db_worker_lui.Journal_worker in
  let module G = Logseq_db_types.Graph_types in
  let uuid n = G.Uuid.of_string
    (Printf.sprintf "86000000-0000-4000-8000-%012d" n) |> Result.get_ok in
  let token = "[[" ^ G.Uuid.to_string (uuid 3) ^ "]]" in
  let page : G.page =
    { uuid = uuid 1; name = "favorite"; title = "Page " ^ token; kind = Ordinary_page
    ; created_at_ms = 0L; updated_at_ms = 0L; recycled = false; tags = []; properties = [] } in
  let block : G.block =
    { uuid = uuid 2; title = "Block " ^ token; parent = page.uuid; page = page.uuid
    ; order = "a"; created_at_ms = 0L; updated_at_ms = 0L; refs = []; tags = []; properties = []
    ; reactions = []; bot_authored = false } in
  let manager : Service.state =
    { snapshot =
        { sync_phase = Current; catalog = []; resident_graphs=[];resident_scopes=[]; selected_graph = Some (uuid 9)
        ; applied_server_t = Some (server_cursor_of_int 0); unlock = Logseq_sync_pure_reducer.Core.Unlock_inactive
        ; timeline_presentation_pending = false
        ; startup = { authenticated = true; local_access=Service.Local_available; network_phase=Service.Online_by_user; catalog_loading = false; awaiting_selection = false
            ; restoring_local = false; bootstrapping = false; awaiting_e2ee_password = false
            ; failure = None; account_generation = 1; graph_generation = 1; presentation_generation = 1 }
        ; last_error_attention = None; last_error = None; local_deletion = None }
    ; diagnostics = { groups = [] } } in
  let manager=fixture_with_scope manager in
  let target_reads = Atomic.make 0 in
  let service = W.Service.create ~push_topic_count:9 ~concurrency:(Concurrent { max_in_flight = 2 })
    ~init:(fun context _ ->
      W.Session_context.emit context ~topic:Service.manager_topic (Service.Client_state_changed manager);
      Ok ())
    ~handle:(fixture_observations (fun _ () request -> match request with
      | Service.Get_graph_state | Get_graph_state_at _ -> Ok (Service.Graph_state
          { generation = 1; graph_id = Some (uuid 9); phase = Graph_open; error = None })
      | Register_coordination registration -> Ok(Service.Coordination_registered(fixture_coordination manager registration))
      | Release_coordination registration -> Ok(Service.Coordination_released registration)
      | Client_command _ -> Ok Service.Client_command_completed
      | Coordination_query source ->
          let Read.Read_query(budget,query)=source.read in
          let module F=Read.For_worker in
          let owner=F.read_budget_owner budget in
          let next cursor=Option.map(fun cursor->F.continuation ~owner ~budget ~key:(Read.query_key budget query) ~cursor)cursor in
          let sample :type a. a Read.query -> (a,Read.error)result=fun query->match query with

          | Read.Graph_info -> (Ok(F.graph_info ~graph_uuid:(uuid 9) ~graph_name:("Fixture") ~schema:({ major = 65; minor = 33 }) ~admission_facts:([]) ~journal_title_format:(None) ~generation:("g") ~projection_revision:("p") ~limits:({ response_budget_bytes = Worker_pure_data.maximum_response_bytes; outbox_max_records = 4096
                  ; outbox_max_bytes = 8388608; change_max_items = 4096; change_max_bytes = 1048576
                  ; dispatcher_capacity = 256; wire_batch_max_bytes = 262144 })))
          | Read.Timeline_read {query=timeline;_} ->
            Ok (Ok (fixture_timeline_packet budget timeline ~items:[] ~next:None))
          | Read.Timeline_check receipts -> Ok (fixture_timeline_check budget receipts)
          | Read.Favorites _ -> (Ok(F.favorites ~favorites_page:(None) ~generation:("g") ~projection_revision:("p") ~next:(next (None)) ~items:([{ membership_uuid = uuid 10; membership_order = "a"; membership_revision = "m"
                   ; target = Worker_pure_data.V2_favorite_page { uuid = page.uuid; title = page.title; revision = "p" } }
                  ;{ membership_uuid = uuid 11; membership_order = "b"; membership_revision = "m"
                   ; target = Worker_pure_data.V2_favorite_block
                       { uuid = block.uuid; title = block.title; task_status = None; revision = "b" } }])))
          | Read.Page {uuid=requested;_} ->
            if G.Uuid.equal requested (uuid 3) then Atomic.incr target_reads;
            Ok (Worker_pure_data.V2_present_page
                    { page =
                        (if G.Uuid.equal requested page.uuid
                         then page
                         else
                           { page with
                             uuid = requested
                           ; title = "Resolved"
                           ; name = "resolved"
                           })
              ; revision = "p" })
          | Read.Outline_block {uuid=requested;_} when G.Uuid.equal requested block.uuid ->
            Ok (Worker_pure_data.V2_present_block
              { value = { block; task_status = None; rendered_page_title = page.title; tag_titles = [] }
              ; revision = "b" })
          | Read.Assets _ -> (Ok(F.asset_listing ~generation:("g") ~projection_revision:("p") ~items:([]) ~next:(next (None))))
          | _ -> (Error((fun code message->Read.Service_failed(code^": "^message)) ("InvalidRequest") ("Unused fixture operation")))

          in Ok(Service.Coordination_queried{registration=source.registration;owner=source.owner;
            request_id=source.request_id;answer=F.answer budget query(sample query)})
      | _ -> Error "Unused fixture service operation"))
    ~shutdown:(fun () -> ()) () in
  let client = ref None in
  let hooks = Application.For_testing.app_with_service
    ~on_client:(fun c -> client := Some c)
    ~calendar_sampler:(Journal_calendar.Sampler.create
      ~clock:(fun () -> 1_788_192_000.) ~localtime:Unix.gmtime ()) service in
  let props = Hashtbl.create 64 in
  let track = track_json_wire_teardown (Hashtbl.remove props) in
  let consume encoded =
    if encoded <> ""
    then
    let open Yojson.Safe.Util in
    Yojson.Safe.from_string encoded |> member "ops" |> to_list |> List.iter (fun op ->
      track op;
      match member "op" op |> to_string with
      | "set-prop" | "set-extension-prop" ->
        let id = member "id" op |> to_int in
        let key = member "property" op |> to_string in
        let old = Hashtbl.find_opt props id |> Option.value ~default:[] in
        Hashtbl.replace props id ((key, member "value" op) :: List.remove_assoc key old)
        | _ -> ())
  in
  let find key text = Hashtbl.fold (fun id pairs found ->
    if List.assoc_opt key pairs = Some (`String text) then Some id else found) props None in
  let wait label predicate =
    let deadline = Unix.gettimeofday () +. 3. in
    while (not (predicate ())) && Unix.gettimeofday () < deadline do
      consume (hooks.pump ()); Unix.sleepf 0.001
    done;
    Alcotest.(check bool) label true (predicate ()) in
  Fun.protect ~finally:(fun () ->
    ignore (hooks.dispose ()); Option.iter Logseq_db_worker_lui.Journal_worker_runtime.stop !client)
    (fun () ->
      let startup = Logseq_db_worker.Config.create
        ~application_support_directory:"/tmp/journal-favorite-page-reference-fixture"
        ~target:(Managed_sync { base_url = "https://example.invalid" })
        ~compatibility_profile:Logseq_65_33_or_newer
        ~response_budget_bytes:Worker_pure_data.maximum_response_bytes ~default_page_size:Worker_pure_data.default_page_size
        |> Result.get_ok |> Journal_startup.encode |> Result.get_ok |> Bytes.to_string in
      consume (hooks.init 2 2 startup);
      wait "Favorites navigation mounts" (fun () -> Option.is_some (find "accessibility-label" "Favorites"));
      consume (hooks.dispatch (Lui_protocol.Press (Option.get (find "accessibility-label" "Favorites"))));
      wait "block proves shared lookup is populated" (fun () ->
        Hashtbl.to_seq_values props |> Seq.exists (fun pairs ->
          match List.assoc_opt "payload" pairs with
          | Some (`String payload) ->
            (match Yojson.Safe.from_string payload with
             | `Assoc fields -> List.assoc_opt "text" fields = Some (`String "Block Resolved")
             | _ | exception Yojson.Json_error _ -> false)
          | _ -> false));
      wait "Favorite Page uses the same populated lookup" (fun () -> Option.is_some (find "text" "Page Resolved"));
      Alcotest.(check int) "shared target is queried once" 1 (Atomic.get target_reads))
;;

let test_favorites_compact_shared_titles () =
  let module G=Logseq_db_types.Graph_types in
  let id n=G.Uuid.of_string (Printf.sprintf "85000000-0000-4000-8000-%012d" n) |> Result.get_ok in
  let items=List.init 2 (fun n ->
    {Worker_pure_data.membership_uuid=id (n+1);membership_order=string_of_int n;membership_revision="m";
     target=(if n=0 then Worker_pure_data.V2_favorite_page {uuid=id 10;title="Page";revision="p"}
           else
             Worker_pure_data.V2_favorite_block
               { uuid = id 11
               ; title = "**Favorite** [[Named page]]"
               ; revision = "b"
               ; task_status =
                   Some
                     (Logseq_db_types.Graph_types.Uuid.of_string
                        "00000002-1615-5853-7700-000000000000"
                      |> Result.get_ok)
               })
      })
  in
  let ops=ref [] in
  let backend : Lui_protocol.backend =
    {backend_profile=Lui_protocol.profile IOS SwiftUIHost;
     apply_batch=(fun batch->ops:=List.rev_append batch.Lui_protocol.ops !ops;true)} in
  let app=Lui_app.create_with_extensions backend Journal_lui_native.registry () (fun () ()->())
    (fun _ _ _ -> Journal_view.mount (Application.For_testing.favorites_page (Coordination_test_fixture.favorites items))) in
  Fun.protect ~finally:(fun ()->ignore(Lui_app.dispose app)) (fun () ->
    Alcotest.(check bool) "Favorites mounts" true (Lui_app.start app);
    ignore(Lui_app.flush app);
       let has prop value =
         List.exists
           (function
             | Lui_protocol.SetProp (_, p, v) -> p = prop && v = value
             | _ -> false)
           !ops
       in
    Alcotest.(check bool) "favorite block uses compact reading text" true
      (List.exists (function
        | Lui_protocol.SetExtensionProp (_, "payload", StringValue payload) ->
          let json = Yojson.Safe.from_string payload in
          let member name = Yojson.Safe.Util.member name json in
          member "mode" = `String "bounded-text"
          && member "text" = `String "Favorite [[Named page]]"
          && member "maxLines" = `Int 1
        | _ -> false) !ops);
    Alcotest.(check bool) "page title keeps the single-line policy" true
      (has StyleClass (StringValue "single-line"));
    Alcotest.(check bool) "status is omitted" false (has TextValue (StringValue "Todo"));
    Alcotest.(check bool) "page icon" true (has IconName (StringValue "app:doc-text"));
    let bullet = List.find_map (function
      | Lui_protocol.SetProp (id,IconName,StringValue "app:circle-fill") -> Some id
      | _ -> None) !ops in
    Alcotest.(check bool) "block uses a solid text bullet" true (Option.is_some bullet);
    let bullet = Option.get bullet in
    List.iter (fun key ->
      let size = List.find_map (function
        | Lui_protocol.SetProp (id,p,Lui_protocol.IntValue value)
          when id=bullet && p=key -> Some value
        | _ -> None) !ops in
      Alcotest.(check bool) "bullet is smaller than a task control" true
        (Option.fold ~none:false ~some:(fun value -> value>0 && value<=8) size))
      [Lui_protocol.WidthValue;HeightValue];
    Alcotest.(check bool) "no hollow task-like circle" false (has IconName (StringValue "app:circle"));
    Alcotest.(check bool) "no trailing arrow" false (has IconName (StringValue "app:chevron-right"));
       Alcotest.(check int)
         "uses LUI list"
         1
         (List.length
            (List.filter
               (function
                 | Lui_protocol.CreateNode (_, ListContainer) -> true
                 | _ -> false)
               !ops));
    Alcotest.(check bool) "no Journal list extension" false
         (List.exists
            (function
              | Lui_protocol.CreateExtension (_, "journal-list", _) -> true
              | _ -> false)
            !ops))
;;

let test_root_capture_placement () =
  List.iter (fun platform ->
    List.iter (fun favorites ->
      List.iter (fun capture_enabled ->
        let ops = ref [] in
        let backend : Lui_protocol.backend =
          { backend_profile = Lui_protocol.profile IOS SwiftUIHost
          ; apply_batch = (fun batch -> ops := batch.Lui_protocol.ops @ !ops; true) } in
        let noop = Journal_view.Event.Handler.create (fun _ -> ()) in
        let app = Lui_app.create_with_extensions backend Journal_lui_native.registry ()
          (fun () () -> ()) (fun _ _ _ ->
            Journal_view.mount (Journal_header.view
              ~key:(Journal_view.Key.string "capture-placement") ~platform
              ~context:(if favorites then Journal_header.Context.favorites else Journal_header.Context.journals)
              ~sync_phase:None ~sync_error:None ~on_error_info:None ~on_account_action:None
              ~local_deletion_available:false ~filter_control:None ~on_journals:noop ~on_favorites:noop
              ~on_capture:noop ~scroll_visible:true ~on_scroll_down:None ~capture_enabled ~capture_expanded:None
              ~body:(Journal_view.View.text "Root body"))) in
        Fun.protect ~finally:(fun () -> ignore (Lui_app.dispose app)) (fun () ->
          Alcotest.(check bool) "root header mounts" true (Lui_app.start app);
          ignore (Lui_app.flush app);
          let has key value = List.exists (function
            | Lui_protocol.SetProp (_,p,Lui_protocol.StringValue text) -> p=key && text=value
            | _ -> false) !ops in
          if platform = "ios" then (
            let bar = List.find_map (function
              | Lui_protocol.SetExtensionProp (_, "payload", Lui_protocol.StringValue text) ->
                let open Yojson.Safe.Util in
                let json = Yojson.Safe.from_string text in
                if member "mode" json = `String "bottom-bar" then Some json else None
              | _ -> None) !ops |> Option.get in
            let open Yojson.Safe.Util in
            Alcotest.(check bool) "Favorites selection reaches the native bar" favorites
              (bar |> member "active" |> to_bool);
            Alcotest.(check bool) "Capture admission reaches the native bar" capture_enabled
              (bar |> member "controls" |> to_bool))
          else (
            Alcotest.(check bool) "Capture is only mounted in Journals root" (not favorites)
              (has AccessibilityIdentifier "journal-capture-open");
            Alcotest.(check bool) "Favorites has no Capture action/semantics" (not favorites)
              (has AccessibilityLabel "Capture");
            List.iter (fun destination ->
              Alcotest.(check bool) "destination navigation remains mounted" true
                (has AccessibilityLabel destination)) ["Journals";"Favorites"]))) [false;true])
      [false;true]) ["ios";"macos"]
;;

let test_timeline_relative_date_headers () =
  let noop = Journal_view.Event.Handler.create (fun _ -> ()) in
  let check ~today ~yesterday ~other =
    let module T = Journal_timeline_state in
    let days = [today; yesterday; other] in
    let block day =
      Journal_model.create ~id:(Printf.sprintf "%08d-0000-4000-8000-000000000001" day)
        ~page_id:(Printf.sprintf "%08d-0000-4000-8000-000000000002" day)
        ~journal_day:day ~parent_id:None ~sibling_order:"a" ~source:"Date fixture"
        ~task_state:No_status ~child_count:0 ~revision:"r1"
        ~last_mutation_id:"00000001-0000-4000-8000-000000000003"
        ~creation_time:(Journal_time.create ~instant_unix_ms:0L ~local_day:day
          ~local_minute_of_day:0 |> Result.get_ok) |> Result.get_ok
    in
    let feed : Journal_graph_projection.feed =
      { days = List.map (fun day ->
          { Journal_graph_projection.page =
              { id = string_of_int day; day; title = "fallback" }
          ; entries = [{block=block day; child_summaries=[]}]; has_more_entries = false; continuation = None }) days
      ; slot_count = 5; continuation = None; prioritized_day = None }
    in
    let advance state event = (T.step state event).next in
    let state = T.initial { today } |> Result.get_ok
      |> fun state -> advance state (Begin_request { generation = 1L; request = Feed { cursor = None } })
      |> fun state -> advance state (Apply_feed { generation = 1L; feed })
    in
    let build state = Journal_timeline.view ~state
      ~render_source:Fun.id ~render_media:(fun ~title:_ ~root:_ ~image_children:_ child -> child)
      ~day_presentation:(fun day -> Journal_calendar.present_journal_day day |> Result.to_option)
      ~on_visible_range:noop ~on_scroll_completed:noop ~on_retry_day:noop
      ~on_open_block:noop ~delete_enabled:false ~actions_enabled:false
      ~on_status:noop ~on_delete:noop ~on_copy:noop ~on_copy_reference:noop ()
      |> Journal_view.View.Body.Private.to_widget
    in
    with_chrome_payloads state build (fun app payloads ->
      let header day =
        let title = (Journal_calendar.present_journal_day day |> Result.get_ok).date_text in
        Hashtbl.fold (fun _ props found ->
          let open Yojson.Safe.Util in
          if member "mode" props = `String "header" && member "title" props = `String title
          then Some props else found) payloads None |> Option.get
      in
      let assert_label day expected =
        let actual = Yojson.Safe.Util.member "text" (header day) in
        Alcotest.(check (option string)) (Printf.sprintf "relative label %d today %d" day today)
          expected
          (match actual with
           | `String text -> Some text
           | _ -> None)
      in
      assert_label today (Some "today");
      assert_label yesterday (Some "yesterday");
      assert_label other None;
      ignore (Lui_app.send app (advance state (Set_today { today = yesterday })));
      ignore (Lui_app.flush app);
      assert_label yesterday (Some "today");
      assert_label today None)
  in
  List.iter (fun (today, yesterday, other) -> check ~today ~yesterday ~other)
    [20261014,20261013,20261012; 20261001,20260930,20261002;
     20270101,20261231,20261230; 20240301,20240229,20240228;
     20260301,20260228,20260302; 20260309,20260308,20260307;
     20261102,20261101,20261031];
  let sample seconds offset = Journal_calendar.Sampler.create
      ~clock:(fun () -> seconds) ~localtime:(fun instant -> Unix.gmtime (instant +. offset)) ()
    |> Journal_calendar.Sampler.sample |> Result.get_ok |> Journal_calendar.local_day in
  check ~today:(sample 1_788_537_600. (-28_800.)) ~yesterday:20260903 ~other:20260905;
  check ~today:(sample 1_788_537_600. 28_800.) ~yesterday:20260904 ~other:20260903;
  check ~today:(sample 1_786_204_740. 28_800.) ~yesterday:20260807 ~other:20260809;
  check ~today:(sample 1_786_204_800. 28_800.) ~yesterday:20260808 ~other:20260807
;;

let test_detail_empty_navigation_title () =
  let noop = Journal_view.Event.Handler.create (fun _ -> ()) in
  let build () = Journal_header.detail ~capture_enabled:true ~on_capture:noop
      ~copy_enabled:true ~on_copy:noop ~copy_feedback:None (Journal_view.View.text "Detail body")
    |> Journal_view.View.Body.Private.to_widget
  in
  with_chrome_payloads () build (fun _ payloads ->
    let detail = Hashtbl.fold (fun _ props found ->
      if Yojson.Safe.Util.member "mode" props = `String "detail" then Some props else found)
      payloads None |> Option.get in
    Alcotest.(check string) "native Detail bar has an empty title" ""
      (Yojson.Safe.Util.member "title" detail |> Yojson.Safe.Util.to_string))
;;

let test_reactive_header_current_controls () =
  let props = Hashtbl.create 128 in
  let bar_props = Hashtbl.create 1 in
  let track_teardown =
    track_wire_teardown (fun id ->
      Hashtbl.filter_map_inplace
        (fun (node, _) value -> if node = id then None else Some value)
        props)
  in
  let backend : Lui_protocol.backend =
    { backend_profile = Lui_protocol.profile IOS SwiftUIHost
    ; apply_batch =
        (fun batch ->
          List.iter
            (fun op ->
               track_teardown op;
               match op with
               | Lui_protocol.SetProp (id, key, value) ->
                 Hashtbl.replace props (id, key) value
               | RemoveProp (id, key) -> Hashtbl.remove props (id, key)
               | SetExtensionProp (id, "payload", StringValue text) ->
                 let json = Yojson.Safe.from_string text in
                 if Yojson.Safe.Util.member "mode" json = `String "bottom-bar"
                 then Hashtbl.replace bar_props id json
               | _ -> ())
            batch.Lui_protocol.ops;
          true)
    }
  in
  let find key text =
    Hashtbl.fold
      (fun (id, property) value found ->
         if key = property && value = Lui_protocol.StringValue text
         then Some id
         else found)
      props
      None
  in
  let capture_count = ref 0
  and error_count = ref 0 in
  let handler f = Journal_view.Event.Handler.create (fun _ -> f ()) in
  let noop = handler (fun () -> ()) in
  let initial : Journal_header.presentation =
    { sync_phase = None
    ; sync_error = None
    ; error_available = false
    ; local_deletion_available = false
    ; capture_enabled = true
    ; composer_open = false
    ; scroll_visible = true
    }
  in
  let app =
    Lui_app.create_with_extensions
      backend
      Journal_lui_native.registry
      initial
      (fun _ next -> next)
      (fun _ signal _ ->
         Journal_view.mount
           (Journal_header.reactive_view
              ~presentation_signal:signal
              ~key:(Journal_view.Key.string "reactive-header")
              ~platform:"ios"
              ~context:Journal_header.Context.journals
              ~sync_phase:None
              ~sync_error:None
              ~on_error_info:(Some (handler (fun () -> incr error_count)))
              ~on_account_action:(Some (fun _ -> ()))
              ~local_deletion_available:false
              ~filter_control:None
              ~on_journals:noop
              ~on_favorites:noop
              ~on_capture:(handler (fun () -> incr capture_count))
              ~scroll_visible:true
              ~on_scroll_down:None
              ~capture_enabled:false
              ~capture_expanded:None
              ~body:(Journal_view.View.text "Persistent header body")))
  in
  Fun.protect
    ~finally:(fun () -> ignore (Lui_app.dispose app))
    (fun () ->
       Alcotest.(check bool) "reactive header mounts" true (Lui_app.start app);
       ignore (Lui_app.flush app);
       let body = Option.get (find TextValue "Persistent header body") in
       let capture = Hashtbl.to_seq_keys bar_props |> Seq.uncons |> Option.get |> fst in
       let check_capture_enabled expected =
         Alcotest.(check bool) "native Capture enabled prop" expected
           (Yojson.Safe.Util.member "controls" (Hashtbl.find bar_props capture)
            |> Yojson.Safe.Util.to_bool)
       in
       let press_capture () =
         let values = Lui_protocol.String_map.(empty
           |> add "id" (Lui_protocol.IntValue 1)
           |> add "payload" (Lui_protocol.StringValue "capture")) in
         ignore (Lui_app.dispatch_event app
           (Lui_protocol.ExtensionEvent (capture, "journal-chrome", "event", values)))
       in
       check_capture_enabled true;
       ignore
         (Lui_app.send
            app
            { initial with
              capture_enabled = false
            ; error_available = true
            ; local_deletion_available = true
            });
       ignore (Lui_app.flush app);
       check_capture_enabled false;
       press_capture ();
       ignore (Lui_app.flush app);
       Alcotest.(check int) "Capture consults current disabled gate" 0 !capture_count;
       Alcotest.(check bool)
         "current graph cannot be deleted from the account menu"
         true
         (Option.is_none (find TextValue "Delete local graph copy"));
       ignore
         (Lui_app.dispatch_event
            app
            (Press (Option.get (find AccessibilityLabel "Error info"))));
       ignore (Lui_app.flush app);
       Alcotest.(check int)
         "newly visible error control invokes its handler"
         1
         !error_count;
       ignore (Lui_app.send app initial);
       ignore (Lui_app.flush app);
       check_capture_enabled true;
       press_capture ();
       ignore (Lui_app.flush app);
       Alcotest.(check int)
         "same Capture handler reads newly enabled gate"
         1
         !capture_count;
       Alcotest.(check bool)
         "removed cache capability removes menu action"
         true
         (Option.is_none (find TextValue "Delete local graph copy"));
       Alcotest.(check bool)
         "cleared error capability removes error action"
         true
         (Option.is_none (find AccessibilityLabel "Error info"));
       let spinner = ref None in
       List.iter (fun phase ->
         ignore (Lui_app.send app {initial with sync_phase=Some phase});
         ignore (Lui_app.flush app);
         let current = find AccessibilityIdentifier "journal-header-sync-progress" in
         (match !spinner with
          | None -> spinner := current
          | Some id -> Alcotest.(check (option int))
              "all active phases retain the same existing spinner" (Some id) current);
         Alcotest.(check bool) "shared active phase shows header progress" true
           (Option.is_some current))
         [Service.Connecting; Pulling; Submitting];
       ignore (Lui_app.send app {initial with sync_phase=Some Service.Current});
       ignore (Lui_app.flush app);
       Alcotest.(check bool) "settled shared owner removes progress" true
         (Option.is_none (find AccessibilityIdentifier "journal-header-sync-progress"));
       Alcotest.(check int)
         "control changes preserve body node identity"
         body
         (Option.get (find TextValue "Persistent header body")))
;;

let test_favorites_native_visibility_retires_media () = run_favorites_native_visibility ()

let test_application_region_visible () =
  run_favorites_native_visibility ~check_visible:true ()
;;

let test_application_region_hidden () =
  run_favorites_native_visibility ~check_hidden:true ()
;;

let test_application_region_draft () =
  run_favorites_native_visibility ~check_draft:true ()
;;

let test_application_region_detail () =
  run_favorites_native_visibility ~check_detail:true ()
;;

let test_application_region_error_control () =
  run_favorites_native_visibility ~check_error_control:true ()
;;

let test_application_region_chrome () =
  run_favorites_native_visibility ~check_chrome:true ()
;;

let test_application_region_generation () =
  run_favorites_native_visibility ~check_generation:true ()
;;

let test_application_region_capture_bots_during_status exit =
  run_favorites_native_visibility ~check_ios_capture:true
    ~task_default_status:false ~capture_status_exit:exit ()
;;

let test_application_ios_capture () =
  run_favorites_native_visibility ~check_ios_capture:true ()
;;

let test_fixture_exception_cleanup exception_ =
  let observed =
    try
      run_favorites_native_visibility ~on_initialized:(fun () -> raise exception_) ();
      false
    with
    | actual when actual == exception_ -> true
  in
  Alcotest.(check bool) "fixture preserves its original exit" true observed;
  check_fixture_worker_idle ()
;;

let unlock_fixture ?(worker_failure = false) ?(queue_full = false) ?(fail_init = false) ?(cold_start = false)
    ?(attach_mirror = false) ?(graph_first = false)
    ?(attachment_stage = Atomic.make 0) ?(finish_attachment = Atomic.make true)
    ?(on_timeline_presented = fun _ -> ())
    ?on_platform_request ?(on_auth_classified = fun _ -> ())
    ?(on_local_account_command = fun _ -> ())
    ?(on_auth_handled = fun _ _ -> ()) () =
  let module W = Logseq_db_worker_lui.Journal_worker in
  let graph_id =
    Logseq_db_types.Graph_types.Uuid.of_string "00000000-0000-0000-0000-000000000901"
    |> Result.get_ok
  in
  let module C = Logseq_sync_pure_reducer.Core in
  let prompt = Unlock_test_fixture.synthetic_unlock_prompt graph_id in
  let core = ref prompt.next in
  let manager : Service.state =
    { snapshot =
        { sync_phase = Offline
        ; resident_graphs=[];resident_scopes=[]
        ; catalog =
            [ { graph_id
              ; name = "Private Journal"
              ; schema = { major = 65; minor = 33; exact = true }
              ; encrypted = true
              }
            ]
        ; selected_graph = Some graph_id
        ; applied_server_t = None
        ; unlock = (C.state !core).snapshot.unlock
        ; timeline_presentation_pending = false
        ; startup =
            { authenticated = true; local_access=Service.Local_available; network_phase=Service.Online_by_user
            ; catalog_loading = false
            ; awaiting_selection = false
            ; restoring_local = false
            ; bootstrapping = false
            ; awaiting_e2ee_password = true
            ; failure = None
            ; account_generation = 1
            ; graph_generation = 1
            ; presentation_generation = (C.state !core).snapshot.startup.presentation_generation
            }
        ; last_error_attention = None; last_error = None
        ; local_deletion = None
        }
    ; diagnostics = { groups = [] }
    }
  in
  let manager = if cold_start then
    { manager with snapshot = { manager.snapshot with startup =
      { manager.snapshot.startup with authenticated = false; local_access = Service.Local_pending
      ; network_phase = Service.Local_only; awaiting_e2ee_password = false }
      ; unlock = C.Unlock_inactive } }
    else manager in
  let graph_reads = Atomic.make 0 in
  let manager=fixture_with_scope manager in
  let current = Atomic.make manager in
  let graph_phase = Atomic.make Logseq_db_worker.Graph_closed in
  let submissions = Atomic.make [] in
  let release = Atomic.make false in
  let client = ref None in
  let worker =
    W.Service.create
      ~push_topic_count:9
      ~merge_push:Service.coalesce_push
      ~concurrency:Serial
      ~control_topic_count:2
      ~classify_control:(function
        | Service.Client_command (Reconcile_authenticated_user {user_id}) ->
          on_auth_classified user_id;
          Some (W.Latest {topic=1; key=Option.value user_id ~default:"none"; invalidates=Some 0})
        | _ -> None)
      ~handle_control:(fun () _ -> ())
      ~init:(fun context _ ->
        W.Session_context.emit
          context
          ~topic:Service.manager_topic
          (Service.Client_state_changed manager);
        Ok ())
      ~handle:(fixture_observations (fun context () request ->
        let publish value =
          Atomic.set current value;
          W.Request_context.emit
            context
            ~topic:Service.manager_topic
            (Service.Client_state_changed value)
        in
        match request with
        | Coordination_prepare_host_change _ | Coordination_apply_host_change _ | Coordination_confirm_host_change _ | Coordination_finalize_asset_demand _ | Coordination_finalize_observation _ | Coordination_quiesce_writers _ | Coordination_import _ | Coordination_recover_import_inputs _ | Coordination_confirm_import_input _ | Coordination_acknowledge_import_input _ | Coordination_asset_demand _ | Coordination_release_asset_demand _ -> Error "Unused typed asset fixture command"
        | Register_coordination registration -> Ok(Service.Coordination_registered(
            fixture_coordination ~phase:(Atomic.get graph_phase) (Atomic.get current) registration))
        | Release_coordination registration -> Ok(Service.Coordination_released registration)
        | Coordination_observe _ | Coordination_refresh_observation _ | Coordination_release_observation _ ->
          Error "Observation is not used by this fixture"
        | Coordination_mutation _ | Coordination_confirm _ | Coordination_acknowledge_changes _ | Coordination_recover_mutations _ | Coordination_acknowledge_mutation _ -> Error "Unused durable coordination fixture"
        | Service.Inspect_local_copy _ | Service.Delete_local_copy _ -> Error "Unused fixture local-copy query"
        | Service.Get_timeline_unread _ -> Ok (Service.Timeline_unread Rrbvec.empty)
        | Service.Get_graph_state | Get_graph_state_at _ ->
          if queue_full && Atomic.fetch_and_add graph_reads 1 > 1
          then
            while not (Atomic.get release) do
              Eio.Time.Mono.sleep (W.Request_context.clock context) 0.001
            done;
          Ok
            (Service.Graph_state
               { generation = 1
               ; graph_id = (Atomic.get current).snapshot.selected_graph
               ; phase = Atomic.get graph_phase
               ; error = None
               })
        | Client_command (Submit_e2ee_password _) when worker_failure ->
          Error "Synthetic unlock worker failure"
        | Client_command (Submit_e2ee_password (challenge, password)) ->
          let unlocking = C.step !core (C.E2ee_password_submitted (challenge, password)) in
          core := unlocking.next;
          Atomic.set submissions (password :: Atomic.get submissions);
          let old = Atomic.get current in
          publish
            { old with
              snapshot =
                { old.snapshot with
                  unlock = (C.state !core).snapshot.unlock
                ; startup =
                    { old.snapshot.startup with
                      awaiting_e2ee_password = false
                    ; failure = None
                    }
                ; last_error_attention = None; last_error = None
                }
            };
          let delay =
            if Sys.getenv_opt "JOURNAL_UNLOCK_SYNTHETIC_HOST" = Some "1" then 30. else 8.
          in
          let deadline = Unix.gettimeofday () +. delay in
          while (not (Atomic.get release)) && Unix.gettimeofday () < deadline do
            Eio.Time.Mono.sleep (W.Request_context.clock context) 0.01
          done;
          if attach_mirror then (
            let private_key = List.find_map (function
              | C.Run (C.Request (ticket, C.Unlock_private_key _)) -> Some (C.step !core
                  (C.Runner_completed (C.Completion (ticket, Ok ()))))
              | _ -> None) unlocking.effects |> Option.get in
            let graph_key = List.find_map (function
              | C.Run (C.Request (ticket, C.Fetch_and_unlock_graph_key request)) ->
                Some (C.step private_key.next (C.Runner_completed (C.Completion
                  (ticket, Ok (C.graph_key_handle ~id:"synthetic-key" ~scope:request.scope)))))
              | _ -> None) private_key.effects |> Option.get in
            let attach = List.find_map (function C.Delegate (C.Attach_graph request) -> Some request
              | _ -> None) graph_key.effects |> Option.get in
            let token = Logseq_overlay_db.Types.sync_token_of_string "sync-token:v1:synthetic-unlock"
              |> Result.get_ok in
            let sync = Logseq_overlay_db.Types.sync_view ~token
              ~checkpoint:(server_cursor_of_int 51) ~submissions:[] in
            let completed = C.step graph_key.next (C.Graph_attached { scope = attach.scope; sync }) in
            core := completed.next;
            let attached =
              { old with snapshot = { old.snapshot with
                  unlock = (C.state !core).snapshot.unlock
                ; applied_server_t = Some (server_cursor_of_int 51)
                ; timeline_presentation_pending = true
                ; startup = { old.snapshot.startup with
                    awaiting_e2ee_password = false; restoring_local = false
                  ; local_access = Service.Local_available; failure = None }
                ; last_error_attention = None; last_error = None } }
            in
            let manager_changed () = publish attached in
            let graph_changed () =
              Atomic.set graph_phase Logseq_db_worker.Graph_open;
              W.Request_context.emit context ~topic:Service.graph_state_topic
                (Service.Graph_state_changed
                   { generation = 1; graph_id = Some graph_id; phase = Graph_open; error = None })
            in
            (if graph_first then graph_changed else manager_changed) ();
            Atomic.set attachment_stage 1;
            while not (Atomic.get finish_attachment) do
              Eio.Time.Mono.sleep (W.Request_context.clock context) 0.001
            done;
            (if graph_first then manager_changed else graph_changed) ();
            Atomic.set attachment_stage 2)
          else (
            let failed = List.find_map (function
              | C.Run (C.Request (ticket, C.Unlock_private_key _)) -> Some (C.step !core
                  (C.Runner_completed (C.Completion (ticket,
                    Error (C.Effect_failed "Could not unlock the graph. Check your encryption password and try again.")))))
              | _ -> None) unlocking.effects |> Option.get in
            core := failed.next;
            publish
            { manager with
              snapshot =
                { manager.snapshot with
                  unlock = (C.state !core).snapshot.unlock
                ; startup = { manager.snapshot.startup with failure = Some During_e2ee }
                ; last_error =
                    Some
                      "Could not unlock the graph. Check your encryption password and \
                       try again."
                }
            });
          Ok Service.Client_command_completed
        | Client_command (Acknowledge_timeline_presented scope) ->
          on_timeline_presented scope;
          let value = Atomic.get current in
          publish { value with snapshot = { value.snapshot with timeline_presentation_pending = false } };
          Ok Service.Client_command_completed
        | Client_command Return_to_graph_picker ->
          publish
            { manager with
              snapshot =
                { manager.snapshot with
                  selected_graph = None
                ; unlock = C.Unlock_inactive
                ; startup =
                    { manager.snapshot.startup with
                      awaiting_selection = true
                    ; awaiting_e2ee_password = false
                    }
                }
            };
          Ok Service.Client_command_completed
        | Client_command (Request_sign_in scope) ->
          let value = Atomic.get current in
          let startup = value.snapshot.startup in
          if scope.account_generation = startup.account_generation
             && scope.presentation_generation = startup.presentation_generation
          then publish value;
          Ok Service.Client_command_completed
        | Client_command (Select_graph _) | Client_command(Focus_resident_graph _) ->
          publish manager;
          Ok Service.Client_command_completed
        | Client_command (Reconcile_authenticated_user { user_id }) ->
          on_auth_handled user_id (W.Request_context.request_id context);
          Ok Service.Client_command_completed
        | Client_command ((Restore_local_account _ | Local_account_unavailable _) as command) ->
          on_local_account_command command;
          Ok Service.Client_command_completed
        | Client_command _ | Asset_command _ | Asset_command_at _ | Release_asset_file _ ->
          Ok Service.Client_command_completed
        | Acquire_asset_file _ | Acquire_imported_file _ -> Ok (Service.Asset_file None)
        | Coordination_query source when attach_mirror ->
          let Read.Read_query(budget,query)=source.read in
          let module F=Read.For_worker in
          let sample :type a. a Read.query -> (a,Read.error)result=fun query->match query with

            | Read.Graph_info -> (Ok(F.graph_info ~graph_uuid:(graph_id) ~graph_name:("Synthetic") ~schema:({ major = 65; minor = 33 }) ~admission_facts:([]) ~journal_title_format:(None) ~limits:({ response_budget_bytes = Worker_pure_data.maximum_response_bytes
                  ; outbox_max_records = 4096; outbox_max_bytes = 8388608
                  ; change_max_items = 4096; change_max_bytes = 1048576
                  ; dispatcher_capacity = 256; wire_batch_max_bytes = 262144 }) ~generation:("g") ~projection_revision:("p")))
            | Read.Timeline_read {query=timeline;_} ->
              Ok (Ok (fixture_timeline_packet budget timeline ~items:[] ~next:None))
            | Read.Timeline_check receipts -> Ok (fixture_timeline_check budget receipts)
            | _ -> (Error((fun code message->Read.Service_failed(code^": "^message)) ("UnusedFixtureRead") ("Unused unlock fixture read")))

          in Ok(Service.Coordination_queried{registration=source.registration;owner=source.owner;
            request_id=source.request_id;answer=F.answer budget query(sample query)})
        | Import_asset _ | Import_asset_at _ | Coordination_query _ ->
          Error "Unused isolated password fixture command"))
      ~shutdown:(fun () -> ())
      ()
  in
  let hooks =
    Application.For_testing.app_with_service
      ~on_client:(fun value -> client := Some value; if fail_init then failwith "synthetic init failure")
      ?on_platform_request
      worker
  in
  hooks, submissions, release, client
;;

let test_failed_init_disposes_context () =
  let hooks, _, release, client = unlock_fixture ~fail_init:true () in
  let startup = Logseq_db_worker.Config.create
      ~application_support_directory:"/tmp/journal-init-synthetic"
      ~target:(Managed_sync {base_url="https://example.invalid"})
      ~compatibility_profile:Logseq_65_33_or_newer
      ~response_budget_bytes:Worker_pure_data.maximum_response_bytes
      ~default_page_size:Worker_pure_data.default_page_size
      |> Result.get_ok |> Journal_startup.encode |> Result.get_ok |> Bytes.to_string in
  Fun.protect ~finally:(fun () -> Atomic.set release true; ignore(hooks.dispose());
    Option.iter Logseq_db_worker_lui.Journal_worker_runtime.stop !client) (fun () ->
      let failed = try ignore(hooks.init 2 2 startup); false with _ -> true in
      Alcotest.(check bool) "init exception reaches native boundary" true failed;
      Alcotest.(check int) "failed startup releases its mounted context" 0 (hooks.root_node ()))
;;

let test_repeated_native_sign_in_intent_receives_permission () =
  let requests = ref [] in
  let hooks, _, release, client =
    unlock_fixture ~on_platform_request:(fun bytes -> requests := Bytes.copy bytes :: !requests) ()
  in
  let permit_count () =
    List.fold_left (fun count bytes ->
      if Bytes.length bytes >= 8 && Bytes.get_uint16_le bytes 6 = 30 then count + 1 else count)
      0 !requests
  in
  let wait label predicate =
    let deadline = Unix.gettimeofday () +. 2. in
    while not (predicate ()) && Unix.gettimeofday () < deadline do
      ignore (hooks.pump ());
      Unix.sleepf 0.001
    done;
    Alcotest.(check bool) label true (predicate ())
  in
  let startup =
    Logseq_db_worker.Config.create
      ~application_support_directory:"/tmp/journal-online-permission-synthetic"
      ~target:(Managed_sync { base_url = "https://example.invalid" })
      ~compatibility_profile:Logseq_65_33_or_newer
      ~response_budget_bytes:Worker_pure_data.maximum_response_bytes
      ~default_page_size:Worker_pure_data.default_page_size
    |> Result.get_ok |> Journal_startup.encode |> Result.get_ok |> Bytes.to_string
  in
  let send_intent ?(tag = 34) account_generation presentation_generation =
    let scope : Service.startup_scope = { account_generation; presentation_generation } in
    let bytes = Journal_platform.scoped_online_requested_request scope |> Bytes.copy in
    Bytes.set_uint16_le bytes 6 tag;
    hooks.platform_event (Bytes.to_string bytes)
  in
  Fun.protect
    ~finally:(fun () ->
      Atomic.set release true;
      ignore (hooks.dispose ());
      Option.iter Logseq_db_worker_lui.Journal_worker_runtime.stop !client)
    (fun () ->
      ignore (hooks.init 2 2 startup);
      wait "initial Online_by_user permission" (fun () -> permit_count () >= 1);
      requests := [];
      send_intent 1 2;
      wait "same-phase sign-in receives permission" (fun () -> permit_count () >= 1);
      send_intent 1 2;
      wait "reopened sign-in receives permission" (fun () -> permit_count () >= 2);
      let before = permit_count () in
      send_intent 0 0;
      for _ = 1 to 100 do ignore (hooks.pump ()); Unix.sleepf 0.001 done;
      Alcotest.(check int) "stale startup intent cannot grant permission" before (permit_count ());
      send_intent ~tag:35 1 2;
      send_intent 1 2;
      for _ = 1 to 100 do ignore (hooks.pump ()); Unix.sleepf 0.001 done;
      Alcotest.(check int) "queued cancellation fences old-scope retry" before (permit_count ()))
;;

let test_local_account_failure_retries_local_discovery ?(typed_reason=false) ?(retired_scope=false) () =
  let requests = ref [] in
  let hooks, _, release, client = unlock_fixture ~cold_start:true
      ~on_platform_request:(fun bytes -> requests := !requests @ [Bytes.copy bytes]) () in
  let props = Hashtbl.create 32 in
  let teardown=track_json_wire_teardown (Hashtbl.remove props) in
  let consume patch = if patch <> "" then
    let open Yojson.Safe.Util in
    Yojson.Safe.from_string patch |> member "ops" |> to_list |> List.iter (fun op ->
      teardown op;
      match member "op" op |> to_string with
      | "create-node" | "create-extension" -> Hashtbl.replace props (member "id" op |> to_int) []
      | "set-prop" | "set-extension-prop" ->
        let id=member "id" op |> to_int in
        let key=member "property" op |> to_string in
        let old=Option.value (Hashtbl.find_opt props id) ~default:[] in
        Hashtbl.replace props id ((key,member "value" op)::List.remove_assoc key old)
      | _ -> ()) in
  let find name = Hashtbl.fold (fun id props found ->
    if List.assoc_opt "accessibility-identifier" props = Some (`String name) then Some id else found) props None in
  let local_requests () = List.filter (fun bytes -> Bytes.get_uint16_le bytes 6 = 20) !requests in
  let wait label predicate =
    let deadline=Unix.gettimeofday () +. 2. in
    while not (predicate ()) && Unix.gettimeofday () < deadline do consume (hooks.pump ()); Unix.sleepf 0.001 done;
    Alcotest.(check bool) label true (predicate ()) in
  let config=Logseq_db_worker.Config.create ~application_support_directory:"/tmp/journal-local-retry-synthetic"
      ~target:(Managed_sync {base_url="https://example.invalid"}) ~compatibility_profile:Logseq_65_33_or_newer
      ~response_budget_bytes:Worker_pure_data.maximum_response_bytes
      ~default_page_size:Worker_pure_data.default_page_size
      |> Result.get_ok |> Journal_startup.encode |> Result.get_ok |> Bytes.to_string in
  Fun.protect ~finally:(fun () -> Atomic.set release true; ignore(hooks.dispose ());
      Option.iter Logseq_db_worker_lui.Journal_worker_runtime.stop !client) (fun () ->
    consume (hooks.init 2 2 config);
    wait "local discovery requested" (fun () -> local_requests () <> []);
    let typed_failure account =
      let bytes=Bytes.make 24 '\000' in
      Bytes.blit_string "LJF1" 0 bytes 0 4;
      Bytes.set_uint16_le bytes 4 20; Bytes.set_uint16_le bytes 6 9;
      Bytes.set_int64_le bytes 8 account;
      Bytes.to_string bytes in
    if retired_scope then (
      hooks.platform_failure (typed_failure 999L);
      for _=1 to 20 do consume(hooks.pump()); Unix.sleepf 0.001 done;
      Alcotest.(check bool) "retired native scope cannot fail current discovery" true
        (Option.is_none(find "journal-startup-retry")));
    hooks.platform_failure (if typed_reason then typed_failure 0L
      else Bytes.to_string (List.hd (local_requests ())));
    wait "local failure reaches its existing error page" (fun()->Hashtbl.fold(fun _ props found->found || List.assoc_opt "text" props=Some(`String "Unable to prepare your account"))props false);
    Alcotest.(check bool) "local failure has no user Retry" true(Option.is_none(find "journal-startup-retry"));
    if typed_reason then (
      consume(hooks.dispatch(Lui_protocol.Press(Option.get(find "journal-startup-diagnostics"))));
      wait "typed platform reason reaches mounted diagnostics" (fun()->Hashtbl.fold(fun _ props found->found ||
        List.assoc_opt "text" props=Some(`String "native.platform.network · The native account request could not connect. Check your connection and retry."))props false));
    Alcotest.(check bool) "local retry requests no online permission" false
      (List.exists (fun bytes -> Bytes.get_uint16_le bytes 6 = 30) !requests))
;;

let worker_data_capacity = 128

let test_pending_auth_never_replays_older_identity ~newer_accepted () =
  let module W = Logseq_db_worker_lui.Journal_worker in
  let observed = ref [] in
  let ready = ref false in
  let newer_request = Atomic.make None in
  let hooks, _, release, client = unlock_fixture ~queue_full:true
      ~on_platform_request:(fun bytes -> if Bytes.length bytes >= 8 && Bytes.get_uint16_le bytes 6 = 30 then ready := true)
      ~on_auth_classified:(fun user -> observed := !observed @ [user])
      ~on_auth_handled:(fun user request_id ->
        if user = Some "B" then Atomic.set newer_request (Some request_id)) () in
  let wait label predicate =
    let deadline = Unix.gettimeofday () +. 2. in
    while not (predicate ()) && Unix.gettimeofday () < deadline do Unix.sleepf 0.001 done;
    Alcotest.(check bool) label true (predicate ())
  in
  let payload user =
    let json = Yojson.Safe.to_string (`Assoc ["userId",`String user;
      "startupScope",`Assoc ["accountGeneration",`Int 1;"presentationGeneration",`Int 2]]) |> Bytes.of_string in
    let bytes = Bytes.make (32 + Bytes.length json) '\000' in
    Bytes.blit_string "LJP2" 0 bytes 0 4;
    Bytes.set_uint16_le bytes 4 2; Bytes.set_uint16_le bytes 6 7;
    Bytes.set_int32_le bytes 24 (Int32.of_int (Bytes.length json));
    Bytes.blit json 0 bytes 32 (Bytes.length json);
    Bytes.to_string bytes
  in
  let idle client =
    let metrics = W.Private.metrics (W.Private.pack_client client) in
    metrics.queued_requests = 0 && metrics.active_request_fibers = 0
    && W.For_testing.pending_output_count client = 0
  in
  let startup = Logseq_db_worker.Config.create
    ~application_support_directory:"/tmp/journal-auth-order-synthetic"
    ~target:(Managed_sync {base_url="https://example.invalid"})
    ~compatibility_profile:Logseq_65_33_or_newer
    ~response_budget_bytes:Worker_pure_data.maximum_response_bytes
    ~default_page_size:Worker_pure_data.default_page_size
    |> Result.get_ok |> Journal_startup.encode |> Result.get_ok |> Bytes.to_string in
  Fun.protect ~finally:(fun () -> Atomic.set release true; ignore (hooks.dispose ());
    Option.iter Logseq_db_worker_lui.Journal_worker_runtime.stop !client) (fun () ->
    ignore (hooks.init 2 2 startup);
    wait "initial manager available" (fun () -> ignore (hooks.pump ());
      !ready && (match !client with Some c -> idle c | None -> false));
    let client = Option.get !client in
    let completed_graph_reads = Hashtbl.create 64 in
    let completed_commands = Hashtbl.create 4 in
    W.on_event client (function
      | W.Response { request_id; outcome = Completed (Service.Graph_state _); _ } ->
        Hashtbl.replace completed_graph_reads request_id ()
      | W.Response { request_id; outcome = Completed Service.Client_command_completed; _ } ->
        Hashtbl.replace completed_commands request_id ()
      | _ -> ());
    let filled_requests = ref [] in
    let rec fill remaining = if remaining = 0 then failwith "fixture did not fill" else
      match W.send client Service.Get_graph_state with
      | Accepted request_id -> filled_requests := request_id :: !filled_requests; fill (remaining - 1)
      | Full -> () | _ -> failwith "fixture stopped" in
    fill (worker_data_capacity + 1);
    hooks.platform_event (payload "A"); ignore (hooks.pump ());
    Alcotest.(check bool) "older native identity reached Full admission" true (List.mem (Some "A") !observed);
    hooks.platform_event (payload "B");
    if newer_accepted then (
      Atomic.set release true;
      wait "response can release capacity" (fun () -> W.For_testing.pending_output_count client > 0);
      W.Private.deliver client ~max_events:1);
    ignore (hooks.pump ());
    Alcotest.(check bool) "newer native identity reached admission" true (List.mem (Some "B") !observed);
    Atomic.set release true;
    wait "deferred commands drained" (fun () ->
      ignore (hooks.pump ());
      List.for_all (Hashtbl.mem completed_graph_reads) !filled_requests
      && match Atomic.get newer_request with
         | None -> false
         | Some request_id -> Hashtbl.mem completed_commands request_id);
    let rec after_newer = function [] -> [] | Some "B" :: rest -> rest | _ :: rest -> after_newer rest in
    Alcotest.(check bool) "older identity never re-enters Latest after newer verification" false
      (List.mem (Some "A") (after_newer !observed)))
;;

let platform_packet_raw tag payload =
  let bytes = Bytes.make (32 + String.length payload) '\000' in
  Bytes.blit_string "LJP2" 0 bytes 0 4;
  Bytes.set_uint16_le bytes 4 2;
  Bytes.set_uint16_le bytes 6 tag;
  Bytes.set_int32_le bytes 24 (Int32.of_int (String.length payload));
  Bytes.blit_string payload 0 bytes 32 (String.length payload);
  Bytes.to_string bytes
;;

let platform_packet tag json = platform_packet_raw tag (Yojson.Safe.to_string json)
;;

let test_native_authority_precedes_delayed_local_binding () =
  List.iter (fun (user, expected_restores) ->
    let requests = ref [] and local_commands = Atomic.make 0 in
    let classified = ref false in
    let hooks, _, release, client = unlock_fixture
        ~cold_start:(expected_restores = 1)
        ~on_platform_request:(fun bytes -> requests := Bytes.copy bytes :: !requests)
        ~on_auth_classified:(fun _ -> classified := true)
        ~on_local_account_command:(fun _ -> Atomic.incr local_commands) () in
    let support=Filename.temp_file "journal-account-drafts-" "" in
    Unix.unlink support;Unix.mkdir support 0o700;
    let module Drafts=Journal_platform.Draft_store in
    let store=Drafts.create ~directory:support ~binding:{user_id="stale-local-A";managed_sync_origin="https://example.invalid"} in
    let media=Filename.concat support "picked.bin" in
    Out_channel.with_open_bin media(fun channel->output_string channel "private account attachment");
    let identity="70000000-0000-4000-a000-000000000001" in
    let selection=`Assoc["operation",`String identity;"asset",`String identity;
      "localMutation",`String identity;"metadataMutation",`String identity;
      "path",`String media;"title",`String "private attachment";"type",`String "bin"] in
    let staged=match Journal_asset_import.decode_event(Yojson.Safe.to_string
      (`Assoc["action",`String "picked";"selection",selection])) with
      |Ok(Picked(staged,_))->staged|_->failwith "invalid account attachment fixture" in
    let capture=(Result.get_ok (Journal_capture.Test.initial { session_number = 1L; source = "private account draft" }))
      |> fun capture->(Journal_capture.Test.step capture (Add_attachment staged)).next in
    Result.get_ok(Drafts.save store [Drafts.{graph=identity;parent=None;capture}]);
    Unix.unlink media;
    let startup = Logseq_db_worker.Config.create
        ~application_support_directory:support
        ~target:(Managed_sync {base_url="https://example.invalid"})
        ~compatibility_profile:Logseq_65_33_or_newer
        ~response_budget_bytes:Worker_pure_data.maximum_response_bytes
        ~default_page_size:Worker_pure_data.default_page_size
        |> Result.get_ok |> Journal_startup.encode |> Result.get_ok |> Bytes.to_string in
    Fun.protect ~finally:(fun () -> Atomic.set release true; ignore(hooks.dispose());
      Option.iter Logseq_db_worker_lui.Journal_worker_runtime.stop !client;
      ignore(Drafts.clear store);
      ignore(Drafts.clear(Drafts.create ~directory:support ~binding:{user_id="current-B";managed_sync_origin="https://example.invalid"}));
      Unix.rmdir(Filename.concat support "JournalDrafts-v1");
      let logs = Filename.concat support "Diagnostics" in
      if Sys.file_exists logs then (
        Array.iter (fun name -> Sys.remove (Filename.concat logs name)) (Sys.readdir logs);
        Unix.rmdir logs);
      Unix.rmdir support) (fun () ->
      ignore(hooks.init 2 2 startup);
      let deadline = Unix.gettimeofday () +. 2. in
      while not(List.exists(fun bytes->Bytes.length bytes>=8 && Bytes.get_uint16_le bytes 6=20) !requests)
          && Unix.gettimeofday()<deadline do ignore(hooks.pump());Unix.sleepf 0.001 done;
      Alcotest.(check bool) "local discovery is outstanding before SDK authority" true
        (List.exists(fun bytes->Bytes.length bytes>=8 && Bytes.get_uint16_le bytes 6=20) !requests);
      let deadline = Unix.gettimeofday () +. 2. in
      while not(List.exists(fun bytes->Bytes.length bytes>=8 && Bytes.get_uint16_le bytes 6=30) !requests)
          && Unix.gettimeofday()<deadline && expected_restores=0 do ignore(hooks.pump());Unix.sleepf 0.001 done;
      if expected_restores=1 then for _=1 to 20 do ignore(hooks.pump());Unix.sleepf 0.001 done;
      hooks.platform_event (platform_packet 7 (`Assoc ["userId", (match user with None->`Null|Some user->`String user);
        "startupScope",`Assoc["accountGeneration",`Int 1;"presentationGeneration",`Int 2]]));
      ignore(hooks.pump());
      Alcotest.(check bool) "current SDK authority reached host admission" true !classified;
      hooks.platform_response (platform_packet 21 (`Assoc ["userId",`String "stale-local-A";
        "managedSyncOrigin",`String "https://example.invalid"]));
      for _=1 to 20 do ignore(hooks.pump());Unix.sleepf 0.001 done;
      Alcotest.(check int) "local restoration respects current SDK identity" expected_restores
        (Atomic.get local_commands);
      if expected_restores=1 then (
        hooks.platform_event(platform_packet 7 (`Assoc["userId",`Null;
          "startupScope",`Assoc["accountGeneration",`Int 1;"presentationGeneration",`Int 2]]));
        for _=1 to 20 do ignore(hooks.pump());Unix.sleepf 0.001 done;
        Alcotest.(check int) "revocation before opening a graph removes account drafts" 0
          (List.length(Result.get_ok(Drafts.load store)));
        let account=Filename.concat(Filename.concat support "JournalDrafts-v1")
          (Digest.to_hex(Digest.string "https://example.invalid\000stale-local-A")) in
        Alcotest.(check bool) "revocation removes private attachment directory without an open store" false
          (Sys.file_exists account)))) [Some "current-B",0;None,0;Some "stale-local-A",1]
;;

let test_foreground_resident_remount_reuses_local_lifetime () =
  let module W = Logseq_db_worker_lui.Journal_worker in
  let module Session = Logseq_db_worker_lui.Journal_worker_session in
  let module G = Logseq_db_types.Graph_types in
  let origin = "https://example.invalid" in
  let graph_id =
    G.Uuid.of_string "95000000-0000-4000-8000-000000000001" |> Result.get_ok
  in
  let binding = platform_packet 21
    (`Assoc [ "userId", `String "fixture"; "managedSyncOrigin", `String origin ]) in
  let foreground_resumed =
    let payload = Bytes.make 16 '\000' in
    Bytes.blit_string "LJP1" 0 payload 0 4;
    Bytes.set_uint16_le payload 4 1;
    Bytes.set_uint16_le payload 6 2;
    Bytes.set_int64_le payload 8 1L;
    platform_packet_raw 15 (Bytes.to_string payload)
  in
  let make_valid ?(scope_generation = 1) () =
    let state = fixture_with_scope { Service.snapshot =
      { sync_phase = Offline; catalog = []; selected_graph = Some graph_id
      ; resident_graphs = []; resident_scopes = []; applied_server_t = None
      ; timeline_presentation_pending = false
      ; unlock = Logseq_sync_pure_reducer.Core.Unlock_inactive
      ; startup = { authenticated = false; local_access = Service.Local_available
        ; network_phase = Service.Local_only; catalog_loading = false
        ; awaiting_selection = false; restoring_local = false; bootstrapping = false
        ; awaiting_e2ee_password = false; failure = None
        ; account_generation = 1; graph_generation = 1; presentation_generation = 2 }
      ; last_error_attention = None; last_error = None; local_deletion = None }
      ; diagnostics = { groups = [] } } in
    let scope = List.hd state.Service.snapshot.resident_scopes in
    { state with snapshot = { state.snapshot with resident_graphs = [ graph_id ]
      ; resident_scopes = [ { scope with graph_generation = scope_generation } ] } }
  in
  let update_scope state (f : Service.asset_scope -> Service.asset_scope) =
    let scope = f (List.hd state.Service.snapshot.resident_scopes) in
    { state with snapshot = { state.Service.snapshot with resident_scopes = [ scope ] } }
  in
  let valid = make_valid () in
  let cold = { valid with snapshot = { valid.Service.snapshot with
    selected_graph = None; resident_graphs = []; resident_scopes = []
    ; startup = { valid.snapshot.startup with local_access = Service.Local_pending
      ; account_generation = 0; graph_generation = 0; presentation_generation = 0 } } } in
  let scenarios =
    [ "matching foreground resident", 1, `Matching
    ; "failed ownership retains restore", 2, `Failed
    ; "stale graph lifetime retains restore", 2, `Stale
    ; "mismatched account retains restore", 2, `Mismatched_user
    ; "mismatched origin retains restore", 2, `Mismatched_origin
    ]
  in
  List.iter
    (fun (label, expected_restores, scenario) ->
       let restores = Atomic.make 0 and foreground_true = Atomic.make 0 in
       let shutdown = Atomic.make false in
       let invalid =
         match scenario with
         | `Matching -> None
         | `Failed ->
           Some { valid with
             snapshot = { valid.snapshot with
               startup = { valid.snapshot.startup with
                 local_access = Service.Local_unavailable Local_restore_failed
               ; failure = Some Service.During_local_restore } } }
         | `Stale -> Some (make_valid ~scope_generation:0 ())
         | `Mismatched_user ->
           Some (update_scope valid (fun scope ->
             { scope with account = { scope.account with user_id = "other-user" } }))
         | `Mismatched_origin ->
           Some (update_scope valid (fun scope ->
             { scope with
               account =
                 { scope.account with
                   managed_sync_origin = Uri.of_string "https://other.invalid" } }))
       in
       let expected_manager = Option.value invalid ~default:valid in
       let support = Filename.temp_file "journal-resident-remount-" "" in
       Unix.unlink support; Unix.mkdir support 0o700;
       let rec remove path =
         if (Unix.lstat path).st_kind = Unix.S_DIR then (
           Array.iter (fun name -> remove (Filename.concat path name)) (Sys.readdir path);
           Unix.rmdir path)
         else Unix.unlink path
       in
       let config =
         Logseq_db_worker.Config.create
           ~application_support_directory:support
           ~target:(Managed_sync { base_url = origin })
           ~compatibility_profile:Logseq_65_33_or_newer
           ~response_budget_bytes:Worker_pure_data.maximum_response_bytes
           ~default_page_size:Worker_pure_data.default_page_size
         |> Result.get_ok
       in
       let startup = Journal_startup.encode config |> Result.get_ok |> Bytes.to_string in
       let publish context state =
         W.Request_context.emit context ~topic:Service.manager_topic
           (Service.Client_state_changed state)
       in
       let registration = Atomic.make None in
       let releases = Atomic.make 0 in
       let answered = Atomic.make 0 in
       let query_entered = Atomic.make false in
       let query_release = Atomic.make true in
       let hold_query = Atomic.make false in
       let service =
         W.Service.create ~push_topic_count:9
           ~concurrency:(Concurrent { max_in_flight = 16 })
           ~init:(fun context _ ->
             W.Session_context.emit context ~topic:Service.manager_topic
               (Service.Client_state_changed cold);
             Ok ())
           ~handle:(fun context () request ->
             match request with
             | Service.Client_command (Set_foreground false) ->
               Option.iter (publish context) invalid; Ok Service.Client_command_completed
             | Service.Client_command (Set_foreground true) ->
               ignore (Atomic.fetch_and_add foreground_true 1);
               Ok Service.Client_command_completed
             | Service.Client_command (Restore_local_account _) ->
               ignore (Atomic.fetch_and_add restores 1); publish context valid;
               Ok Service.Client_command_completed
             | Service.Register_coordination id ->
               Atomic.set registration (Some id);
               Ok (Service.Coordination_registered
                 (fixture_coordination expected_manager id))
             | Service.Release_coordination id ->
               ignore (Atomic.fetch_and_add releases 1);
               (match Atomic.get registration with
                | Some active when active = id -> Atomic.set registration None
                | _ -> ());
               Ok (Service.Coordination_released id)
             | Service.Coordination_query source ->
               let Read.Read_query (budget, query) = source.read in
               let module F = Read.For_worker in
               let answer : type a. a Read.query -> (a, Read.error) result =
                 fun query ->
                 match query with
                 | Read.Graph_info ->
                   Ok (F.graph_info ~graph_uuid:graph_id ~graph_name:"Fixture"
                         ~schema:{ major = 65; minor = 33 } ~admission_facts:[]
                         ~journal_title_format:None ~generation:"g"
                         ~projection_revision:"p"
                         ~limits:{ response_budget_bytes = Worker_pure_data.maximum_response_bytes
                                 ; outbox_max_records = 4096; outbox_max_bytes = 8388608
                                 ; change_max_items = 4096; change_max_bytes = 1048576
                                 ; dispatcher_capacity = 256; wire_batch_max_bytes = 262144 })
                 | Read.Timeline_read { query = timeline; _ } ->
                   Ok (Ok (fixture_timeline_packet budget timeline ~items:[] ~next:None))
                 | Read.Timeline_check receipts ->
                   Ok (fixture_timeline_check budget receipts)
                 | Read.Favorites _ ->
                   Ok (F.favorites ~favorites_page:None ~generation:"g"
                         ~projection_revision:"p" ~next:None ~items:[])
                 | Read.Assets _ ->
                   Ok (F.asset_listing ~generation:"g" ~projection_revision:"p"
                         ~items:[] ~next:None)
                 | _ -> Error (Read.Service_failed "Unused fixture query")
               in
               if Atomic.get hold_query
                  && Atomic.compare_and_set query_entered false true
               then
                 while not (Atomic.get query_release) do
                   Eio.Time.Mono.sleep (W.Request_context.clock context) 0.001
                 done;
               ignore (Atomic.fetch_and_add answered 1);
               Ok (Service.Coordination_queried
                     { registration = source.registration; owner = source.owner
                     ; request_id = source.request_id
                     ; answer = F.answer budget query (answer query) })
             | Service.Get_graph_state | Service.Get_graph_state_at _ ->
               Ok (Service.Graph_state
                 { generation = 1; graph_id = Some graph_id
                 ; phase = Logseq_db_worker.Graph_open; error = None })
             | _ -> Ok Service.Client_command_completed)
           ~shutdown:(fun () -> Atomic.set shutdown true) ()
       in
       let first = ref None and second = ref None and session_ref = ref None in
       let binding_requests = ref 0 in
       let make_hooks () =
         let hooks =
           Application.For_testing.app_with_service
             ~on_platform_request:(fun bytes ->
               if Bytes.length bytes >= 32 && Bytes.get_uint16_le bytes 6 = 20
               then incr binding_requests)
             service
         in
         ignore (hooks.init 2 2 startup); hooks
       in
       let pump_hooks (hooks : Journal_bridge.hooks) () = ignore (hooks.pump () : string) in
       let await pump predicate =
         let deadline = Unix.gettimeofday () +. 5. in
         let rec loop () =
           pump ();
           if predicate () then ()
           else if Unix.gettimeofday () >= deadline then
             Alcotest.failf "timeout: %s" label
           else (Domain.cpu_relax (); loop ())
         in
         loop ()
       in
       let lifetime () =
         match Session.manager (Option.get !session_ref) with
         | None -> Alcotest.fail "session has no manager snapshot"
         | Some state ->
           let snapshot = state.Service.snapshot in
           ( snapshot.selected_graph
           , snapshot.startup.account_generation, snapshot.startup.graph_generation
           , List.map (fun (scope : Service.asset_scope) ->
               scope.account.user_id, Uri.to_string scope.account.managed_sync_origin,
               scope.graph_generation) snapshot.resident_scopes )
       in
       Fun.protect
         ~finally:(fun () ->
           Atomic.set query_release true;
           Option.iter (fun (hooks : Journal_bridge.hooks) -> ignore (hooks.dispose () : string)) !second;
           Option.iter (fun (hooks : Journal_bridge.hooks) -> ignore (hooks.dispose () : string)) !first;
           Option.iter (fun session -> Session.release session Headless) !session_ref;
           remove support)
         (fun () ->
            let hooks = make_hooks () in first := Some hooks;
            await (pump_hooks hooks) (fun () -> !binding_requests >= 1);
            hooks.platform_response binding;
            await (pump_hooks hooks) (fun () -> Atomic.get restores = 1);
            let session = Session.acquire Headless service config |> Result.get_ok in
            session_ref := Some session;
            Alcotest.(check bool) (label ^ " headless owner") true
              (Session.has_headless_owner session);
            await (pump_hooks hooks) (fun () -> Session.manager session = Some valid);
            let before = lifetime () in
            ignore (hooks.dispose () : string); first := None;
            Alcotest.(check bool) "headless owner keeps session alive" true
              (not (Atomic.get shutdown));
            await (fun () -> Session.pump session)
              (fun () -> Session.manager session = Some expected_manager);
            Alcotest.(check int) "headless acquisition did not restore" 1
              (Atomic.get restores);
            binding_requests := 0;
            Atomic.set registration None;
            Atomic.set releases 0;
            Atomic.set answered 0;
            Atomic.set query_entered false;
            Atomic.set hold_query (scenario = `Matching);
            Atomic.set query_release (scenario <> `Matching);
            let remount = make_hooks () in second := Some remount;
            await (pump_hooks remount) (fun () -> !binding_requests >= 1);
            await (pump_hooks remount) (fun () -> Atomic.get foreground_true = 1);
            if scenario = `Matching then (
              await (pump_hooks remount) (fun () -> Option.is_some (Atomic.get registration));
              await (pump_hooks remount) (fun () -> Atomic.get query_entered));
            let active_registration = Atomic.get registration in
            remount.platform_response binding;
            remount.platform_event foreground_resumed;
            await (pump_hooks remount) (fun () ->
              Atomic.get foreground_true = 2
              && Atomic.get restores = expected_restores);
            Alcotest.(check int) (label ^ " Restore_local_account count")
              expected_restores (Atomic.get restores);
            if scenario = `Matching then (
              let answered_before = Atomic.get answered in
              Atomic.set query_release true;
              await (pump_hooks remount) (fun () ->
                Atomic.get answered > answered_before || Atomic.get releases > 0);
              Alcotest.(check int) "remount preserves live coordinator" 0 (Atomic.get releases);
              Alcotest.(check bool) "remount keeps the same coordinator registration" true
                (Atomic.get registration = active_registration);
              Alcotest.(check bool) "held read completes after binding" true
                (Atomic.get answered > answered_before);
              Alcotest.(check int) "remount preserves live read completion" 0 (Atomic.get releases);
              Alcotest.(check bool) "remount preserves selected graph, account, origin and lifetime"
                true (before = lifetime ()))
            else (
              Option.iter
                (fun _ ->
                   await (pump_hooks remount) (fun () ->
                     Atomic.get releases > 0 && Atomic.get registration = None);
                   Alcotest.(check bool) "invalid ownership tears down the coordinator" true
                     (Atomic.get registration = None))
                active_registration)))
    scenarios
;;

let capture_unlock_logs run =
  let path = Filename.temp_file "journal-unlock-ui-log-" "" in
  let saved = Unix.dup Unix.stderr in
  let output = Unix.openfile path [ Unix.O_WRONLY; Unix.O_TRUNC ] 0o600 in
  let previous = Sys.getenv_opt "JOURNAL_UNLOCK_DIAGNOSTICS" in
  Unix.putenv "JOURNAL_UNLOCK_DIAGNOSTICS" "1";
  Unix.dup2 output Unix.stderr;
  Fun.protect
    ~finally:(fun () ->
      flush stderr;
      Unix.dup2 saved Unix.stderr;
      Unix.close saved;
      Unix.close output;
      Unix.putenv "JOURNAL_UNLOCK_DIAGNOSTICS" (Option.value previous ~default:"");
      Sys.remove path)
    (fun () ->
       run ();
       flush stderr;
       In_channel.with_open_bin path In_channel.input_all)
;;

let run_unlock_application ?(worker_failure = false) ?(queue_full = false)
    ?(stopping = false) ?(check_diagnostics = false) ?(native_report = false)
    ?(native_report_unknown = false) ?malformed_platform () =
  let hooks, submissions, release, client = unlock_fixture ~worker_failure ~queue_full () in
  let props = Hashtbl.create 64 in
  let track_teardown = track_json_wire_teardown (Hashtbl.remove props) in
  let consume encoded =
    if encoded <> ""
    then
      let open Yojson.Safe.Util in
      Yojson.Safe.from_string encoded
      |> member "ops"
      |> to_list
      |> List.iter (fun op ->
        track_teardown op;
        let id = op |> member "id" in
        match op |> member "op" |> to_string with
        | "create-node" | "create-extension" -> Hashtbl.replace props (to_int id) []
        | "set-prop" | "set-extension-prop" ->
          let id = to_int id in
          let previous = Option.value (Hashtbl.find_opt props id) ~default:[] in
          let key = op |> member "property" |> to_string in
          Hashtbl.replace
            props
            id
            ((key, member "value" op) :: List.remove_assoc key previous)
        | _ -> ())
  in
  let find key value =
    Hashtbl.fold
      (fun id values found ->
         if List.assoc_opt key values = Some (`String value) then Some id else found)
      props
      None
  in
  let node name =
    match find "accessibility-identifier" name with
    | Some id -> id
    | None -> failwith ("Missing " ^ name)
  in
  let property id key = List.assoc_opt key (Hashtbl.find props id) in
  let dispatch event = consume (hooks.dispatch event) in
  let wait label predicate =
    let deadline = Unix.gettimeofday () +. 5. in
    while (not (predicate ())) && Unix.gettimeofday () < deadline do
      consume (hooks.pump ());
      Unix.sleepf 0.001
    done;
    Alcotest.(check bool) label true (predicate ())
  in
  let startup =
    Logseq_db_worker.Config.create
      ~application_support_directory:"/tmp/journal-unlock-synthetic"
      ~target:(Managed_sync { base_url = "https://example.invalid" })
      ~compatibility_profile:Logseq_65_33_or_newer
      ~response_budget_bytes:Worker_pure_data.maximum_response_bytes
      ~default_page_size:Worker_pure_data.default_page_size
    |> Result.get_ok
    |> Journal_startup.encode
    |> Result.get_ok
    |> Bytes.to_string
  in
  Fun.protect
    ~finally:(fun () ->
      Atomic.set release true;
      ignore (hooks.dispose ());
      Option.iter Logseq_db_worker_lui.Journal_worker_runtime.stop !client)
    (fun () ->
       consume (hooks.init 2 2 startup);
       wait "password page mounts" (fun () ->
         Option.is_some (find "accessibility-identifier" "e2ee-password-editor"));
       dispatch (Lui_protocol.Submit (node "e2ee-password-editor"));
       Alcotest.(check int)
         "empty Return sends nothing"
         0
         (List.length (Atomic.get submissions));
       dispatch (Lui_protocol.TextChanged (node "e2ee-password-editor", "   "));
       dispatch (Lui_protocol.Submit (node "e2ee-password-editor"));
       Alcotest.(check int)
         "blank Return sends nothing"
         0
         (List.length (Atomic.get submissions));
       if stopping then Option.iter Logseq_db_worker_lui.Journal_worker_runtime.stop !client;
       if queue_full then (
         let client = Option.get !client in
         let module W = Logseq_db_worker_lui.Journal_worker in
         let rec fill remaining =
           if remaining = 0 then failwith "Unlock queue did not saturate"
           else (
             match W.send client Service.Get_graph_state with
             | W.Accepted _ -> fill (remaining - 1)
             | Full -> ()
             | Not_ready | Stopping -> failwith "Unlock queue unexpectedly unavailable")
         in
         fill 2048);
       dispatch
         (Lui_protocol.TextChanged (node "e2ee-password-editor", " synthetic-only "));
       dispatch (Lui_protocol.Submit (node "e2ee-password-editor"));
       if worker_failure || queue_full || stopping then (
         wait "worker failure releases unlock pending" (fun () ->
           property (node "e2ee-password-editor") "enabled" = Some (`Bool true));
         Alcotest.(check int) "failure bypasses no crypto service" 0
           (List.length (Atomic.get submissions));
         if native_report then (
           let extension = Hashtbl.fold (fun id values found ->
             if List.mem_assoc "payload" values then Some id else found) props None |> Option.get in
           consume (hooks.extension_event extension "event"
             (if native_report_unknown then
                {|{"id":-1,"payload":"diagnostic.nativePropsDecode.SECRET /private/token"}|}
              else {|{"id":-1,"payload":"diagnostic.nativePropsDecode.keyNotFound"}|})));
         Option.iter (fun kind ->
           (if kind="response" then hooks.platform_response else hooks.platform_failure) "short";
           consume(hooks.pump())) malformed_platform;
         if check_diagnostics || native_report || Option.is_some malformed_platform then (
           dispatch (Lui_protocol.Press (node "journal-startup-diagnostics"));
           wait "current failure is retained in existing Diagnostics" (fun () ->
             Option.is_some (find "text" (match malformed_platform with
               | Some "response" -> "decodePlatformResponse"
               | Some _ -> "decodePlatformFailure"
               | None -> if native_report then "decodeNativeProps" else "submitE2eePassword")));
           if native_report then (
             let message = if native_report_unknown then
               "native.decodeNativeProps.unknown · The native operation could not finish. Retry the operation."
               else "native.decodeNativeProps.keyNotFound · A required native field is missing." in
             wait "native finite reason reaches the mounted ledger" (fun () -> Option.is_some(find "text" message));
             Alcotest.(check bool) "unrecognized native suffix is not displayed" true
               (Option.is_none(find "text" "diagnostic.nativePropsDecode.SECRET /private/token")));
           Alcotest.(check bool) "diagnostic excludes submitted password" true
             (Option.is_none (find "text" " synthetic-only "))))
       else (
       wait "Return reaches worker" (fun () -> List.length (Atomic.get submissions) = 1);
       Alcotest.(check string)
         "password bytes preserved"
         " synthetic-only "
         (List.hd (Atomic.get submissions));
       wait "pending stays on password page" (fun () ->
         Option.is_some (find "accessibility-identifier" "e2ee-password-editor")
         && property (node "e2ee-password-editor") "enabled" = Some (`Bool false));
       Alcotest.(check (option bool))
         "pending editor disabled"
         (Some false)
         (Option.map
            Yojson.Safe.Util.to_bool
            (property (node "e2ee-password-editor") "enabled"));
       dispatch (Lui_protocol.Submit (node "e2ee-password-editor"));
       Alcotest.(check int)
         "pending duplicate sends nothing"
         1
         (List.length (Atomic.get submissions));
       Atomic.set release true;
       wait "retry field reenabled" (fun () ->
         property (node "e2ee-password-editor") "enabled" = Some (`Bool true));
       dispatch (Lui_protocol.Press (node "e2ee-password-cancel"));
       wait "cancel returns to picker" (fun () ->
         Option.is_none (find "accessibility-identifier" "e2ee-password-editor"));
       let graph = find "text" "Private Journal" |> Option.get in
       dispatch (Lui_protocol.Press graph);
       ()))
;;

let test_unlock_application () =
  let logs = capture_unlock_logs (fun () -> run_unlock_application ()) in
  let has value =
    let n = String.length value in
    let rec loop i =
      i + n <= String.length logs
      && (String.sub logs i n = value || loop (i + 1))
    in
    loop 0
  in
  List.iter (fun value -> Alcotest.(check bool) value true (has value))
    [ "source=ui"; "phase=submit"; "pending=true"; "phase=queue result=accepted"
    ; "pending=false"; "failure=e2ee" ];
  List.iter (fun value -> Alcotest.(check bool) "sensitive UI value excluded" false (has value))
    [ "synthetic-only"; "Private Journal"; "Check your encryption password" ]
;;

let test_unlock_attached_mirror ~graph_first () =
  let attachment_stage = Atomic.make 0 and finish_attachment = Atomic.make false in
  let acknowledgements = Atomic.make [] in
  let hooks, submissions, release, client =
    unlock_fixture ~attach_mirror:true ~graph_first ~attachment_stage ~finish_attachment
      ~on_timeline_presented:(fun scope ->
        Atomic.set acknowledgements (scope :: Atomic.get acknowledgements)) ()
  in
  let props = Hashtbl.create 64 and parents = Hashtbl.create 64 in
  let track = track_json_wire_teardown ~parents (Hashtbl.remove props) in
  let consume encoded =
    if encoded <> "" then (
      let open Yojson.Safe.Util in
      Yojson.Safe.from_string encoded |> member "ops" |> to_list |> List.iter (fun op ->
        track op;
        match op |> member "op" |> to_string with
        | "create-node" -> Hashtbl.replace props (op |> member "id" |> to_int) []
        | "create-extension" -> Hashtbl.replace props (op |> member "id" |> to_int)
            ["_extension", member "identifier" op]
        | "set-prop" | "set-extension-prop" ->
          let id = op |> member "id" |> to_int in
          let key = op |> member "property" |> to_string in
          let previous = Option.value (Hashtbl.find_opt props id) ~default:[] in
          Hashtbl.replace props id ((key, member "value" op) :: List.remove_assoc key previous)
        | _ -> ()))
  in
  let find key value = Hashtbl.fold (fun id values found ->
    if List.assoc_opt key values = Some (`String value) then Some id else found) props None in
  let editor () = find "accessibility-identifier" "e2ee-password-editor" in
  let property id key = List.assoc_opt key (Hashtbl.find props id) in
  let dispatch event = consume (hooks.dispatch event) in
  let wait label predicate =
    let deadline = Unix.gettimeofday () +. 5. in
    while not (predicate ()) && Unix.gettimeofday () < deadline do
      consume (hooks.pump ()); Unix.sleepf 0.001
    done;
    Alcotest.(check bool) label true (predicate ())
  in
  let startup = Logseq_db_worker.Config.create
      ~application_support_directory:"/tmp/journal-attached-unlock-synthetic"
      ~target:(Managed_sync {base_url="https://example.invalid"})
      ~compatibility_profile:Logseq_65_33_or_newer
      ~response_budget_bytes:Worker_pure_data.maximum_response_bytes
      ~default_page_size:Worker_pure_data.default_page_size
      |> Result.get_ok |> Journal_startup.encode |> Result.get_ok |> Bytes.to_string in
  Fun.protect ~finally:(fun () ->
    Atomic.set release true; Atomic.set finish_attachment true;
    ignore (hooks.dispose ());
    Option.iter Logseq_db_worker_lui.Journal_worker_runtime.stop !client) (fun () ->
    consume (hooks.init 2 2 startup);
    wait "existing mirror asks for password" (fun () -> Option.is_some (editor ()));
    dispatch (Lui_protocol.TextChanged (Option.get (editor ()), "synthetic-only"));
    dispatch (Lui_protocol.Submit (Option.get (editor ())));
    wait "submission reaches worker" (fun () -> Atomic.get submissions <> []);
    wait "local availability alone keeps submission pending" (fun () ->
      Option.fold ~none:false ~some:(fun id -> property id "enabled" = Some (`Bool false)) (editor ()));
    Atomic.set release true;
    wait "first attachment notification" (fun () -> Atomic.get attachment_stage = 1);
    if not graph_first then
      wait "attached manager releases password before graph notification" (fun () -> Option.is_none (editor ()));
    Alcotest.(check int) "attachment cannot acknowledge a hidden Timeline" 0
      (List.length (Atomic.get acknowledgements));
    Atomic.set finish_attachment true;
    wait "attached mirror exits password page" (fun () -> Option.is_none (editor ()));
    wait "Timeline mounts before Ready acknowledgement" (fun () -> Option.is_some (find "_extension" "journal-list"));
    let rec appear id =
      let parent = Hashtbl.find_opt parents id in
      if property id "appear-enabled" = Some (`Bool true) then dispatch (Lui_protocol.Appear id);
      Option.iter appear parent
    in
    appear (Option.get (find "_extension" "journal-list"));
    wait "Timeline retains first appearance acknowledgement" (fun () -> Atomic.get acknowledgements <> []);
    let scope : Service.timeline_scope = List.hd (Atomic.get acknowledgements) in
    Alcotest.(check int) "acknowledgement uses current account" 1 scope.startup.account_generation;
    Alcotest.(check int) "acknowledgement uses current graph generation" 1 scope.graph_generation;
    Alcotest.(check string) "acknowledgement uses selected graph"
      "00000000-0000-0000-0000-000000000901"
      (Logseq_db_types.Graph_types.Uuid.to_string scope.graph_id))
;;

let test_application_token_control ~saturated ~failure () =
  let module W = Logseq_db_worker_lui.Journal_worker in
  let module R = Logseq_db_worker_lui.Journal_worker_runtime in
  let module S = Logseq_db_worker_lui.Logseq_db_worker_lui_service in
  let module SyncR = Logseq_sync_effect_runner.Effect_runner in
  let support = Filename.temp_file "journal-token-control-" "" in
  Sys.remove support;
  Unix.mkdir support 0o700;
  let rec remove path =
    if Sys.is_directory path
    then (
      Array.iter (fun name -> remove (Filename.concat path name)) (Sys.readdir path);
      Unix.rmdir path)
    else Sys.remove path
  in
  let wait label f =
    let deadline = Unix.gettimeofday () +. 2. in
    while (not (f ())) && Unix.gettimeofday () < deadline do
      Unix.sleepf 0.002
    done;
    Alcotest.(check bool) label true (f ())
  in
  let crypto =
    SyncR.crypto
      ~encrypt_aes_gcm:(fun ~key:_ ~plaintext:_ -> Error "disabled")
      ~decrypt_aes_gcm:(fun ~key:_ ~iv:_ ~ciphertext:_ -> Error "disabled")
    |> Result.get_ok
  in
  let secrets =
    SyncR.secrets
      ~unlock_private_key:
        (fun
          ~managed_sync_origin:_ ~user_id:_ ~password:_ ~private_key_package:_ ->
        Error "disabled")
      ~unlock_graph_key:(fun ~managed_sync_origin:_ ~user_id:_ ~encrypted_graph_key:_ ->
        Error "disabled")
      ~load_wrapped_graph_key:(fun ~managed_sync_origin:_ ~user_id:_ ~graph_id:_ ->
        Error (SyncR.Wrapped_graph_key_unavailable "disabled"))
      ~verify_and_save_wrapped_graph_key:
        (fun
          ~managed_sync_origin:_ ~user_id:_ ~graph_id:_ ~encrypted_graph_key:_ ->
        Error "disabled")
      ~delete_account_secrets:(fun ~managed_sync_origin:_ ~user_id:_ -> Ok ())
    |> Result.get_ok
  in
  let overlay =
    Logseq_overlay_db.Database.dependencies
      ~epoch_ms:(fun () -> 1700000000000L)
      ~monotonic_ns:Mtime_clock.elapsed_ns
      ~limits:
        Logseq_overlay_db.Types.
          { response_budget_bytes = Worker_pure_data.maximum_response_bytes
          ; outbox_max_records = 4096
          ; outbox_max_bytes = 8388608
          ; change_max_items = Worker_pure_data.maximum_changed_uuids
          ; change_max_bytes = Worker_pure_data.maximum_push_bytes
          ; dispatcher_capacity = 256
          ; wire_batch_max_bytes = Worker_pure_data.maximum_response_bytes
          }
    |> Result.get_ok
  in
  let deps =
    S.dependencies
      ~overlay
      ~secrets
      ~crypto
      ~tls_authenticator:(SyncR.system_tls_authenticator () |> Result.get_ok)
  in
  let config =
    Logseq_db_worker.Config.create
      ~application_support_directory:support
      ~target:(Managed_sync { base_url = "https://invalid.example" })
      ~compatibility_profile:Logseq_65_33_or_newer
      ~response_budget_bytes:Worker_pure_data.maximum_response_bytes
      ~default_page_size:Worker_pure_data.default_page_size
    |> Result.get_ok
  in
  let client_ref = ref None in
  let hooks =
    Application.For_testing.app_with_service
      ~on_client:(fun c -> client_ref := Some c)
      (S.create ~dependencies:deps)
  in
  Fun.protect
    ~finally:(fun () ->
      ignore (hooks.dispose ());
      Option.iter R.stop !client_ref;
      remove support)
    (fun () ->
       let patch =
         hooks.init 1 2 (Journal_startup.encode config |> Result.get_ok |> Bytes.to_string)
       in
       Alcotest.(check bool)
         "real app has a root"
         true
         (patch <> "" && hooks.root_node () <> 0);
       let client = Option.get !client_ref in
       let challenge = ref None
       and manager = ref None
       and token_error = ref None in
       W.on_event client (function
         | W.Push { payload = S.Need_id_token value; _ } -> challenge := Some value
         | W.Push { payload = S.Client_state_changed state; _ } ->
           token_error := state.snapshot.last_error; manager := Some state.snapshot.startup
         | _ -> ());
       let send request =
         match W.send client request with
         | W.Accepted _ -> ()
         | _ -> Alcotest.fail "request not accepted"
       in
       send
         (S.Client_command (Restore_local_account { user_id = "synthetic-probe-user" }));
       wait "local account scope admitted" (fun () ->
         ignore (hooks.pump ());
         Option.fold ~none:false ~some:(fun (startup : S.startup_facts) -> startup.account_generation > 0) !manager);
       let startup = Option.get !manager in
       send (S.Client_command (Request_sign_in
         {account_generation=startup.account_generation; presentation_generation=startup.presentation_generation}));
       wait "explicit online permission admitted" (fun () ->
         ignore (hooks.pump ());
         Option.fold ~none:false ~some:(fun (startup : S.startup_facts) -> startup.network_phase = S.Online_by_user) !manager);
       send
         (S.Client_command
            (Reconcile_authenticated_user { user_id = Some "synthetic-probe-user" }));
       wait "real token challenge" (fun () ->
         ignore (hooks.pump ());
         Option.is_some !challenge);
       let request = Option.get !challenge in
       let packet = Journal_platform.id_token_request request |> Bytes.to_string in
       if saturated
       then (
         for _ = 1 to worker_data_capacity do
           send S.Get_graph_state
         done;
         wait "undrained data responses reach capacity" (fun () ->
           W.For_testing.pending_output_count client = worker_data_capacity);
         Alcotest.(check bool)
           "ordinary lane is Full"
           true
           (W.send client S.Get_graph_state = W.Full));
       if failure
       then hooks.platform_failure packet
       else (
         let json =
           Yojson.Safe.to_string
             (`Assoc
                 [ "challengeId", `String (S.token_request_id request)
                 ; "token", `String "synthetic-invalid-token"
                 ])
         in
         let response = Bytes.make (32 + String.length json) '\000' in
         Bytes.blit_string "LJP2" 0 response 0 4;
         Bytes.set_uint16_le response 4 2;
         Bytes.set_uint16_le response 6 9;
         Bytes.set_int32_le response 24 (Int32.of_int (String.length json));
         Bytes.blit_string json 0 response 32 (String.length json);
         Alcotest.(check bool)
           "valid host envelope"
           true
           (Journal_platform.decode_id_token_response
              ~challenge_id:(S.token_request_id request)
              response
            = Ok "synthetic-invalid-token");
         hooks.platform_response (Bytes.to_string response));
       wait "token answer reaches cache without an explicit resend" (fun () ->
         ignore (hooks.pump ());
         Option.is_some !token_error);
       Alcotest.(check (option string))
         "real token wait resolved"
         (Some
            (if failure
             then "ID token is unavailable."
             else "ID token response is invalid."))
         !token_error)
;;

let test_picker_presence_native_patch_lifecycle () =
  let module M = Journal_manager_view in
  let ids=List.init 4 (fun n->Printf.sprintf "96000000-0000-4000-8000-%012d" (n+1)) in
  let uuid id=Logseq_db_types.Graph_types.Uuid.of_string id |> Result.get_ok in
  let live : M.picker_live={residents=List.filteri(fun n _->n<3)ids;replacement=None;status=M.Idle;
    authenticated=true;checking=false;deleting=None;presence=(fun _->None)} in
  let graphs=List.map(fun id->({graph_id=uuid id;name="Synthetic graph " ^ id;
    schema={major=65;minor=33;exact=true};encrypted=false}:Service.graph))ids |> List.to_seq |> Rrbvec.of_seq in
  let snapshot=M.{graphs;selected_graph=Some(uuid(List.hd ids));live} in
  let nodes=Hashtbl.create 256 and parents=Hashtbl.create 256 in
  let teardown=track_json_wire_teardown ~parents (Hashtbl.remove nodes) in
  let backend : Lui_protocol.backend={backend_profile=Lui_native_bridge.profile 2 2;
    apply_batch=(fun batch->
      let open Yojson.Safe.Util in
      Lui_wire.encode_batch batch |> Yojson.Safe.from_string |> member "ops" |> to_list
      |> List.iter(fun op->
        let kind=member "op" op |> to_string in
        let require field=let id=member field op |> to_int in
          if not(Hashtbl.mem nodes id) then failwith(Printf.sprintf "native picker %s references missing %s %d" kind field id) in
        (match kind with
         | "create-node" | "create-extension" -> Hashtbl.replace nodes (member "id" op |> to_int) ()
         | "insert-child" | "move-child" | "remove-child" -> require "parent";require "child"
         | "set-prop" | "set-extension-prop" | "detach-subtree" | "drop-node" | "drop-extension" -> require "id"
         | _->());
        teardown op);true)} in
  let app=Lui_app.create_with_extensions backend Journal_lui_native.registry live (fun _ next->next)
    (fun _ signal _->Journal_view.mount(Journal_view.View.Body.Private.to_widget
      (M.view ~picker_signal:signal (M.Picker snapshot) ~on_action:ignore))) in
  Fun.protect ~finally:(fun()->ignore(Lui_app.dispose app)) (fun()->
    ignore(Lui_app.start app);ignore(Lui_app.flush app);
    List.iter(fun presence->
      ignore(Lui_app.send app {live with presence=(fun _->presence)});
      ignore(Lui_app.flush app))
      [Some(Ok Service.Downloaded);Some(Ok Service.Not_downloaded);Some(Error "Synthetic presence error");
       Some(Ok Service.Downloaded);None;Some(Ok Service.Not_downloaded);Some(Ok Service.Downloaded)])
;;

let test_account_pure_lifecycle_latest_after_actual_retirement () =
  let module A = Application.Account_pure_lifecycle in
  let module T = A.Test in
  let ticket =
    Journal_startup.Presentation.(initial () |> Result.get_ok |> account_ticket)
  in
  let verified user_id : A.verification = { ticket; user_id } in
  let step state input =
    Alcotest.(check bool) "admissible event" true (T.precond state input);
    let transition = T.step state input in
    Alcotest.(check bool) (T.show_input_event input) true (T.postcond state input transition);
    transition.next, transition.effects
  in
  let verify state ~needs_retirement user_id =
    step state (A.Verified { verification = verified user_id; needs_retirement })
  in
  let initial = Result.get_ok (T.initial ()) in
  let waiting, effects = verify initial ~needs_retirement:true (Some "B") in
  Alcotest.(check bool) "new account revokes old authority before joining" true
    (List.exists (function A.Revoke _ -> true | _ -> false) effects);
  Alcotest.(check bool) "old resource owner must retire" true (List.mem A.Retire_previous effects);
  Alcotest.(check bool) "new authority not installed before real retirement" false
    (List.exists (function A.Install _ -> true | _ -> false) effects);
  let latest, effects = verify waiting ~needs_retirement:true (Some "C") in
  Alcotest.(check bool) "later verification does not repeat in-flight retirement" false
    (List.mem A.Retire_previous effects);
  let settled, effects = step latest A.Previous_retired in
  let claim =
    match effects with
    | [ A.Install claim ] -> claim
    | _ -> Alcotest.fail "latest claim missing"
  in
  Alcotest.(check bool) "only latest verified account installs after actual retirement" true
    (A.verification claim = verified (Some "C") && A.current settled claim && not (A.waiting settled));
  let revoked, _ = verify settled ~needs_retirement:false None in
  Alcotest.(check bool) "queued old install cannot undo a newer None" false (A.current revoked claim);
  let changed, _ = verify settled ~needs_retirement:false (Some "D") in
  Alcotest.(check bool) "queued old install cannot undo a newer identity" false (A.current changed claim);
  let repeated, _ = verify changed ~needs_retirement:false (Some "C") in
  Alcotest.(check bool) "same identity and ticket require a fresh claim" false (A.current repeated claim);
  let stopping, _ = step settled A.Stop in
  Alcotest.(check bool) "termination revokes queued install" false (A.current stopping claim);
  let stopping_with_retirement, _ = step latest A.Stop in
  let stopped, pending = step stopping_with_retirement A.Previous_retired in
  Alcotest.(check bool) "retirement during termination cannot emit an install" true
    (pending = [] && not (A.waiting stopped));
  let revoked, effects = verify waiting ~needs_retirement:true None in
  Alcotest.(check bool) "None revokes immediately during cleanup" true
    (List.exists (function A.Revoke _ -> true | _ -> false) effects);
  let _, effects = step revoked A.Previous_retired in
  Alcotest.(check int) "late cleanup cannot resurrect prior pending account" 0 (List.length effects)
;;

let test_account_pure_lifecycle_properties () =
  let module A = Application.Account_pure_lifecycle in
  let module T = A.Test in
  let initial = Result.get_ok (T.initial ()) in
  let ticket =
    Journal_startup.Presentation.(initial () |> Result.get_ok |> account_ticket)
  in
  let verify needs_retirement user_id : A.input_event =
    Verified { verification = { ticket; user_id }; needs_retirement }
  in
  let prefix =
    [ verify true (Some "B"); verify false (Some "A"); A.Previous_retired
    ; verify true None; A.Previous_retired; A.Stop; A.Previous_retired
    ; A.Resume; verify true (Some "B"); A.Previous_retired; A.Invalidate; A.Previous_retired
    ]
  in
  let advance state input = (T.step state input).next in
  let generate random =
    let rec tail state remaining inputs =
      if remaining = 0 then List.rev inputs
      else
        let input = QCheck.Gen.generate1 ~rand:random (T.arb_input_event state).gen in
        tail (advance state input) (remaining - 1) (input :: inputs)
    in
    tail (List.fold_left advance initial prefix) 80 (List.rev prefix)
  in
  let admissible inputs =
    let rec loop state = function
      | [] -> true
      | input :: rest -> T.precond state input && loop (advance state input) rest
    in
    loop initial inputs
  in
  let run inputs =
    let state = ref initial and latest = ref None and stopping = ref false and queued = ref [] in
    List.iter
      (fun input ->
        let before = !state in
        let immutable = List.map (fun claim -> claim, A.current before claim) !queued in
        let transition = T.step before input in
        Alcotest.(check bool) "generated event is admissible" true (T.precond before input);
        Alcotest.(check bool) (T.show_input_event input) true (T.postcond before input transition);
        (match input with
         | A.Verified { verification; _ } ->
           if not !stopping || verification.user_id = None then latest := Some verification;
           if verification.user_id = None then
             Alcotest.(check bool) "None revokes immediately" true
               (List.exists (function A.Revoke _ -> true | _ -> false) transition.effects)
         | A.Previous_retired -> ()
         | A.Stop -> stopping := true; latest := None
         | A.Resume -> stopping := false; latest := None
         | A.Invalidate -> latest := None);
        state := transition.next;
        List.iter
          (function A.Install claim -> queued := claim :: !queued | _ -> ())
          transition.effects;
        List.iter
          (fun (claim, was_current) ->
            Alcotest.(check bool) "old pure account state remains immutable"
              was_current (A.current before claim))
          immutable;
        List.iter
          (fun claim ->
            if A.current !state claim then (
              Alcotest.(check bool) "delayed install belongs to latest native verification" true
                (!latest = Some (A.verification claim));
              Alcotest.(check bool) "delayed install cannot reopen a stopping application"
                false !stopping))
          !queued)
      inputs;
    true
  in
  let arbitrary =
    QCheck.make ~print:(QCheck.Print.list T.show_input_event)
      ~shrink:(QCheck.Shrink.filter admissible QCheck.Shrink.list_spine)
      generate
  in
  QCheck.Test.check_exn ~rand:(Random.State.make [| 0x41555448 |])
    (QCheck.Test.make ~count:100 ~name:"account revocation and retirement" arbitrary run)
;;

let test_graph_picker_controls ?(hold_graph_refresh=false) scenario () =
  let restored_catalog = scenario = `Restored_catalog_refresh in
  let lose_host_reply=List.mem scenario [`Sign_out_unknown;`Terminate_unknown] in
  let scenario=match scenario with `Sign_out_unknown->`Sign_out|`Terminate_unknown->`Terminate|other->other in
  let host_readbacks=Atomic.make 0 in
  let reordered=scenario=`Reordered_open || scenario=`Reordered_full in
  let automatic_auth=List.mem scenario [`Automatic_auth;`Automatic_direct;`Automatic_stop] in
  let during_delete=List.mem scenario [`During_delete;`Terminate_during_delete] in
  let retry_close=List.mem scenario [`Remove_retry;`Remove_retry_reopen;`Remove_retry_generation;`Remove_retry_sign_out;`Remove_retry_terminate;`Remove_retry_registration_failure] in
  let held_close=retry_close || List.mem scenario[`Remove_reopen;`Remove_select;`Remove_cancel;`Remove_failure;`Remove_sign_out] in
  let resident_scenario=retry_close || List.mem scenario [`Shutdown_aba;`Restart_resident;`Restart_clear;`Restart_generation;`Remove_queued_sign_out] || List.mem scenario [`Current;`Remove;`Remove_current;`Remove_reopen;`Remove_select;`Remove_cancel;`Remove_failure;`Remove_sign_out;`Replace;`Sign_out;`Terminate;`Automatic_auth;`Automatic_direct;`Automatic_stop] in
  let draft_ownership=List.mem scenario [`Shutdown_aba;`Shutdown_single;`Restart_resident;`Restart_unresident;`Restart_clear;`Restart_generation] in
  let restart_background=List.mem scenario [`Restart_resident;`Restart_generation] in
  let seed_both=List.mem scenario [`Restart_resident;`Restart_unresident;`Restart_clear;`Restart_generation] in
  let single_resident=List.mem scenario [`Shutdown_single;`Restart_unresident] in
  let support_directory=if draft_ownership then (
    let path=Filename.temp_file "journal-draft-ownership-" "" in
    Unix.unlink path;Unix.mkdir path 0o700;path)
    else "/tmp/journal-graph-picker-synthetic" in
  let module W = Logseq_db_worker_lui.Journal_worker in
  let uuid n = Logseq_db_types.Graph_types.Uuid.of_string
      (Printf.sprintf "94000000-0000-4000-8000-%012d" n) |> Result.get_ok in
  let first = uuid 1 and second = uuid 2 in
  let first_draft_text="Recovered draft A for restart" in
  let second_draft_text="Recovered draft B for restart" in
  let typed_second_text="Typed draft B before shutdown" in
  let long_name = "Synthetic very long graph name — 工作笔记 and attachments across multiple lines" in
  let graph graph_id name : Service.graph =
    { graph_id; name; schema = { major = 65; minor = 33; exact = true }; encrypted = false } in
  let resident_scope graph_id graph_generation : Service.asset_scope =
    {account={managed_sync_origin=Uri.of_string "https://example.invalid";user_id="synthetic";
      account_generation=1;presentation_generation=1;lifecycle_generation=0L};graph_id;graph_generation} in
  let manager : Service.state =
    { snapshot =
        { sync_phase = Current;
          resident_graphs=(if reordered || single_resident then [first] else if resident_scenario then [first;second;uuid 3] else if scenario=`Retry_local || scenario=`Retry_graph_phase then [first;second] else []);
          resident_scopes=(if reordered || single_resident then [resident_scope first 1] else if resident_scenario then [resident_scope first 1;resident_scope second 2;resident_scope (uuid 3) 3] else if scenario=`Retry_local || scenario=`Retry_graph_phase then [resident_scope first 1;resident_scope second 2] else []);
          catalog = [graph first "Current synthetic graph"; graph second long_name]
            @ (if resident_scenario then [graph (uuid 3) "Third synthetic graph";graph (uuid 4) "Fourth synthetic graph"] else [])
        ; selected_graph = (if restored_catalog then None else Some first); applied_server_t = Some (server_cursor_of_int 0)
        ; unlock = Logseq_sync_pure_reducer.Core.Unlock_inactive
        ; timeline_presentation_pending = false
        ; startup = { authenticated = scenario <> `Offline && not restored_catalog; local_access=(if scenario=`Retry_local then Service.Local_unavailable Local_restore_failed else Service.Local_available); network_phase=(if scenario = `Offline || restored_catalog then Service.Local_only else Service.Online_by_user); catalog_loading = false; awaiting_selection = restored_catalog
          ; restoring_local = false; bootstrapping = false; awaiting_e2ee_password = false
          ; failure = (if scenario=`Retry_local then Some Service.During_local_restore else None); account_generation = 1; graph_generation = 1; presentation_generation = 1 }
        ; last_error_attention = None; last_error = None; local_deletion = None }
    ; diagnostics = { groups = [] } } in
  let manager=fixture_with_scope manager in
  let picker_baseline ?(version=1L) (value:Service.state) registration=
    fixture_coordination ~version ?account:(if value.snapshot.startup.authenticated then Some(resident_scope first 1).account else None) value registration in
  let coordination_registration=Atomic.make None and coordination_version=Atomic.make 1 in
  let current = Atomic.make manager and commands = Atomic.make [] in
  let module H=Host_handoff_fixture in
  let handoffs=ref (Result.get_ok (H.initial (uuid 90000))) in
  let host_prepared=Atomic.make 0 and host_applied=Atomic.make 0 in
  let prepare_held=Atomic.make false and release_prepare=Atomic.make false in
  let prepare_failed=Atomic.make false and registration_count=Atomic.make 0 in
  let rebind_held=Atomic.make false and release_rebind=Atomic.make false in
  let prepare_attempts=Atomic.make [] in
  let registration_deliveries=ref 0 in
  let legacy_deletions=Atomic.make 0 in
  let failed_registration=Atomic.make None in
  let termination_ready=ref 0 and native_sign_outs=ref 0 in
  let online_requests = ref 0 in
  let auth_classified=ref [] and unregister_entered=Atomic.make false and unregister_allowed=Atomic.make true in
  let inspections = Atomic.make 0 and deletions = Atomic.make [] in
  let restored_inspected_graphs = Atomic.make [] in
  let finish_deletion = Atomic.make false in
  let deletion_terminal = ref false in
  let release_automatic_inspection = Atomic.make false in
  let automatic_inspection_returned = Atomic.make false in
  let inspection_terminals = ref 0 in
  let graph_read_started = Atomic.make false and graph_read_finished = Atomic.make false in
  let release_graph_read = Atomic.make false and graph_read_cancellations = ref 0 in
  let graph_read_cancelling = Atomic.make false and release_graph_terminal = Atomic.make false in
  let graph_read_worker = Atomic.make None in
  let graph_opens = Atomic.make 0 in
  let early_graph_observed=Atomic.make false in
  let background_emit=Atomic.make false in
  let refresh_full=Atomic.make false and release_refresh=Atomic.make false in
  let root_renders = ref 0 in
  let client = ref None in
  let service = W.Service.create ~push_topic_count:9
      ~control_topic_count:1
      ~classify_control:(function Service.Client_command(Reconcile_authenticated_user{user_id})when automatic_auth->
        auth_classified:=user_id::!auth_classified;
        Some(W.Latest{topic=0;key=Option.value user_id ~default:"<none>";invalidates=None})|_->None)
      ~handle_control:(fun () _->())
      ~concurrency:(if scenario = `Close || scenario = `Late_presence || scenario = `Late_graph_cancel
                    || automatic_auth || held_close || hold_graph_refresh then Concurrent { max_in_flight = 2 } else Serial)
      ~init:(fun context _ ->
        W.Session_context.emit context ~topic:Service.manager_topic (Service.Client_state_changed manager);
        Ok ())
      ~handle:(fixture_observations (fun context () request ->
        let publish value =
          let value=fixture_with_scope value in
          Atomic.set current value;
          Atomic.incr coordination_version;
          Option.iter(fun registration->W.Request_context.emit context
            ~topic:(Journal_worker_ids.Worker.Push_topic.of_int 7)
            (Service.Coordination_updates[Coordination_snapshot(picker_baseline
              ~version:(Int64.of_int(Atomic.get coordination_version)) value registration)]))
            (Atomic.get coordination_registration);
          W.Request_context.emit context ~topic:Service.manager_topic (Service.Client_state_changed value) in
        let delete_copy (request:Service.local_copy_request)=
          Atomic.set deletions (request::Atomic.get deletions);
          if during_delete then (
            let previous=Atomic.get current in
            publish{previous with snapshot={previous.snapshot with local_deletion=Some Deletion_in_progress}};
            while not(Atomic.get finish_deletion)do Unix.sleepf 0.001 done;
            let previous=Atomic.get current in
            publish{previous with snapshot={previous.snapshot with local_deletion=None}});
          if scenario=`Failure_select || (scenario=`Failure_retry && List.length(Atomic.get deletions)=1)
          then (Atomic.set failed_registration(Atomic.get coordination_registration);
            Error "Synthetic delete failed. Try again.") else Ok() in
        let query_owner=match request with
          | Service.Coordination_query{owner;_}->Some owner
          | _->None in
        match request with
        | Coordination_prepare_host_change plan ->
          Atomic.set prepare_attempts(plan.id::Atomic.get prepare_attempts);
          if held_close then (
            Atomic.set prepare_held true;
            while not(Atomic.get release_prepare)do Eio.Fiber.yield()done);
          if (scenario=`Remove_failure || retry_close) && not(Atomic.exchange prepare_failed true)then
            Error "Synthetic close preparation failed"
          else let baseline=picker_baseline ~version:(Int64.of_int(Atomic.get coordination_version))
            (Atomic.get current) plan.registration in
          let scopes=Rrbvec.of_list(List.map fst baseline.baseline.state.sync.residents) in
          let facts:H.facts={authenticated=baseline.baseline.state.sync.account<>None;
            version=baseline.baseline.version;registration=Atomic.get coordination_registration;
            account=baseline.baseline.state.sync.account;scopes;
            catalog=Rrbvec.of_list(List.map(fun(g:Service.graph)->g.graph_id)(Atomic.get current).snapshot.catalog)} in
          let request:H.request={version=plan.version;id=plan.id;registration=plan.registration;
            owner=plan.owner;change=plan.change;expected=plan.expected;
            captured=H.capture ~owner:plan.owner ~change:plan.change scopes} in
          (match H.dispatch handoffs (H.Prepare_requested (facts,request)) with [H.Admission (H.Start attempt)]->
            let copy_generation=match plan.change with H.Remove_graph _->
              Some(Logseq_overlay_db.Types.Mirror_generation.of_string "mirror-generation:v1:ui-fixture-only" |> Result.get_ok)
              |_->None in
            (match H.dispatch handoffs (H.Preparation_finished (facts,attempt,copy_generation)) with
             |[H.Settlement (Ok receipt)]->
              Atomic.incr host_prepared;Ok(Service.Coordination_host_prepared receipt)
             |_->Error "Fixture host settlement refused")
           |_->Error "Fixture host plan refused")
        | Coordination_confirm_host_change receipt ->
          Atomic.incr host_readbacks;
          H.consumed !handoffs receipt |> Result.map_error(fun _->"Unknown original picker fixture receipt")
            |> Result.map(fun consumed->Service.Coordination_host_confirmed(receipt,consumed))
        | Coordination_apply_host_change receipt ->
          let request=H.receipt_request receipt in
          let baseline=picker_baseline ~version:(Int64.of_int(Atomic.get coordination_version))
            (Atomic.get current) request.registration in
          let facts:H.facts={authenticated=true;version=baseline.baseline.version;
            registration=Atomic.get coordination_registration;account=baseline.baseline.state.sync.account;
            scopes=Rrbvec.of_list(List.map fst baseline.baseline.state.sync.residents);
            catalog=Rrbvec.of_list(List.map(fun(g:Service.graph)->g.graph_id)(Atomic.get current).snapshot.catalog)} in
          (match H.dispatch handoffs (H.Consume_requested (facts,receipt)) with
           |[H.Consumption (Ok (H.Close_graph graph_id))]->
            let previous=Atomic.get current in
            let resident_graphs=List.filter((<>)graph_id)previous.snapshot.resident_graphs in
            let resident_scopes=List.filter(fun(scope:Service.asset_scope)->scope.graph_id<>graph_id)previous.snapshot.resident_scopes in
            let selected_graph=if previous.snapshot.selected_graph=Some graph_id then List.nth_opt resident_graphs 0
              else previous.snapshot.selected_graph in
            let graph_generation=Option.fold ~none:previous.snapshot.startup.graph_generation
              ~some:(fun graph->match List.find_opt(fun(scope:Service.asset_scope)->scope.graph_id=graph)resident_scopes with
                |Some scope->scope.graph_generation|None->previous.snapshot.startup.graph_generation)selected_graph in
            publish{previous with snapshot={previous.snapshot with resident_graphs;resident_scopes;selected_graph;
              startup={previous.snapshot.startup with graph_generation;awaiting_selection=selected_graph=None}}};
            ignore (H.dispatch handoffs (H.Action_completed receipt) : H.output_instruction list);
            Atomic.incr host_applied;
            Ok(Service.Coordination_host_applied request.id)
           |[H.Consumption (Ok (H.Remove_graph(graph_id,_)))]->
             let result=delete_copy{graph_id;account_generation=request.owner.account_generation} in
             ignore (H.dispatch handoffs (H.Action_completed receipt) : H.output_instruction list);
             Atomic.incr host_applied;
             Result.map(fun()->Service.Coordination_host_applied request.id)result
           |[H.Consumption (Ok (H.Replace_account|H.Stop_connection))]->
             let previous=Atomic.get current in
             publish{previous with snapshot={previous.snapshot with selected_graph=None;
               resident_graphs=[];resident_scopes=[];
               startup={previous.snapshot.startup with awaiting_selection=true}}};
             Atomic.incr host_applied;
             if lose_host_reply then Error "Synthetic transport lost the accepted consume reply"
             else Ok(Service.Coordination_host_applied request.id)
           |_->Error "Fixture refused this host action")
        | Coordination_finalize_asset_demand _ | Coordination_finalize_observation _ | Coordination_quiesce_writers _ | Coordination_import _ | Coordination_recover_import_inputs _ | Coordination_confirm_import_input _ | Coordination_acknowledge_import_input _ | Coordination_asset_demand _ | Coordination_release_asset_demand _ -> Error "Unused typed asset fixture command"
        | Register_coordination registration ->
          Atomic.incr registration_count;
          Atomic.set coordination_registration(Some registration);
          if retry_close && Atomic.get registration_count=2 then (
            Atomic.set rebind_held true;
            while not(Atomic.get release_rebind)do Eio.Fiber.yield()done);
          if scenario=`Remove_retry_registration_failure && Atomic.get registration_count=2
          then Error "Synthetic fresh registration failed" else
          Ok(Service.Coordination_registered(picker_baseline
            ~version:(Int64.of_int(Atomic.get coordination_version)) (Atomic.get current) registration))
        | Release_coordination registration ->
          Atomic.set unregister_entered true;
          while not(Atomic.get unregister_allowed)do Eio.Fiber.yield()done;
          if Atomic.get coordination_registration=Some registration then Atomic.set coordination_registration None;
          Ok(Service.Coordination_released registration)
        | Coordination_observe _ | Coordination_refresh_observation _ | Coordination_release_observation _ ->
          Error "Observation is not used by this fixture"
        | Coordination_mutation _ | Coordination_confirm _ | Coordination_acknowledge_changes _ | Coordination_recover_mutations _ | Coordination_acknowledge_mutation _ -> Error "Unused durable coordination fixture"
        | Service.Inspect_local_copy request ->
          let index = Atomic.fetch_and_add inspections 1 in
          if (scenario = `Close || scenario = `Late_presence) && index = 0
          then
            Fun.protect
              ~finally:(fun () -> Atomic.set automatic_inspection_returned true)
              (fun () ->
                 while not (Atomic.get release_automatic_inspection) do
                   Eio.Fiber.yield ()
                 done);
          Ok (Service.Local_copy_inspected (request,
            if restored_catalog then (
              Atomic.set restored_inspected_graphs
                (request.graph_id :: Atomic.get restored_inspected_graphs);
              let startup = (Atomic.get current).snapshot.startup in
              if not startup.authenticated || startup.account_generation <> request.account_generation
              then Error "The graph account is no longer current."
              else Ok (if request.graph_id = second then Service.Not_downloaded else Service.Downloaded))
            else if scenario = `Presence_failure || scenario = `Refresh_after_presence_failure then Error "Synthetic presence read failed. Try again."
            else Ok (if scenario = `Visible then Service.Not_downloaded else Service.Downloaded)))
        | Service.Delete_local_copy request ->
          Atomic.incr legacy_deletions;
          Ok(Service.Local_copy_deleted(request,delete_copy request))
        | Service.Get_graph_state_at scope when hold_graph_refresh && scope.graph_id = first ->
          Atomic.set graph_read_worker (Some (W.Request_context.request_id context));
          Atomic.set graph_read_started true;
          Fun.protect Eio.Fiber.await_cancel ~finally:(fun () ->
            Atomic.set graph_read_cancelling true;
            Eio.Cancel.protect (fun () ->
              while not (Atomic.get release_graph_terminal) do Eio.Fiber.yield () done))
        | Service.Get_graph_state_at scope when draft_ownership ->
          Ok(Service.Graph_state{generation=scope.graph_generation;graph_id=Some scope.graph_id;phase=Graph_open;error=None})
        | Service.Get_graph_state_at scope when retry_close ->
          Ok(Service.Graph_state{generation=scope.graph_generation;graph_id=Some scope.graph_id;phase=Graph_open;error=None})
        | Service.Get_timeline_unread _ -> Ok (Service.Timeline_unread Rrbvec.empty)
        | Service.Get_graph_state | Get_graph_state_at _ ->
          let value = Atomic.get current in
          Ok (Service.Graph_state { generation = value.snapshot.startup.graph_generation
            ; graph_id = value.snapshot.selected_graph; phase = (if restored_catalog then Graph_closed else if scenario=`Manager_startup then Graph_opening else if scenario=`Retry_local || scenario=`Retry_graph_phase then Graph_failed else Graph_open); error = None })
        | Client_command command ->
          if scenario=`Reordered_full && command=Service.Set_foreground true && Atomic.get refresh_full then
            while not(Atomic.get release_refresh) do Eio.Fiber.yield () done;
          Atomic.set commands (command :: Atomic.get commands);
          let previous = Atomic.get current in
          (match command with
           | Reconcile_authenticated_user{user_id} when automatic_auth ->
             publish{previous with snapshot={previous.snapshot with selected_graph=None;resident_graphs=[];resident_scopes=[];
               startup={previous.snapshot.startup with authenticated=user_id<>None;awaiting_selection=user_id<>None;
                 account_generation=previous.snapshot.startup.account_generation+1}}}
           | Reconcile_authenticated_user{user_id=None} when scenario=`Sign_out || scenario=`Remove_retry_sign_out || scenario=`Remove_queued_sign_out ->
             if Atomic.get host_applied<>1 then failwith "Sign out bypassed its actual old owner permit";
             publish{previous with snapshot={previous.snapshot with selected_graph=None;resident_graphs=[];resident_scopes=[];
               startup={previous.snapshot.startup with authenticated=false;awaiting_selection=false;
                 account_generation=previous.snapshot.startup.account_generation+1}}}
           | Return_to_graph_picker ->
             publish { previous with snapshot = { previous.snapshot with selected_graph = None
               ; startup = { previous.snapshot.startup with awaiting_selection = true } } }
           | Refresh_catalog _ when scenario = `Offline ->
             publish { previous with snapshot = { previous.snapshot with startup =
               { previous.snapshot.startup with authenticated = not previous.snapshot.startup.authenticated } } }
           | Refresh_catalog _ when restored_catalog ->
             publish { previous with snapshot = { previous.snapshot with startup =
               { previous.snapshot.startup with network_phase = Online_by_user } } }
           | Reconcile_authenticated_user { user_id = Some "synthetic" } when restored_catalog ->
             publish { previous with snapshot = { previous.snapshot with startup =
               { previous.snapshot.startup with authenticated = true; catalog_loading = true } } }
           | Set_foreground false when restored_catalog ->
             publish { previous with snapshot = { previous.snapshot with
               startup = { previous.snapshot.startup with catalog_loading = false };
               catalog = List.rev previous.snapshot.catalog } }
           | Refresh_catalog _ when scenario = `Refresh_failure || scenario = `Refresh_after_presence_failure ->
             publish { previous with snapshot = { previous.snapshot with
               last_error = Some "Synthetic catalog refresh failed. Try again." } }
           | Configure_resident_graphs ids when restart_background && Atomic.exchange background_emit false ->
            let generation=if scenario=`Restart_generation then 3 else 2 in
            publish {previous with snapshot={previous.snapshot with resident_graphs=ids;
              resident_scopes=[resident_scope first 1;resident_scope second generation]}};
            W.Request_context.emit context ~topic:Service.graph_state_topic
              (Service.Graph_states [resident_scope second generation,
                {generation;graph_id=Some second;phase=Graph_open;error=None}])
          | Configure_resident_graphs ids when reordered ->
             W.Request_context.emit context ~topic:Service.graph_state_topic
               (Service.Graph_states [resident_scope second 2,
                 {generation=2;graph_id=Some second;phase=Graph_open;error=None}]);
             while not(Atomic.get early_graph_observed) do Eio.Fiber.yield () done;
             publish {previous with snapshot={previous.snapshot with resident_graphs=ids;
               resident_scopes=[resident_scope first 1;resident_scope second 2]}}
           | Configure_resident_graphs ids when held_close ->
             publish{previous with snapshot={previous.snapshot with resident_graphs=ids;
               resident_scopes=List.map(fun id->match List.find_opt(fun(s:Service.asset_scope)->s.graph_id=id)previous.snapshot.resident_scopes with
                 |Some scope->scope|None->resident_scope id 4)ids}}
           | Configure_resident_graphs ids when scenario=`Replace ->
             if Atomic.get host_applied<>1 then failwith "Replacement bypassed its old owner's permission";
             publish{previous with snapshot={previous.snapshot with resident_graphs=ids;
               resident_scopes=List.mapi(fun index id->resident_scope id (index+1))ids}}
           | Focus_resident_graph id when draft_ownership && not(List.mem id previous.snapshot.resident_graphs) ->
            let generation=previous.snapshot.startup.graph_generation+1 in
            let scope=resident_scope id generation in
            publish {previous with snapshot={previous.snapshot with selected_graph=Some id;
              resident_graphs=previous.snapshot.resident_graphs @ [id];
              resident_scopes=previous.snapshot.resident_scopes @ [scope];
              startup={previous.snapshot.startup with awaiting_selection=false;graph_generation=generation}}};
            W.Request_context.emit context ~topic:Service.graph_state_topic
              (Service.Graph_state_changed {generation;graph_id=Some id;phase=Graph_open;error=None})
          | Select_graph id | Focus_resident_graph id ->
             let generation = if held_close then
               (List.find(fun(s:Service.asset_scope)->s.graph_id=id)previous.snapshot.resident_scopes).graph_generation
               else if draft_ownership then
               (match List.find_opt(fun(s:Service.asset_scope)->s.graph_id=id)previous.snapshot.resident_scopes with
                |Some scope->scope.graph_generation
                |None->previous.snapshot.startup.graph_generation + 1)
               else previous.snapshot.startup.graph_generation + 1 in
             publish { previous with snapshot = { previous.snapshot with selected_graph = Some id
               ; startup = { previous.snapshot.startup with awaiting_selection = false; graph_generation = generation } } };
             if not reordered then
             W.Request_context.emit context ~topic:Service.graph_state_topic
               (Service.Graph_state_changed { generation; graph_id = Some id; phase = Graph_open; error = None })
           | _ -> ());
          Ok Service.Client_command_completed
        | Asset_command _ | Asset_command_at _ | Release_asset_file _ -> Ok Service.Client_command_completed
        | Acquire_asset_file _ | Acquire_imported_file _ -> Ok (Service.Asset_file None)
        | Coordination_query source ->
          let Read.Read_query(budget,query)=source.read in
          let module F=Read.For_worker in
          let owner=F.read_budget_owner budget in
          let next cursor=Option.map(fun cursor->F.continuation ~owner ~budget ~key:(Read.query_key budget query) ~cursor)cursor in
          let sample :type a. a Read.query -> (a,Read.error)result=fun query->match query with

            | Read.Graph_info -> Atomic.incr graph_opens; (Ok(F.graph_info ~graph_uuid:((match query_owner with Some owner->owner.graph_id|None->Option.get (Atomic.get current).snapshot.selected_graph)) ~graph_name:("Synthetic") ~schema:({ major = 65; minor = 33 }) ~admission_facts:([]) ~journal_title_format:(None) ~limits:({ response_budget_bytes = Worker_pure_data.maximum_response_bytes
                  ; outbox_max_records = 4096; outbox_max_bytes = 8388608
                  ; change_max_items = 4096; change_max_bytes = 1048576
                  ; dispatcher_capacity = 256; wire_batch_max_bytes = 262144 }) ~generation:("g") ~projection_revision:("p")))
            | Read.Timeline_read {query=timeline;_} ->
              Ok (Ok (fixture_timeline_packet budget timeline ~items:[] ~next:None))
            | Read.Timeline_check receipts -> Ok (fixture_timeline_check budget receipts)
            | Read.Favorites _ when scenario = `Late_graph_cancel
                && (Atomic.get current).snapshot.selected_graph = Some first ->
              Fun.protect ~finally:(fun () ->
                Atomic.set graph_read_cancelling true;
                Eio.Cancel.protect (fun () ->
                  while not (Atomic.get release_graph_terminal) do Eio.Fiber.yield () done);
                Atomic.set graph_read_finished true) (fun () ->
                Atomic.set graph_read_worker (Some (W.Request_context.request_id context));
                Atomic.set graph_read_started true;
                while not (Atomic.get release_graph_read) do Eio.Fiber.yield () done;
                (Ok(F.favorites ~favorites_page:(None) ~generation:("g") ~projection_revision:("p") ~items:([]) ~next:(next (None)))))
            | Read.Favorites _ when scenario = `Late_graph_cancel -> (Ok(F.favorites ~favorites_page:(None) ~generation:("g") ~projection_revision:("p") ~items:([]) ~next:(next (None))))
            | Read.Asset_descriptors ids -> Ok(F.asset_lookup_result ~generation:"g" ~projection_revision:"p" ~items:(List.map (fun _ -> None) ids))
            | Read.Assets _ -> Ok(F.asset_listing ~generation:"g" ~projection_revision:"p" ~items:[] ~next:None)
            | _ -> (Error((fun code message->Read.Service_failed(code^": "^message)) ("UnusedFixtureRead") ("Unused graph-picker fixture read")))
          in Ok(Service.Coordination_queried{registration=source.registration;owner=source.owner;
            request_id=source.request_id;answer=F.answer budget query(sample query)})
        | Import_asset _ | Import_asset_at _ -> Error "Unused graph-picker fixture import"))
      ~shutdown:(fun () -> ()) () in
  let hooks = Application.For_testing.app_with_service
    ~on_platform_request:(fun packet->if Bytes.length packet>=32 then (
      if Bytes.get_uint16_le packet 6=13 then incr termination_ready;
      if Bytes.get_uint16_le packet 6=10 then incr native_sign_outs;
      if Bytes.get_uint16_le packet 6=30 then incr online_requests))
    ~on_view_region:(fun region -> if region = "root" then incr root_renders)
    ~on_client:(fun value ->
      client := Some value;
      W.on_event value (function
        | W.Push {payload=Service.Client_state_changed state;_}
            when scenario=`Reordered_full && state.snapshot.selected_graph=Some second
              && not(Atomic.get refresh_full) ->
          Atomic.set refresh_full true;
          let rec fill count = if count>1024 then failwith "fixture lane did not fill" else
            match W.send value (Service.Client_command (Set_foreground true)) with
            | W.Accepted _ -> fill (count+1)
            | W.Full -> ()
            | Not_ready | Stopping -> failwith "fixture worker not ready" in
          fill 0
        | W.Push {payload=Service.Graph_states _;_} -> Atomic.set early_graph_observed true
        | W.Response {outcome=Completed(Service.Coordination_host_applied _);_} when Atomic.get deletions<>[] ->
          deletion_terminal:=true
        | W.Response { outcome = Completed (Service.Local_copy_deleted _); _ } ->
          deletion_terminal := true
        | W.Response { request_id; outcome = Cancelled; _ } ->
          incr inspection_terminals;
          if Atomic.get graph_read_worker = Some request_id then incr graph_read_cancellations
        | W.Response {outcome=Completed(Service.Coordination_registered _);_}->incr registration_deliveries
        | W.Response { outcome = Completed (Service.Local_copy_inspected _); _ } ->
          incr inspection_terminals
        | _ -> ())) service in
  let props = Hashtbl.create 128 in
  let retained_select = ref None and select_detached = ref false in
  let page_parents=Hashtbl.create 128 in
  let teardown = track_json_wire_teardown ~parents:page_parents (fun id ->
    if !retained_select = Some id then select_detached := true;
    Hashtbl.remove props id) in
  let consume source =
    if source <> "" then
      let open Yojson.Safe.Util in
      Yojson.Safe.from_string source |> member "ops" |> to_list |> List.iter (fun op ->
        let kind = member "op" op |> to_string in
        if List.mem kind ["drop-node";"drop-extension";"detach-subtree"] then
          Alcotest.(check bool) "picker teardown only references mounted native nodes" true
            (Hashtbl.mem props (member "id" op |> to_int));
        teardown op;
        match member "op" op |> to_string with
        | "create-node" | "create-extension" ->
          Hashtbl.replace props (member "id" op |> to_int) ["__kind", member "kind" op; "_extension", member "identifier" op]
        | "set-prop" | "set-extension-prop" ->
          let id = member "id" op |> to_int in
          let key = member "property" op |> to_string in
          (* Swift rejects mutations of detached native nodes. Do not silently
             recreate their shadow entries when the shell and picker reconcile. *)
          Alcotest.(check bool) "picker patch only updates live native nodes" true (Hashtbl.mem props id);
          let old = Hashtbl.find props id in
          Hashtbl.replace props id ((key, member "value" op) :: List.remove_assoc key old)
        | "insert-child" | "move-child" ->
          List.iter (fun field -> Alcotest.(check bool)
            ("picker patch references live native " ^ field) true
            (Hashtbl.mem props (member field op |> to_int))) ["parent";"child"]
        | _ -> ()) in
  let rec in_graph_page id =
    let graph_page = match Hashtbl.find_opt props id with
      | Some fields -> (match List.assoc_opt "payload" fields with
        | Some (`String payload) -> (try Yojson.Safe.Util.(Yojson.Safe.from_string payload |> member "mode") = `String "graph-pages" with _ -> false)
        | _ -> false)
      | None -> false in
    graph_page || match Hashtbl.find_opt page_parents id with
      | Some parent -> in_graph_page parent
      | None -> false in
  let find key value = Hashtbl.fold (fun id values found ->
    if List.assoc_opt key values = Some (`String value)
       && (value <> "Sign out" || not (in_graph_page id)) then Some id else found) props None in
  let node name = match find "accessibility-identifier" name with
    | Some id -> id | None -> failwith ("Missing " ^ name) in
  let picker_list () =
    let marker=node "graph-picker-list" in
    let rec belongs id = id=marker || match Hashtbl.find_opt page_parents id with
      | None->false | Some parent->belongs parent in
    Hashtbl.to_seq props |> Seq.find_map(fun(id,fields)->
      if List.assoc_opt "_extension" fields=Some(`String "journal-list") && belongs id then Some id else None)
    |> Option.get in
  let press id = consume (hooks.dispatch (Lui_protocol.Press id)) in
  let native_authentication user_id =
    let startup = (Atomic.get current).snapshot.startup in
    let json = Yojson.Safe.to_string (`Assoc
      [ "userId", (match user_id with None -> `Null | Some user -> `String user)
      ; "startupScope", `Assoc
          [ "accountGeneration", `Int startup.account_generation
          ; "presentationGeneration", `Int startup.presentation_generation ] ]) |> Bytes.of_string in
    let packet = Bytes.make (32 + Bytes.length json) '\000' in
    Bytes.blit_string "LJP2" 0 packet 0 4;
    Bytes.set_uint16_le packet 4 2;
    Bytes.set_uint16_le packet 6 7;
    Bytes.set_int32_le packet 24 (Int32.of_int (Bytes.length json));
    Bytes.blit json 0 packet 32 (Bytes.length json);
    hooks.platform_event (Bytes.to_string packet)
  in
  let wait label predicate =
    let deadline = Unix.gettimeofday () +. 3. in
    while (not (predicate ())) && Unix.gettimeofday () < deadline do
      consume (hooks.pump ()); Unix.sleepf 0.001
    done;
    Alcotest.(check bool) label true (predicate ()) in
  let rec remove_support path =
    if (Unix.lstat path).st_kind=Unix.S_DIR then (
      Array.iter(fun name->remove_support(Filename.concat path name))(Sys.readdir path);
      Unix.rmdir path) else Unix.unlink path in
  let read_drafts () =
    let module Drafts=Journal_platform.Draft_store in
    let binding:Journal_platform.local_account_binding={user_id="synthetic";managed_sync_origin="https://example.invalid"} in
    let store=Drafts.create ~directory:support_directory ~binding in
    match Drafts.load store with
    | Ok drafts->List.map(fun(draft:Drafts.draft)->draft.graph,Journal_capture.source draft.capture)drafts
    | Error message->Alcotest.fail ("draft disk read failed: "^message) in
  let config = Logseq_db_worker.Config.create
      ~application_support_directory:support_directory
      ~target:(Managed_sync { base_url = "https://example.invalid" })
      ~compatibility_profile:Logseq_65_33_or_newer
      ~response_budget_bytes:Worker_pure_data.maximum_response_bytes ~default_page_size:Worker_pure_data.default_page_size
      |> Result.get_ok |> Journal_startup.encode |> Result.get_ok |> Bytes.to_string in
  Fun.protect ~finally:(fun () ->
    Atomic.set unregister_allowed true;
    Atomic.set release_prepare true;
    Atomic.set release_rebind true;
    Atomic.set release_refresh true;
    Atomic.set finish_deletion true;
    Atomic.set release_automatic_inspection true;
    Atomic.set release_graph_read true;
    Atomic.set release_graph_terminal true;
    ignore (hooks.dispose ()); Option.iter Logseq_db_worker_lui.Journal_worker_runtime.stop !client;
    if draft_ownership then remove_support support_directory)
    (fun () ->
      if draft_ownership then (
        let module Drafts=Journal_platform.Draft_store in
        let binding:Journal_platform.local_account_binding={user_id="synthetic";managed_sync_origin="https://example.invalid"} in
        let store=Drafts.create ~directory:support_directory ~binding in
        let make graph source =
          let capture=Result.get_ok(Journal_capture.Test.initial {session_number=1L;source}) in
          Drafts.{graph=Logseq_db_types.Graph_types.Uuid.to_string graph;parent=None;capture} in
        let drafts=[make first first_draft_text] @ (if seed_both then [make second second_draft_text] else []) in
        match Drafts.save store drafts with
        | Ok()->() | Error message->Alcotest.fail ("draft seed failed: "^message));
      consume (hooks.init 2 2 config);
      if draft_ownership then (
        let json=Yojson.Safe.to_string (`Assoc["userId",`String "synthetic";"managedSyncOrigin",`String "https://example.invalid"]) in
        let bytes=Bytes.make (32+String.length json) '\000' in
        Bytes.blit_string "LJP2" 0 bytes 0 4; Bytes.set_uint16_le bytes 4 2; Bytes.set_uint16_le bytes 6 21;
        Bytes.set_int32_le bytes 24 (Int32.of_int(String.length json)); Bytes.blit_string json 0 bytes 32 (String.length json);
        hooks.platform_response (Bytes.to_string bytes));
      if restored_catalog then (
        wait "cold launch opens the cached catalog without a selected graph" (fun () ->
          Option.is_some (find "accessibility-identifier" "graph-picker-list"));
        let range () = consume (hooks.extension_event (picker_list ()) "event"
          {|{"id":1,"payload":"{\"type\":\"visible_range\",\"first\":3,\"last\":4}"}|}) in
        range ();
        press (node "graph-picker-refresh");
        wait "Refresh opens native authentication permission" (fun () -> !online_requests > 0);
        let pre_auth_inspections = Atomic.get inspections in
        native_authentication (Some "synthetic");
        let delete_first = "graph-picker-delete:" ^ Logseq_db_types.Graph_types.Uuid.to_string first in
        wait "the renderer receives verified identity before catalog completion" (fun () ->
          (Atomic.get current).snapshot.startup.authenticated
          && List.assoc_opt "enabled" (Hashtbl.find props (node delete_first)) = Some (`Bool true));
        (match W.send (Option.get !client) (Service.Client_command (Set_foreground false)) with
         | W.Accepted _ -> ()
         | _ -> Alcotest.fail "the deferred catalog completion was not admitted by the fixture");
        wait "the new first graph becomes downloadable after Refresh without scrolling" (fun () ->
          Option.is_some (find "text" "Download and open"));
        Alcotest.(check int) "automatic checks wait for verified identity" 0 pre_auth_inspections;
        Alcotest.(check bool) "the row has no stale account denial" false
          (Option.is_some (find "text" "The graph account is no longer current."));
        for _ = 1 to 10 do range (); consume (hooks.pump ()) done;
        let graph_id = Logseq_db_types.Graph_types.Uuid.to_string in
        Alcotest.(check (list string)) "each first row is checked once across catalog reconciliation"
          (List.map graph_id [first; second])
          (List.rev_map graph_id (Atomic.get restored_inspected_graphs))
      ) else if scenario = `Manager_startup then (
        let startup () = Hashtbl.to_seq props |> Seq.find_map (fun (id, fields) ->
          match List.assoc_opt "payload" fields with
          | Some (`String text) -> (try
              let json = Yojson.Safe.from_string text in
              if Yojson.Safe.Util.member "mode" json = `String "startup" then Some id else None
            with _ -> None)
          | _ -> None) in
        wait "manager offers graph selection before graph opens" (fun () ->
          Option.is_some (startup ()) && Option.is_some (find "text" "Choose another graph"));
        consume (hooks.extension_event (Option.get (startup ())) "event"
          {|{"id":1,"payload":"choose-graph"}|});
        wait "single startup event mounts picker" (fun () ->
          Option.is_some (find "accessibility-identifier" "graph-picker-list"))
      ) else if scenario=`Retry_local || scenario=`Retry_graph_phase then (
        wait "failed local resident retains graph selection" (fun()->Option.is_some(find "text" "Unable to open graph"));
        Alcotest.(check bool) "failed local resident has no Retry" true
          (Option.is_none(find "accessibility-identifier" "graph-picker-retry"));
        Alcotest.(check bool) "failure retains second resident" true (List.mem second (Atomic.get current).snapshot.resident_graphs)
      ) else if draft_ownership then (
        let has_draft drafts graph text =
          List.exists (fun (id, source) -> id=Logseq_db_types.Graph_types.Uuid.to_string graph && source=text) drafts in
        let check_has label drafts graph text = Alcotest.(check bool) label true (has_draft drafts graph text) in
        let check_missing label drafts graph text = Alcotest.(check bool) label false (has_draft drafts graph text) in
        let wait_drafts label predicate =
          wait label (fun () -> try predicate (read_drafts ()) with _ -> false) in
        let page_key graph =
          let manager=(Atomic.get current).snapshot in
          Printf.sprintf "%d:%s:%d" manager.startup.account_generation
            (Logseq_db_types.Graph_types.Uuid.to_string graph) manager.startup.graph_generation in
        let current_page key =
          Hashtbl.to_seq_values props |> Seq.exists (fun values ->
            match List.assoc_opt "payload" values with
            | Some (`String payload) ->
              (try let open Yojson.Safe.Util in
                 let json=Yojson.Safe.from_string payload in
                 member "mode" json=`String "graph-pages" && member "pageID" json=`String key
               with _ -> false)
            | _ -> false) in
        let ready () = wait "Timeline chrome mounts" (fun () -> Option.is_some (find "text" "Switch graph")) in
        let focus_row graph =
          wait "graph switch action mounts" (fun () -> Option.is_some (find "text" "Switch graph"));
          if Option.is_none (find "accessibility-identifier" "graph-picker-list") then (
            let selected=match (Atomic.get current).snapshot.selected_graph with
              | Some id -> id | None -> Alcotest.fail "no selected graph for switch" in
            let expected=page_key selected in
            let page=Hashtbl.fold (fun id values found ->
              match found with
              | Some _ -> found
              | None ->
                (match List.assoc_opt "payload" values with
                 | Some (`String payload) ->
                   (try let open Yojson.Safe.Util in
                      let json=Yojson.Safe.from_string payload in
                      if member "mode" json=`String "graph-pages"
                         && member "pageID" json=`String expected
                      then Some (id, expected) else None
                    with _ -> None)
                 | _ -> None)) props None in
            let page_id,source=match page with
              | Some page -> page
              | None -> Alcotest.fail "current graph-pages control is missing" in
            let event=Yojson.Safe.to_string (`Assoc["action",`String "choose-graph";"source",`String source]) in
            let values=Lui_protocol.String_map.(empty |> add "id" (Lui_protocol.IntValue 1)
              |> add "payload" (Lui_protocol.StringValue event)) in
            consume (hooks.dispatch (Lui_protocol.ExtensionEvent (page_id,"journal-chrome","event",values)));
            wait "graph list mounts for switch" (fun () -> Option.is_some (find "accessibility-identifier" "graph-picker-list")));
          press (node ("graph-picker:" ^ Logseq_db_types.Graph_types.Uuid.to_string graph));
          wait "graph selection reaches manager" (fun () -> (Atomic.get current).snapshot.selected_graph=Some graph);
          wait "selected graph page becomes current" (fun () -> current_page (page_key graph)) in
        let dismiss_modal () =
          let dismiss=match find "accessibility-identifier" "journal-capture-close" with
            | Some id -> id | None -> Alcotest.fail "journal-capture-close control is missing" in
          press dismiss;
          wait "composer closes" (fun () -> Option.is_none (find "style-class" "composer-input")) in
        let rec timeline_host_owner id =
          match Hashtbl.find_opt props id with
          | None -> None
          | Some values ->
            (match List.assoc_opt "payload" values with
             | Some (`String payload) when String.contains payload 't' ->
               (try let open Yojson.Safe.Util in
                  let json=Yojson.Safe.from_string payload in
                  if member "mode" json=`String "timeline-host" then
                    match member "ownerID" json with `String owner->Some owner | _->None
                  else match Hashtbl.find_opt page_parents id with Some parent->timeline_host_owner parent | None->None
                with _ -> match Hashtbl.find_opt page_parents id with Some parent->timeline_host_owner parent | None->None)
             | _ -> match Hashtbl.find_opt page_parents id with Some parent->timeline_host_owner parent | None->None) in
        let capture_action () =
          match (Atomic.get current).snapshot.selected_graph with
          | None -> None
          | Some graph ->
            let owner=page_key graph in
            Hashtbl.fold (fun id values found ->
              match found with
              | Some _ -> found
              | None when List.assoc_opt "accessibility-label" values = Some (`String "Capture")
                          && List.assoc_opt "press-enabled" values = Some (`Bool true)
                          && timeline_host_owner id = Some owner -> Some id
              | None -> None) props None in
        let open_capture () =
          wait "Capture action enabled" (fun () -> Option.is_some (capture_action ()));
          press (Option.get (capture_action ()));
          wait "composer opens" (fun () -> Option.is_some (find "style-class" "composer-input")) in
        let shutdown () =
          let packet=Bytes.make 32 '\000' in Bytes.blit_string "LJP2" 0 packet 0 4;
          Bytes.set_uint16_le packet 4 2;Bytes.set_uint16_le packet 6 12;
          hooks.platform_event (Bytes.to_string packet);
          wait "cooperative shutdown completes" (fun () -> Atomic.get host_applied=1 && !termination_ready=1) in
        let configure_generation () =
          let opened=Atomic.get graph_opens in
          Atomic.set background_emit true;
          (match W.send (Option.get !client) (Service.Client_command (Configure_resident_graphs [first;second])) with
           | W.Accepted _ -> () | _ -> Alcotest.fail "generation resident command refused");
          wait "generation resident graph opens" (fun () -> Atomic.get graph_opens > opened) in
        let edit text =
          let editor=Option.get (find "style-class" "composer-input") in
          consume (hooks.dispatch (Lui_protocol.TextChanged (editor,text))) in
        let wait_text label text =
          wait label (fun () -> Option.is_some (find "text" text)) in
        if scenario=`Restart_resident then (
          ready ();
          wait "resident second graph opens" (fun () -> Atomic.get graph_opens >= 2);
          wait_drafts "ordinary restart keeps recovered drafts before focus" (fun drafts ->
            has_draft drafts first first_draft_text && has_draft drafts second second_draft_text);
          let before=read_drafts () in
          check_has "ordinary restart keeps recovered first draft before focus" before first first_draft_text;
          check_has "ordinary restart keeps resident second draft before focus" before second second_draft_text;
          focus_row second;
          wait_drafts "ordinary restart keeps recovered drafts after focus" (fun drafts ->
            has_draft drafts first first_draft_text && has_draft drafts second second_draft_text);
          let after=read_drafts () in
          check_has "ordinary restart keeps first draft after focus" after first first_draft_text;
          check_has "ordinary restart keeps second draft after focus" after second second_draft_text;
          open_capture ();
          wait_text "second composer shows recovered draft on first focus" second_draft_text;
          Alcotest.(check bool) "second composer does not show unrelated first draft" false (Option.is_some (find "text" first_draft_text))
        ) else if scenario=`Restart_unresident then (
          ready ();
          let before=read_drafts () in
          check_has "removed resident control keeps first recovered draft" before first first_draft_text;
          check_has "removed resident control keeps second recovered draft" before second second_draft_text;
          focus_row second;
          wait_drafts "removed resident control keeps recovered drafts after focus" (fun drafts ->
            has_draft drafts first first_draft_text && has_draft drafts second second_draft_text);
          let after=read_drafts () in
          check_has "removed resident control keeps first draft after focus" after first first_draft_text;
          check_has "removed resident control keeps second draft after focus" after second second_draft_text;
          open_capture ();
          wait_text "removed resident control shows recovered second draft" second_draft_text;
          Alcotest.(check bool) "removed resident control does not leak first draft" false (Option.is_some (find "text" first_draft_text))
        ) else if scenario=`Restart_clear then (
          ready ();
          focus_row second;
          open_capture ();
          wait_text "recovered second draft is visible before explicit clear" second_draft_text;
          edit "";
          wait "explicit clear hides second draft text" (fun () -> Option.is_none (find "text" second_draft_text));
          dismiss_modal ();
          wait_drafts "explicit clear persists only first draft" (fun drafts ->
            has_draft drafts first first_draft_text && not (has_draft drafts second second_draft_text));
          let cleared=read_drafts () in
          check_has "explicit clear keeps unrelated first draft" cleared first first_draft_text;
          check_missing "explicit clear removes cleared second draft" cleared second second_draft_text;
          focus_row first;
          focus_row second;
          open_capture ();
          Alcotest.(check bool) "cleared second draft is not resurrected on return" false (Option.is_some (find "text" second_draft_text))
        ) else if scenario=`Restart_generation then (
          ready ();
          configure_generation ();
          wait_drafts "generation transition keeps recovered drafts" (fun drafts ->
            has_draft drafts first first_draft_text && has_draft drafts second second_draft_text);
          let before=read_drafts () in
          check_has "generation transition keeps first recovered draft" before first first_draft_text;
          check_has "generation transition keeps resident second draft" before second second_draft_text;
          focus_row second;
          wait_drafts "generation transition focus keeps drafts" (fun drafts ->
            has_draft drafts first first_draft_text && has_draft drafts second second_draft_text);
          let after=read_drafts () in
          check_has "generation transition focus keeps first draft" after first first_draft_text;
          check_has "generation transition focus keeps second draft" after second second_draft_text;
          open_capture ();
          wait_text "generation transition second composer shows recovered draft" second_draft_text
        ) else if scenario=`Shutdown_aba then (
          ready ();
          focus_row second;
          open_capture ();
          edit typed_second_text;
          wait_text "typed second draft is visible" typed_second_text;
          dismiss_modal ();
          focus_row first;
          wait_drafts "A->B->A keeps drafts before shutdown" (fun drafts ->
            has_draft drafts first first_draft_text && has_draft drafts second typed_second_text);
          let before=read_drafts () in
          check_has "A->B->A keeps first draft before shutdown" before first first_draft_text;
          check_has "A->B->A keeps typed second draft before shutdown" before second typed_second_text;
          shutdown ();
          wait_drafts "cooperative shutdown persists drafts after A->B->A" (fun drafts ->
            has_draft drafts first first_draft_text && has_draft drafts second typed_second_text);
          let after=read_drafts () in
          check_has "cooperative shutdown preserves selected first draft after A->B->A" after first first_draft_text;
          check_has "cooperative shutdown preserves second draft after A->B->A" after second typed_second_text
        ) else (
          ready ();
          let before=read_drafts () in
          check_has "single graph keeps first draft before shutdown" before first first_draft_text;
          shutdown ();
          wait_drafts "single graph shutdown persists its draft" (fun drafts ->
            has_draft drafts first first_draft_text && not (has_draft drafts second second_draft_text));
          let after=read_drafts () in
          check_has "single graph cooperative shutdown keeps first draft" after first first_draft_text;
          check_missing "single graph shutdown has no unrelated draft" after second second_draft_text
        )
      ) else (
      wait "Switch graph action mounts" (fun () -> Option.is_some (find "text" "Switch graph"));

      if scenario=`Current then
        wait "native swipe admission follows graph readiness" (fun () ->
          Hashtbl.to_seq_values props |> Seq.exists(fun fields->match List.assoc_opt "payload" fields with
          | Some(`String payload)->(try let open Yojson.Safe.Util in let json=Yojson.Safe.from_string payload in
              member "mode" json=`String "graph-pages" && member "enabled" json=`Bool true with _->false)
          | _->false));
      if scenario = `Current then (
        let page = Hashtbl.to_seq_values props |> Seq.find_map (fun fields ->
          match List.assoc_opt "payload" fields with
          | Some (`String payload) ->
            (try let json = Yojson.Safe.from_string payload in
              if Yojson.Safe.Util.member "mode" json = `String "graph-pages"
              then Some json else None with _ -> None)
          | _ -> None) |> Option.get in
        Alcotest.(check (option string)) "swipe target carries its full catalog name"
          (Some long_name)
          (Yojson.Safe.Util.member "targetGraphName" page |> Yojson.Safe.Util.to_string_option));
      if scenario = `Late_graph_cancel then (
        wait "Favorites action mounts" (fun () -> Option.is_some (find "accessibility-label" "Favorites"));
        press (Option.get (find "accessibility-label" "Favorites"));
        wait "old graph Favorite read is genuinely in flight" (fun () -> Atomic.get graph_read_started));
      let page=Hashtbl.to_seq props |> Seq.find_map(fun(id,fields)->
        match List.assoc_opt "payload" fields with
        | Some (`String payload) when String.contains payload 'g' ->
          (try if Yojson.Safe.Util.(Yojson.Safe.from_string payload |> member "mode" |> to_string)="graph-pages" then Some id else None with _->None)
        | _->None) |> Option.get in
      if scenario = `Current then (
        let payload = List.assoc "payload" (Hashtbl.find props page) |> Yojson.Safe.Util.to_string |> Yojson.Safe.from_string in
        let source = Yojson.Safe.Util.member "pageID" payload in
        let event = Yojson.Safe.to_string (`Assoc ["action",`String "choose-graph"; "source",source]) in
        let values = Lui_protocol.String_map.(empty |> add "id" (Lui_protocol.IntValue 1)
          |> add "payload" (Lui_protocol.StringValue event)) in
        consume (hooks.dispatch (Lui_protocol.ExtensionEvent (page,"journal-chrome","event",values))))
      else press (Option.get (find "text" "Switch graph"));
      Alcotest.(check int) "native page retains its materialized graph while picker covers it" 1
        (Hashtbl.to_seq_values page_parents |> Seq.filter((=)page) |> Seq.length);
      wait "graph list mounts" (fun () -> Option.is_some (find "accessibility-identifier" "graph-picker-list"));
      if scenario = `Current then (
        let list = picker_list () in
        consume (hooks.extension_event list "event"
          {|{"id":1,"payload":"{\"type\":\"visible_range\",\"first\":3,\"last\":7}"}|});
        wait "visible resident local presence checks complete" (fun () -> Atomic.get inspections >= 4));
      if scenario = `Close || scenario = `Late_presence then (
        let list = picker_list () in
        consume (hooks.extension_event list "event"
          {|{"id":1,"payload":"{\"type\":\"visible_range\",\"first\":4,\"last\":5}"}|});
        wait "automatic inspection is held in flight" (fun () -> Atomic.get inspections = 1));
      match scenario with
      | `Offline ->
        let delete = node ("graph-picker-delete:" ^ Logseq_db_types.Graph_types.Uuid.to_string second) in
        Alcotest.(check (option bool)) "offline deletion is disabled" (Some false)
          (Option.map Yojson.Safe.Util.to_bool (List.assoc_opt "enabled" (Hashtbl.find props delete)));
        Alcotest.(check bool) "offline deletion explains authentication" true
          (Option.is_some (find "text" "Connect your account to manage local copies."));
        press (node "graph-picker-refresh");
        wait "authenticated menu enables deletion" (fun () ->
          let delete=node ("graph-picker-delete:" ^ Logseq_db_types.Graph_types.Uuid.to_string second) in
          List.assoc_opt "enabled" (Hashtbl.find props delete) = Some (`Bool true));
        Alcotest.(check bool) "authenticated menu removes stale connection explanation" false
          (Option.is_some (find "text" "Connect your account to manage local copies."));
        press (node "graph-picker-refresh");
        wait "offline transition restores its explanation" (fun () ->
          Option.is_some (find "text" "Connect your account to manage local copies."));
        let delete=node ("graph-picker-delete:" ^ Logseq_db_types.Graph_types.Uuid.to_string second) in
        Alcotest.(check (option bool)) "offline transition disables deletion again" (Some false)
          (Option.map Yojson.Safe.Util.to_bool (List.assoc_opt "enabled" (Hashtbl.find props delete)))
      | `Refresh_failure ->
        press (node "graph-picker-refresh");
        wait "catalog refresh failure is visible" (fun () ->
          Option.is_some (find "text" "Synthetic catalog refresh failed. Try again."));
        Alcotest.(check bool) "catalog rows remain available after refresh failure" true
          (Option.is_some (find "text" long_name))
      | `Visible ->
        let before = !root_renders in
        let list = picker_list () in
        let range () = consume (hooks.extension_event list "event"
          {|{"id":1,"payload":"{\"type\":\"visible_range\",\"first\":0,\"last\":9223372036854775807}"}|}) in
        range ();
        wait "visible rows are inspected" (fun () -> Atomic.get inspections = 2
          && Option.is_some (find "text" "Download and open"));
        for _ = 1 to 10 do range (); consume (hooks.pump ()) done;
        Alcotest.(check int) "same viewport reuses presence observations" 2 (Atomic.get inspections);
        Alcotest.(check int) "presence does not reconstruct the graph catalog" before !root_renders
      | `Manager_startup | `Retry_local | `Retry_graph_phase | `Restored_catalog_refresh
      | `Shutdown_aba | `Shutdown_single | `Restart_resident | `Restart_unresident
      | `Restart_clear | `Restart_generation -> ()
      | `Automatic_auth | `Automatic_direct | `Automatic_stop ->
        let native = native_authentication in
        Atomic.set unregister_allowed false;
        (if scenario=`Automatic_auth then native None else native(Some "latest-user"));
        wait "native None reaches authority immediately while cleanup is held" (fun()->
          List.mem None !auth_classified && Atomic.get unregister_entered && not(Atomic.get current).snapshot.startup.authenticated);
        wait "revoked manager frame reaches the actual UI before new native scope" (fun()->
          Option.is_none(find "accessibility-identifier" ("graph-resident-remove:" ^ Logseq_db_types.Graph_types.Uuid.to_string first)));
        Alcotest.(check int) "observed SDK revocation does not issue a new native Sign out" 0 !native_sign_outs;
        if scenario=`Automatic_auth then (native(Some "next-user");native(Some "latest-user"));
        if scenario=`Automatic_stop then (
          let packet=Bytes.make 32 '\000' in Bytes.blit_string "LJP2" 0 packet 0 4;
          Bytes.set_uint16_le packet 4 2;Bytes.set_uint16_le packet 6 12;
          hooks.platform_event(Bytes.to_string packet));
        for _=0 to 8 do consume(hooks.pump())done;
        Alcotest.(check bool) "new authority waits for real old unregister ACK" false
          (List.exists Option.is_some !auth_classified);
        Atomic.set unregister_allowed true;
        if scenario=`Automatic_stop then (
          wait "termination joins held old cleanup without queued identity revival" (fun()-> !termination_ready=1);
          for _=0 to 8 do consume(hooks.pump())done;
          Alcotest.(check bool) "stopped application never installs its queued native identity" false
            (List.exists Option.is_some !auth_classified))
        else (
          wait "latest native identity installs after actual old cleanup ACK" (fun()->List.mem(Some "latest-user")!auth_classified);
          Alcotest.(check bool) "superseded native identity is never installed" false
            (List.mem(Some "next-user")!auth_classified))
      | `Sign_out | `Sign_out_unknown ->
        press(Option.get(find "text" "Sign out"));
        wait "sign out consumes actual old-account permission before reconcile" (fun()->
          Atomic.get host_applied=1 && not(Atomic.get current).snapshot.startup.authenticated);
        Alcotest.(check int) "one sign-out prepare" 1(Atomic.get host_prepared);
        Alcotest.(check int) "unknown sign-out uses exact original readback" (if lose_host_reply then 1 else 0)(Atomic.get host_readbacks)
      | `Terminate | `Terminate_unknown ->
        let packet=Bytes.make 32 '\000' in Bytes.blit_string "LJP2" 0 packet 0 4;
        Bytes.set_uint16_le packet 4 2;Bytes.set_uint16_le packet 6 12;
        hooks.platform_event(Bytes.to_string packet);
        wait "termination consumes actual owner permission before native Ready" (fun()->
          Atomic.get host_applied=1 && !termination_ready=1);
        Alcotest.(check int) "one stop prepare" 1(Atomic.get host_prepared);
        Alcotest.(check int) "unknown stop uses exact original readback" (if lose_host_reply then 1 else 0)(Atomic.get host_readbacks);
        Alcotest.(check bool) "typed stop has no second legacy picker close" false
          (List.exists(function Service.Return_to_graph_picker->true|_->false)(Atomic.get commands))
      | `Replace ->
        press(node("graph-picker:" ^ Logseq_db_types.Graph_types.Uuid.to_string(uuid 4)));
        wait "replacement slot choice is available" (fun()->Option.is_some(find "accessibility-identifier"
          ("graph-resident-replace:" ^ Logseq_db_types.Graph_types.Uuid.to_string second)));
        press(node("graph-resident-replace:" ^ Logseq_db_types.Graph_types.Uuid.to_string second));
        wait "replacement closes original owner before selecting new graph" (fun()->
          Atomic.get host_applied=1 && (Atomic.get current).snapshot.selected_graph=Some(uuid 4));
        Alcotest.(check int) "replacement prepares exactly once" 1(Atomic.get host_prepared);
        Alcotest.(check bool) "replacement preserves other slots" true
          ((Atomic.get current).snapshot.resident_graphs=[first;uuid 4;uuid 3])
      | `Remove_queued_sign_out ->
        press(node("graph-resident-remove:" ^ Logseq_db_types.Graph_types.Uuid.to_string second));
        press(Option.get(find "text" "Sign out"));
        wait "new account intent cancels an unstarted graph close" (fun()-> !native_sign_outs=1);
        Alcotest.(check int) "only the account/stop prepare reaches the Service" 1(List.length(Atomic.get prepare_attempts));
        Alcotest.(check int) "only the newer host permission is applied" 1(Atomic.get host_applied)
      | `Remove_retry | `Remove_retry_reopen | `Remove_retry_generation | `Remove_retry_sign_out | `Remove_retry_terminate | `Remove_retry_registration_failure ->
        press(node("graph-resident-remove:" ^ Logseq_db_types.Graph_types.Uuid.to_string second));
        wait "first close preparation is held" (fun()->Atomic.get prepare_held);
        Atomic.set release_prepare true;
        wait "failed close waits for a fresh actual binding" (fun()->Atomic.get rebind_held);
        if scenario=`Remove_retry_reopen then
          press(node("graph-picker:" ^ Logseq_db_types.Graph_types.Uuid.to_string second));
        if scenario=`Remove_retry_generation then (
          let configure ids=match W.send(Option.get !client)(Service.Client_command(Configure_resident_graphs ids))with
            |W.Accepted _->()|_->Alcotest.fail "concurrent provider command refused" in
          configure[first;uuid 3];
          wait "original graph generation is removed" (fun()->not(List.mem second(Atomic.get current).snapshot.resident_graphs));
          configure[first;second;uuid 3];
          wait "provider admits a fresh generation of the same graph" (fun()->
            List.exists(fun(scope:Service.asset_scope)->scope.graph_id=second && scope.graph_generation=4)
              (Atomic.get current).snapshot.resident_scopes));
        if scenario=`Remove_retry_sign_out then press(Option.get(find "text" "Sign out"));
        if scenario=`Remove_retry_terminate then (
          let packet=Bytes.make 32 '\000' in Bytes.blit_string "LJP2" 0 packet 0 4;
          Bytes.set_uint16_le packet 4 2;Bytes.set_uint16_le packet 6 12;
          hooks.platform_event(Bytes.to_string packet));
        Atomic.set release_rebind true;
        if scenario=`Remove_retry_registration_failure then (
          wait "terminal fresh binding failure is visible" (fun()->Option.is_some(find "text" "Synthetic fresh registration failed"));
          Alcotest.(check int) "failed new authority cannot close a graph" 1(List.length(Atomic.get prepare_attempts));
          Alcotest.(check int) "failed new authority never applies a close" 0(Atomic.get host_applied))
        else if scenario=`Remove_retry_sign_out || scenario=`Remove_retry_terminate then (
          wait "account/stop outranks a close waiting for its fresh baseline" (fun()->
            if scenario=`Remove_retry_sign_out then !native_sign_outs=1 else !termination_ready=1);
          Alcotest.(check int) "old graph retry cannot interrupt account handoff" 2(List.length(Atomic.get prepare_attempts));
          Alcotest.(check int) "only account host permission is applied" 1(Atomic.get host_applied))
        else if scenario=`Remove_retry then (
          wait "one rebind retries and closes the original owner" (fun()->Atomic.get host_applied=1
            && not(List.mem second(Atomic.get current).snapshot.resident_graphs));
          Alcotest.(check int) "one rejected prepare and one fresh attempt" 2(List.length(Atomic.get prepare_attempts));
          Alcotest.(check bool) "retry uses a distinct original permission identity" true
            (match Atomic.get prepare_attempts with [fresh;old]->fresh<>old|_->false))
        else (
          if scenario=`Remove_retry_reopen then
            wait "one later click focuses the reopened owner" (fun()->(Atomic.get current).snapshot.selected_graph=Some second)
          else wait "fresh registration reply and its rebind callbacks drain" (fun()-> !registration_deliveries>=2);
          Alcotest.(check int) "later reopen or generation cannot retry the old close" 1(List.length(Atomic.get prepare_attempts));
          Alcotest.(check int) "new owner is never closed" 0(Atomic.get host_applied);
          Alcotest.(check bool) "new owner stays resident" true(List.mem second(Atomic.get current).snapshot.resident_graphs);
          if scenario=`Remove_retry_generation then (
            press(node("graph-picker:" ^ Logseq_db_types.Graph_types.Uuid.to_string second));
            wait "new graph generation remains interactive" (fun()->(Atomic.get current).snapshot.selected_graph=Some second
              && (Atomic.get current).snapshot.startup.graph_generation=4)))
      | `Remove_reopen | `Remove_select | `Remove_cancel | `Remove_failure | `Remove_sign_out ->
        press(node("graph-resident-remove:" ^ Logseq_db_types.Graph_types.Uuid.to_string second));
        wait "real close preparation is held" (fun()->Atomic.get prepare_held);
        press(node("graph-picker:" ^ Logseq_db_types.Graph_types.Uuid.to_string second));
        if scenario=`Remove_select then
          press(node("graph-picker:" ^ Logseq_db_types.Graph_types.Uuid.to_string(uuid 3)));
        if scenario=`Remove_cancel then press(node "graph-picker-close");
        if scenario=`Remove_sign_out then press(Option.get(find "text" "Sign out"));
        let target=if scenario=`Remove_select then uuid 3
          else if scenario=`Remove_cancel || scenario=`Remove_sign_out then first else second in
        for _=0 to 32 do consume(hooks.pump());Unix.sleepf 0.001 done;
        Alcotest.(check bool) "reopen waits for actual close instead of being overwritten" false
          (List.exists(function Service.Select_graph id->id=second|Configure_resident_graphs _->true|_->false)(Atomic.get commands));
        Atomic.set release_prepare true;
        if scenario=`Remove_failure then
          wait "failed old round rebinds before original selection resumes" (fun()->
            Atomic.get registration_count>=2 && (Atomic.get current).snapshot.selected_graph=Some target)
        else wait "one click reopens after exact old handoff completes" (fun()->
          Atomic.get host_applied=1 && (Atomic.get current).snapshot.selected_graph=Some target
          && List.mem target(Atomic.get current).snapshot.resident_graphs);
        for _=0 to 32 do consume(hooks.pump());Unix.sleepf 0.001 done;
        Alcotest.(check bool) "selection remains current after completion callbacks drain" true
          ((Atomic.get current).snapshot.selected_graph=Some target);
        if scenario=`Remove_select || scenario=`Remove_cancel || scenario=`Remove_sign_out then
          Alcotest.(check bool) "latest selection cannot resurrect the closed unrelated graph" false
            (List.mem second(Atomic.get current).snapshot.resident_graphs);
        Alcotest.(check int) "close permit consumed only after success"
          (if scenario=`Remove_failure then 0 else 1)(Atomic.get host_applied)
      | `Remove | `Remove_current ->
        let removed=if scenario=`Remove_current then first else second in
        if hold_graph_refresh then
          wait "graph refresh in flight before close" (fun () -> Atomic.get graph_read_started);
        press(node("graph-resident-remove:" ^ Logseq_db_types.Graph_types.Uuid.to_string removed));
        if hold_graph_refresh then (
          wait "close cancels the graph refresh" (fun () -> Atomic.get graph_read_cancelling);
          Alcotest.(check int) "close waits for the refresh terminal" 0 (Atomic.get host_prepared);
          Atomic.set release_graph_terminal true;
          wait "cancelled refresh delivered" (fun () -> !graph_read_cancellations = 1));
        wait "resident removal consumes typed permission" (fun()->Atomic.get host_applied=1);
        Alcotest.(check int) "one actual prepare envelope" 1 (Atomic.get host_prepared);
        Alcotest.(check bool) "other residents stay admitted" true
          ((Atomic.get current).snapshot.resident_graphs=(if scenario=`Remove_current then [second;uuid 3] else [first;uuid 3]));
        if scenario=`Remove_current then
          wait "closing current graph keeps base navigation back to retained graph" (fun()->
            Option.is_none(find "accessibility-identifier" "graph-picker-list"))
        else Alcotest.(check bool) "closing other graph keeps base picker open" true
          (Option.is_some(find "accessibility-identifier" "graph-picker-list"));
        Alcotest.(check bool) "typed removal has no second legacy configure" false
          (List.exists(function Service.Configure_resident_graphs _->true|_->false)(Atomic.get commands))
      | `Current ->
        Alcotest.(check bool) "current marker stays in catalog row" true
          (Option.is_some (find "text" "Current graph"));
        Alcotest.(check bool) "long name is preserved" true (Option.is_some (find "text" long_name));
        Alcotest.(check bool) "opening picker keeps selected graph" true
          ((Atomic.get current).snapshot.selected_graph = Some first)
      | `Close ->
        press (node "graph-picker-close");
        wait "close returns to retained graph" (fun () ->
          Option.is_none (find "accessibility-identifier" "graph-picker-list"));
        wait "closing the picker cancels its pending inspection" (fun () ->
          Atomic.get automatic_inspection_returned && !inspection_terminals = 1);
        consume (hooks.pump ());
        Alcotest.(check bool) "the cancelled inspection never becomes a Timeline sync error" true
          (Option.is_none (find "text" "Worker unavailable"));
        Alcotest.(check bool) "picker never detaches current graph" false
           (List.exists
              (function
                | Service.Return_to_graph_picker -> true
                | _ -> false)
              (Atomic.get commands))
      | `Reordered_open | `Reordered_full ->
        let before=Atomic.get graph_opens in
        press(node ("graph-picker:" ^ Logseq_db_types.Graph_types.Uuid.to_string second));
        wait "early graph state was observed before membership admission" (fun()->Atomic.get early_graph_observed);
        if scenario=`Reordered_full then (
          wait "real worker queue is full during focus" (fun()->Atomic.get refresh_full);
          for _=1 to 4 do consume(hooks.pump()) done;
          Atomic.set release_refresh true);
        wait "focused graph presents even when its initial push preceded membership" (fun()->
          (Atomic.get current).snapshot.selected_graph=Some second && Atomic.get graph_opens>before)
      | `Select ->
        press (node ("graph-picker:" ^ Logseq_db_types.Graph_types.Uuid.to_string second));
        wait "name selection reaches worker" (fun () ->
           List.exists
             (function
               | Service.Focus_resident_graph id -> id = second
               | _ -> false)
             (Atomic.get commands))
      | `Late_graph_cancel ->
        press (node ("graph-picker:" ^ Logseq_db_types.Graph_types.Uuid.to_string second));
        wait "new graph is visible while old cancellation cleanup is held" (fun () ->
          Atomic.get graph_read_cancelling
          && Atomic.get graph_opens >= 2
          && Option.is_some (find "accessibility-label" "Favorites"));
        Alcotest.(check int) "old cancellation has not been delivered yet" 0 !graph_read_cancellations;
        press (Option.get (find "accessibility-label" "Favorites"));
        Atomic.set release_graph_terminal true;
        wait "real old Worker cancellation is delivered after scope switch" (fun () ->
          Atomic.get graph_read_finished && !graph_read_cancellations > 0);
        consume (hooks.pump ());
        Alcotest.(check bool) "selected scope is current" true
          ((Atomic.get current).snapshot.selected_graph = Some second);
        Alcotest.(check bool) "old graph cancellation does not publish a current sync error" true
          (Option.is_none (find "text" "Worker unavailable"))
       | `Delete_menu
       | `Cancel
       | `Confirm
       | `Reopen
       | `Failure_select
       | `Failure_retry
       | `Presence_failure
       | `Refresh_after_presence_failure
       | `During_delete
       | `Terminate_during_delete
       | `Late_presence ->
        let stable_select = node ("graph-picker:" ^ Logseq_db_types.Graph_types.Uuid.to_string second) in
        if scenario = `Failure_select then retained_select := Some stable_select;
        ignore (node ("graph-picker-options:" ^ Logseq_db_types.Graph_types.Uuid.to_string second));
        wait "row action is exposed" (fun () -> Option.is_some (find "text" "Delete local copy"));
        press (node ("graph-picker-delete:" ^ Logseq_db_types.Graph_types.Uuid.to_string second));
        if scenario = `Presence_failure || scenario = `Refresh_after_presence_failure then (
          wait "presence failure is visible" (fun () -> Option.is_some (find "text" "Synthetic presence read failed. Try again."));
          Alcotest.(check int) "one bounded presence request" 1 (Atomic.get inspections);
          if scenario = `Refresh_after_presence_failure then (
            press (node "graph-picker-refresh");
            wait "refresh failure replaces previous local-copy message" (fun () ->
              Option.is_some (find "text" "Synthetic catalog refresh failed. Try again."))))
        else (
        wait "confirm names data loss" (fun () ->
          Hashtbl.fold (fun _ values found -> found || List.exists (fun (_, value) ->
                          match value with
                          | `String text ->
                            String.starts_with ~prefix:"Remove “" text
              && String.contains text '\n' | _ -> false) values) props false);
        Alcotest.(check bool) "requesting confirmation does not delete" false
             (List.exists
                (function
                  | Service.Delete_local_cache _ -> true
                  | _ -> false)
                (Atomic.get commands));
        let expected_inspections = if scenario = `Late_presence then 2 else 1 in
        wait "bounded presence request completes" (fun () -> Atomic.get inspections = expected_inspections);
        for _ = 1 to 8 do consume (hooks.pump ()) done;
        Alcotest.(check int) "rendering never repeats presence IO" expected_inspections (Atomic.get inspections);
        if scenario = `Cancel then (
          press (Option.get (find "text" "Cancel"));
          Alcotest.(check int) "Cancel sends no deletion" 0 (List.length (Atomic.get deletions)))
        else if scenario = `Confirm || scenario = `Reopen || scenario = `Failure_select || scenario=`Failure_retry || during_delete || scenario = `Late_presence then (
          let confirm = Hashtbl.fold (fun id values found ->
            if List.assoc_opt "text" values = Some (`String "Delete local copy")
              && List.assoc_opt "__kind" values <> Some (`String "menu-item")
            then Some id else found) props None |> Option.get in
          press confirm;
          wait "confirmed delete reaches account-scoped worker request" (fun () -> Atomic.get deletions <> []);
          Alcotest.(check int) "confirmed delete prepares one typed owner" 1(Atomic.get host_prepared);
          Alcotest.(check int) "confirmed delete has no legacy second consumer" 0(Atomic.get legacy_deletions);
          let deleted = List.hd (Atomic.get deletions) in
          Alcotest.(check bool) "deletion identity is exact" true
            (deleted.graph_id = second && deleted.account_generation = 1);
          if during_delete then (
            wait "worker publishes deletion in flight" (fun () ->
              (Atomic.get current).snapshot.local_deletion <> None);
            for _ = 1 to 8 do consume (hooks.pump ()) done;
            press (node "graph-picker-close");
            wait "Timeline is reachable while another graph deletes" (fun () ->
              Option.is_some (find "accessibility-label" "Capture"));
            press (Option.get (find "accessibility-label" "Capture"));
            wait "current graph Capture responds during noncurrent deletion" (fun () ->
              Option.is_some (find "accessibility-identifier" "journal-capture-composer"));
            if scenario=`Terminate_during_delete then (
              let packet=Bytes.make 32 '\000' in Bytes.blit_string "LJP2" 0 packet 0 4;
              Bytes.set_uint16_le packet 4 2;Bytes.set_uint16_le packet 6 12;
              hooks.platform_event(Bytes.to_string packet);
              for _=0 to 8 do consume(hooks.pump())done;
              Alcotest.(check int) "in-flight deletion is not a native shutdown ACK" 0 !termination_ready;
              Alcotest.(check int) "stop does not overlap accepted removal owner" 1(Atomic.get host_prepared));
            Atomic.set finish_deletion true;
            wait "noncurrent deletion reaches its terminal" (fun () -> !deletion_terminal);
            if scenario=`Terminate_during_delete then (
              wait "actual delete terminal permits a distinct stop round" (fun()->Atomic.get host_applied=2 && !termination_ready=1);
              Alcotest.(check int) "delete and stop each prepare their own owner round" 2(Atomic.get host_prepared))
            else Alcotest.(check bool) "deletion completion preserves current graph composer" true
              (Option.is_some (find "accessibility-identifier" "journal-capture-composer")))
          else if scenario=`Failure_retry then (
            wait "first actual host failure remains visible" (fun()->Option.is_some(find "text" "Synthetic delete failed. Try again."));
            let first_registration=Atomic.get failed_registration in
            wait "failed permission cleans its binding before a new round" (fun()->
              Atomic.get coordination_registration<>None && Atomic.get coordination_registration<>first_registration);
            for _=0 to 8 do consume(hooks.pump())done;
            press(node("graph-picker-delete:" ^ Logseq_db_types.Graph_types.Uuid.to_string second));
            wait "fresh presence read creates a new explicit confirmation" (fun()->Option.is_some(find "text" "Cancel"));
            let confirm=Hashtbl.fold(fun id values found->
              if List.assoc_opt "text" values=Some(`String "Delete local copy")
                && List.assoc_opt "__kind" values<>Some(`String "menu-item") then Some id else found)props None |> Option.get in
            press confirm;
            wait "fresh explicit deletion succeeds after actual cleanup" (fun()->Atomic.get host_applied=2
              && Option.is_some(find "text" "Download and open"));
            Alcotest.(check int) "fresh permission instead of replaying old consume" 2(Atomic.get host_prepared))
          else if scenario = `Failure_select then (
            wait "delete failure is visible" (fun () -> Option.is_some (find "text" "Synthetic delete failed. Try again."));
               Alcotest.(check bool)
                 "native List retains live interactive row during operation status \
                  changes"
                 false
                 !select_detached;
            press stable_select;
            wait "existing row callback retains its graph after failure" (fun () ->
                 List.exists
                   (function
                     | Service.Focus_resident_graph id -> id = second
                     | _ -> false)
                   (Atomic.get commands)))
          else wait "deleted graph stays available to download" (fun () -> Option.is_some (find "text" "Download and open"));
          if scenario = `Late_presence then (
            Atomic.set release_automatic_inspection true;
            wait "automatic inspection retires" (fun () ->
              Atomic.get automatic_inspection_returned && !inspection_terminals = 2);
            Alcotest.(check bool) "late pre-delete inspection cannot restore Downloaded" true
              (Option.is_some (find "text" "Download and open")));
          if scenario = `Reopen then (
            let switch id =
              let before = Atomic.get graph_opens in
              press (node ("graph-picker:" ^ Logseq_db_types.Graph_types.Uuid.to_string id));
              wait "reopened graph becomes current" (fun () -> (Atomic.get current).snapshot.selected_graph = Some id);
              wait "reopened graph handshake runs" (fun () -> Atomic.get graph_opens > before);
              wait "reopened graph presents timeline" (fun () -> Option.is_none (find "accessibility-identifier" "graph-picker-list")
                && Option.is_some (find "text" "Switch graph"));
              press (Option.get (find "text" "Switch graph"));
              wait "picker returns after reopening" (fun () -> Option.is_some (find "accessibility-identifier" "graph-picker-list")) in
            switch second;
            switch first;
            Alcotest.(check bool) "reopened copy does not keep the stale not-downloaded label" true
              (Option.is_none (find "text" "Download and open")))))
      | `Current_menu ->
        ignore (node ("graph-picker-options:" ^ Logseq_db_types.Graph_types.Uuid.to_string first));
        Alcotest.(check bool) "current protection explains switching first" true
          (Option.is_some (find "text" "Switch graphs first."))))
;;

let test_detail_reconciliation_diagnostics mode =
  let module G = Logseq_db_types.Graph_types in
  let module R = Journal_graph_runtime in
  let module A = Root_state in
  let uuid s = G.Uuid.of_string s |> Result.get_ok in
  let page_id = uuid "f1000000-0000-4000-8000-000000000001" in
  let block_id = uuid "f1000000-0000-4000-9000-000000000001" in
  let fail_clock = ref false in
  let runtime = R.create ~localtime:(fun instant ->
    let tm = Unix.gmtime instant in
    if !fail_clock then {tm with tm_mday=0} else tm) () in
  let calendar = Journal_calendar.Sampler.create ~clock:(fun () -> 1_788_192_000.)
    ~localtime:Unix.gmtime () |> Journal_calendar.Sampler.sample |> Result.get_ok in
  if mode <> `Calendar then R.set_calendar runtime calendar;
  let page : G.page = {uuid=page_id; name="private-page-sentinel"; title="private-page-sentinel";
    kind=Ordinary_page; created_at_ms=1_788_192_000_000L; updated_at_ms=1_788_192_000_000L;
    recycled=false; tags=[]; properties=[]} in
  let block : G.block = {uuid=block_id; title="private-block-sentinel"; parent=page_id;
    page=page_id; order="a"; created_at_ms=1_788_192_000_000L;
    updated_at_ms=1_788_192_000_000L; refs=[]; tags=[]; properties=[];
    reactions=[]; bot_authored=false} in
  let one label = function [x] -> x | _ -> Alcotest.fail label in
  let module W=Journal_worker_coordination.Worker_api in
  let issuer,_,_,session=Coordination_test_fixture.fixture 9900L in
  let module I=(val issuer:Worker_effect_authority.ISSUER)in
  let prepare_step :type a. G.Uuid.t -> a W.query -> a -> unit -> R.output = fun request query value->
    match R.worker_read runtime request with
    |Some(R.Read read)->
      (match Read.query_result_equality query read.query with
       |None->failwith "diagnostics fixture changed query family"
       |Some Read.Refl->
         let budget=W.read_budget session ~maximum_items:read.maximum_items ~maximum_bytes:65536 |>Result.get_ok in
         let operation=W.Query(budget,read.query)in
         let response=match I.request session ~request_id:(W.request_id request)operation|>Result.get_ok with
           |Service.Coordination_query source->Service.Coordination_queried{registration=source.registration;
             owner=source.owner;request_id=source.request_id;answer=Read.For_worker.answer budget read.query(Ok value)}
           |_->assert false in
         match I.reply session ~request_id:(W.request_id request)operation response with
         |Ok(W.Answered(Ok value))->fun()->R.receive_worker_read runtime ~request_id:request(R.Query_result(read.query,value))
         |_->failwith "diagnostics fixture rejected its typed value")
    |_->failwith "diagnostics fixture did not plan a typed read"in
  let step request query value=(prepare_step request query value)()in
  let read = R.submit runtime (Journal_graph_request.Load_detail
    {block_id=G.Uuid.to_string block_id; after=None; limit=32; request_generation=9L})
    |> fun o -> one "root read" o.requests in
  let read = step read (W.Outline_block{uuid=block_id;revision=None})(Worker_pure_data.V2_present_block
    {value={block; task_status=None; rendered_page_title=page.title; tag_titles=[]}; revision="r1"})
    |> fun o -> one "page read" o.requests in
  let read = step read (W.Page{uuid=page_id;revision=None})(Worker_pure_data.V2_present_page{page;revision="p1"})
    |> fun o -> one "children read" o.requests in
  ignore(step read (W.Child_members{parent=block_id;revision=None;after=None})
    (Read.For_worker.children ~parent:block_id ~revision_scope:(Worker_pure_data.V2_children_revision block_id)
      ~scope_revision:"c1" ~items:[] ~next:None));
  let pull = R.reconcile_signal runtime ~request_generation:10L
    (Worker_pure_data.Changes_available { generation="g"; through="p2"})
    |> fun o -> one "changes read" o.requests in
  let output = step pull (W.Changes{generation="g";after=None})
    (Read.For_worker.change_batch ~change_owner:session ~generation:"g" ~from_exclusive:None ~through:"p2" ~next:None
      ~windows:[{id="p2";predecessor="p1";successor="p2";block_uuids=[];page_uuids=[page_id];structure_interests=[]}]) in
  let read = List.find (fun r -> match R.worker_read runtime r with
    | Some(R.Read{query=W.Page _;_}) -> true | _ -> false) output.requests in
  let complete=prepare_step read (W.Page{uuid=page_id;revision=None})(Worker_pure_data.V2_present_page{page;revision="p2"}) in
  if mode=`Projection then fail_clock:=true;
  if mode=`Retired then R.reset runtime;
  let completed=complete() in
  let state = A.create ~graph_generation:7 |> fun s -> A.step s (Capture_edited "retained draft") in
  let apply state = List.fold_left (fun s response -> A.step s (Completed response)) state completed.responses in
  let state = apply state in
  let rows = A.diagnostic_rows state in
  if mode=`Healthy || mode=`Retired then
    Alcotest.(check (list (pair string string))) "no false current issue" [] rows
  else (
    let operation = if mode=`Calendar then "reconcileDetailCalendar" else "reconcileDetail" in
    Alcotest.(check (option string)) "actual producer reaches Diagnostics operation"
      (Some operation) (List.assoc_opt "Operation" rows);
    Alcotest.(check (option string)) "presentation phase" (Some "presentation")
      (List.assoc_opt "Stage" rows);
    Alcotest.(check (option string)) "current graph scope" (Some "graph generation=7")
      (List.assoc_opt "Scope" rows);
    Alcotest.(check (option string)) "specific safe failure reason"
      (Some (if mode=`Calendar then "The host calendar is unavailable, so this detail refresh could not finish."
        else "The entry time could not be converted to a valid local date and time."))
      (List.assoc_opt "Reason" rows);
    Alcotest.(check bool) "usable recovery" true (Option.is_some(List.assoc_opt "Recovery" rows));
    Alcotest.(check bool) "no content" false (List.exists (fun (_,s) -> s=page.title || s=block.title) rows);
    Alcotest.(check (list (pair string string))) "active issue deduplicated" rows
      (A.diagnostic_rows (apply state));
    Alcotest.(check (list (pair string string))) "account change clears issues" []
      (A.diagnostic_rows (A.step state Account_cleared)));
  Alcotest.(check string) "nonfatal completion retains draft" "retained draft"
    (A.capture state |> Option.get |> Journal_capture.source);
  Alcotest.(check int) "duplicate completion remains retired" 0
    (List.length (complete()).responses)
;;

let test_integrity_attention_survives_unrelated_read_success () =
  let module A = Root_state in
  let module G = Logseq_db_types.Graph_types in
  let request_id = G.Uuid.of_string "e1000000-0000-4000-8000-000000000001" |> Result.get_ok in
  let error = Logseq_db_worker.Error.create ~code:Corrupt_storage
    ~message:"Synthetic integrity issue" ~details:[] |> Result.get_ok in
  let failed = A.step (A.create ~graph_generation:7)
    (Completed {payload=Rejected (Worker_failure {operation="applyAuthoritative"; request_id; error})}) in
  let read_success = A.step failed (Completed {payload=Graph_ready}) in
  Alcotest.(check (option string)) "ordinary read cannot resolve integrity attention"
    (Some "Active") (List.assoc_opt "Status" (A.diagnostic_rows read_success));
  let busy = Logseq_db_worker.Error.create ~code:Storage_busy
    ~message:"Synthetic retryable read" ~details:[] |> Result.get_ok in
  let flooded = List.fold_left (fun state _ -> A.step state
    (Completed {payload=Rejected (Worker_failure {operation="read"; request_id; error=busy})}))
    read_success (List.init 40 Fun.id) in
  Alcotest.(check bool) "bounded history retains active integrity evidence" true
    (List.mem ("Reason", "Synthetic integrity issue") (A.diagnostic_rows flooded));
  Alcotest.(check (list (pair string string))) "scope retirement clears diagnostics" []
    (A.diagnostic_rows (A.step flooded Account_cleared))
;;

let test_retired_feed_failure_does_not_publish_diagnostics projection =
  let module R = Journal_graph_runtime in
  let module A = Root_state in
  let runtime = R.create () in
  let output = R.submit runtime (Journal_graph_request.Load_feed
    {cursor=None; day_limit=(if projection then 0 else 7); root_limit = 32; request_generation=9L}) in
  let responses = if projection then output.responses else
    match output.requests with
    | [request] -> (R.fail_request runtime request ~message:"Retired transport failed.").responses
    | _ -> Alcotest.fail "expected admitted feed request" in
  Alcotest.(check int) "real producer emitted one failure" 1 (List.length responses);
  let state = A.create ~graph_generation:7
    |> fun state -> A.step state (Capture_edited "retained draft") in
  let state = A.step state (Graph_replaced {generation=8; graph_id=None}) in
  let state = List.fold_left (fun state response -> A.step state (Completed response)) state responses in
  Alcotest.(check (list (pair string string))) "retired feed cannot create a current issue" []
    (A.diagnostic_rows state)
;;

module Admission_fixture = struct
  module Worker=Logseq_db_worker_lui.Journal_worker
  module Id=Journal_worker_ids.Worker.Request_id
  type t={owner:Journal_worker_admission.t;sent:Service.request list ref;
    refused:(Service.request*Worker.send_result)list ref;results:Worker.send_result list ref}
  let create () =
    let sent=ref [] and refused=ref [] and results=ref [] and next=ref 0L in
    let owner=Journal_worker_admission.create
      ~runtime_epoch:(Journal_worker_ids.Runtime.Epoch.of_int64 1L)
      ~worker_generation:(Journal_worker_ids.Worker.Generation.of_int64 2L)
      ~send:(fun request->sent:=request::!sent;next:=Int64.succ !next;
        match !results with result::rest->results:=rest;result|[]->Worker.Accepted(Id.of_int64 !next))
      ~refused:(fun request result->refused:=(request,result)::!refused) in
    {owner;sent;refused;results}
end

let test_worker_response_routing () =
  let module F = Admission_fixture in
  let module A = Journal_worker_admission in
  let module W = F.Worker in
  let module Ids = Journal_worker_ids in
  let epoch n = Ids.Runtime.Epoch.of_int64 n in
  let generation n = Ids.Worker.Generation.of_int64 n in
  let response ?(runtime = 1L) ?(worker = 2L) n outcome =
    W.Response {runtime_epoch=epoch runtime;worker_generation=generation worker;
      request_id=F.Id.of_int64 n;outcome} in
  let check expected actual = Alcotest.(check bool) "delivery" true (actual=expected) in
  let outcomes = [W.Completed Service.Client_command_completed;
    Failed "owned failure"; Cancelled; Shutdown] in
  List.iter (fun outcome ->
    let f=F.create () in
    check A.Unowned_response (A.receive f.owner (response 99L outcome));
    ignore(A.dispatch f.owner Service.Get_graph_state);
    check A.Registered_response (A.receive f.owner (response 1L outcome));
    check A.Unowned_response (A.receive f.owner (response 1L outcome))) outcomes;
  let f=F.create () in
  ignore(A.dispatch f.owner Service.Get_graph_state);
  ignore(A.dispatch f.owner Service.Get_graph_state);
  check A.Dropped_envelope (A.receive f.owner (response ~runtime:9L 1L (W.Failed "foreign runtime")));
  check A.Dropped_envelope (A.receive f.owner (response ~worker:9L 1L (W.Failed "foreign worker")));
  check A.Registered_response (A.receive f.owner (response 2L W.Cancelled));
  check A.Registered_response (A.receive f.owner (response 1L (W.Completed Service.Client_command_completed)));
  let f=F.create () in
  List.iter (fun refusal -> f.results:=[refusal];
    ignore(A.dispatch f.owner Service.Get_graph_state);
    Alcotest.(check bool) "actual refusal remains visible" true
      (List.hd !(f.refused)=(Service.Get_graph_state,refusal));
    check A.Unowned_response
      (A.receive f.owner (response (Int64.of_int (List.length !(f.sent))) W.Cancelled)))
    [W.Full;Not_ready;Stopping];
  let f=F.create () in
  ignore(A.dispatch f.owner Service.Get_graph_state);
  let terminal runtime = W.Terminal {runtime_epoch=epoch runtime;
    worker_generation=generation 2L;error="terminal"} in
  check A.Broadcast (A.receive f.owner (terminal 1L));
  check A.Dropped_envelope (A.receive f.owner (terminal 9L));
  let push worker = W.Push {runtime_epoch=epoch 1L;worker_generation=generation worker;
    push_sequence=Ids.Worker.Push_sequence.one;topic=Service.invalidation_topic;
    payload=Service.Graph_push (Worker_pure_data.Changes_available {generation="db";through="r1"})} in
  check A.Broadcast (A.receive f.owner (push 2L));
  check A.Dropped_envelope (A.receive f.owner (push 9L));
  check A.Registered_response (A.receive f.owner (response 1L W.Shutdown));
  ()
;;

let composer_test_block () =
  let creation_time =
    Journal_time.create ~instant_unix_ms:1_788_192_000_000L ~local_day:20260901
      ~local_minute_of_day:0 |> Result.get_ok
  in
  Journal_model.create
    ~id:"70000000-0000-4000-a000-000000000001"
    ~page_id:"70000000-0000-4000-b000-000020260901"
    ~journal_day:20260901 ~parent_id:None ~sibling_order:"a"
    ~source:"Parent block" ~task_state:No_status ~child_count:0
    ~creation_time ~revision:"r1"
    ~last_mutation_id:"70000000-0000-4000-9000-000000000001"
  |> Result.get_ok
;;

let composer_test_capture source =
  Result.get_ok (Journal_capture.Test.initial { session_number = 20L; source })
;;

let composer_test_staged ?(file_type = "bin") ?source_identity ?path title =
  let identity = Option.value source_identity ~default:title in
  let path = Option.value path ~default:(Printf.sprintf "/pure-fixture/%s.bin" title) in
  let wire =
    Printf.sprintf
      {|{"action":"picked","selection":{"operation":"70000000-0000-4000-a000-%012x","asset":"70000000-0000-4000-a000-%012x","localMutation":"70000000-0000-4000-a000-%012x","metadataMutation":"70000000-0000-4000-a000-%012x","path":%S,"title":%S,"type":%S,"sourceIdentity":%S}}|}
      (String.length title + 1) (String.length title + 2) (String.length title + 3)
      (String.length title + 4) path title file_type identity
  in
  match Journal_asset_import.decode_event wire with
  | Ok (Journal_asset_import.Picked (staged, _)) -> staged
  | _ -> failwith "synthetic composer attachment was rejected"
;;

let composer_test_locked_capture source =
  composer_test_capture source
  |> fun capture ->
  (Journal_capture.Test.step capture (Add_attachment (composer_test_staged "Recovered attachment"))).next
  |> fun capture -> (Journal_capture.Test.step capture Lock_for_retry).next
  |> fun capture ->
  (Journal_capture.Test.step capture (Fail "The previous save could not be confirmed.")).next
;;

let with_composer_render_ops props f =
  let ops = ref [] in
  let actions = ref [] in
  let backend : Lui_protocol.backend =
    { backend_profile = Lui_protocol.profile IOS SwiftUIHost
    ; apply_batch = (fun batch -> ops := !ops @ batch.Lui_protocol.ops; true)
    }
  in
  let app =
    Lui_app.create_with_extensions backend Journal_lui_native.registry () (fun () () -> ())
      (fun _ _ _ ->
         Journal_view.mount
           (Journal_composer_view.content props ~on_action:(fun action ->
              actions := action :: !actions)))
  in
  Fun.protect
    ~finally:(fun () -> ignore (Lui_app.dispose app))
    (fun () ->
       Alcotest.(check bool) "composer content mounts" true (Lui_app.start app);
       ignore (Lui_app.flush app);
       let node_id identifier =
         List.find_map
           (function
             | Lui_protocol.SetProp (id, AccessibilityIdentifier, StringValue value)
               when value = identifier -> Some id
             | _ -> None)
           !ops
       in
       let enabled identifier =
         match node_id identifier with
         | None -> None
         | Some id ->
           List.find_map
             (function
               | Lui_protocol.SetProp (node, Enabled, BoolValue value) when node = id -> Some value
               | _ -> None)
             !ops
       in
       let strings =
         List.filter_map
           (function
             | Lui_protocol.SetProp (_, _, StringValue text) -> Some text
             | _ -> None)
           !ops
       in
       let press identifier =
         let id = Option.get (node_id identifier) in
         ignore (Lui_app.dispatch_event app (Lui_protocol.Press id));
         ignore (Lui_app.flush app)
       in
       f (!ops, (node_id, enabled, strings, press, actions)))
;;

let with_composer_render props f =
  with_composer_render_ops props (fun (_, view) -> f view)
;;

let composer_creation_time () = Journal_model.creation_time (composer_test_block ())

let test_capture_chain (command : Journal_graph_projection.capture) =
  let module C = Journal_graph_mutation_confirmation.Pure_insertion in
  let module G = Logseq_db_types.Graph_types in
  let block_id = G.Uuid.of_string command.block_id |> Result.get_ok in
  let root : Worker_pure_data.append_node =
    { block_id; title = command.source; task_status = None
    ; bot_page = None; children = Rrbvec.empty }
  in
  C.Test.initial (Capture { command; resolved_status = None; root }) |> Result.get_ok
;;

let test_append_chain (command : Journal_graph_projection.create_child) =
  let module C = Journal_graph_mutation_confirmation.Pure_insertion in
  let module W = Journal_worker_coordination.Worker_api in
  let module G = Logseq_db_types.Graph_types in
  let uuid value = G.Uuid.of_string value |> Result.get_ok in
  let parent = uuid command.parent_block_id and child = uuid command.block_id in
  let page : G.page =
    { uuid = parent; name = "p"; title = "p"; kind = Ordinary_page
    ; created_at_ms = 0L; updated_at_ms = 0L; recycled = false; tags = []; properties = []
    }
  in
  let insert =
    W.Insert_blocks
      { parent
      ; roots = [ Worker_pure_data.{ uuid = child; title = command.source; children = [] } ]
      ; initial_task_status = None
      ; preconditions =
          { blocks = [ parent, command.expected_parent_revision ]
          ; pages = []
          ; scopes = [ Worker_pure_data.V2_children_scope parent, "scope" ]
          }
      }
  in
  C.Test.initial (Create_child { command; page; resolved_status = None; insert })
  |> Result.get_ok
;;

let test_scheduled_chain chain =
  let module C = Journal_graph_mutation_confirmation.Pure_insertion in
  let first = C.Test.step chain (Write_interrupted (0, 1L, "interrupted")) in
  let round =
    match first.effects with
    | [ C.Write (_, round) ] -> round
    | _ -> failwith "test chain did not schedule its first write"
  in
  let second = C.Test.step first.next (Write_interrupted (0, round, "interrupted")) in
  (match C.recovery_status second.next with
   | C.Scheduled _ -> second.next
   | _ -> failwith "test chain did not arm recovery")
;;

let test_paused_chain chain =
  let module C = Journal_graph_mutation_confirmation.Pure_insertion in
  let rec loop remaining state round =
    if remaining = 0
    then failwith "test chain did not reach paused recovery"
    else
      match C.recovery_status state with
      | C.Paused _ -> state
      | C.Idle ->
        let transition = C.Test.step state (Write_interrupted (0, round, "interrupted")) in
        let next_round =
          match transition.effects with
          | [ C.Write (_, round) ] -> round
          | _ -> round
        in
        loop (remaining - 1) transition.next next_round
      | C.Scheduled token ->
        let transition = C.Test.step state (C.Recovery_elapsed token) in
        let next_round =
          match transition.effects with
          | [ C.Write (_, round) ] -> round
          | _ -> failwith "paused chain recovery did not resume its write"
        in
        loop (remaining - 1) transition.next next_round
  in
  loop 64 chain 1L
;;

let test_chain_for_case case chain =
  let module C = Journal_graph_mutation_confirmation.Pure_insertion in
  match case with
  | `Scheduled -> test_scheduled_chain chain
  | `Paused -> test_paused_chain chain
  | `Idle -> chain
  | `Missing -> ignore chain; assert false
;;
let test_retry_message = function
  | `Scheduled -> "Save not confirmed. Retrying automatically."
  | `Paused -> "Save not confirmed. Automatic retries stopped. Choose Retry."
  | `Idle | `Missing ->
    "Save not confirmed. Automatic retries are not scheduled. Choose Retry."
;;

let test_composer_cases : [ `Scheduled | `Paused | `Idle | `Missing ] list =
  [ `Scheduled; `Paused; `Idle; `Missing ]
;;

let test_composer_recovery_controls () =
  let root = composer_test_block () in
  let initial_detail =
    Result.get_ok
      (Journal_detail.Test.initial
         { session_number = 21L; projection = { root; children = { blocks = []; continuation = None } } })
  in
  let creation_time = Journal_model.creation_time root in
  let append_failed () =
    let drafted =
      (Journal_detail.Test.step initial_detail (Edit_child_source "Append failed draft")).next
    in
    let saving, request =
      Journal_detail.admit_child drafted
        ~mutation_id:"70000000-0000-4000-9000-000000000021"
        ~calendar_generation:1L ~block_id:"70000000-0000-4000-a000-000000000021"
        ~sibling_order:"a" ~creation_time
    in
    Alcotest.(check bool) "append admitted" true (Option.is_some request);
    (Journal_detail.Test.step saving
       (Append_failed ("70000000-0000-4000-a000-000000000021", "Append failed"))).next
  in
  let capture_failed () =
    let saving, request =
      Journal_capture.admit_save (composer_test_capture "Capture failed draft")
        ~mutation_id:"70000000-0000-4000-9000-000000000022"
        ~block_id:"70000000-0000-4000-a000-000000000022" ~sibling_order:"a"
        ~calendar_generation:1L ~creation_time
    in
    Alcotest.(check bool) "capture admitted" true (Option.is_some request);
    (Journal_capture.Test.step saving
       (Fail_attempt
          { mutation_id = "70000000-0000-4000-9000-000000000022"
          ; block_id = "70000000-0000-4000-a000-000000000022"
          ; message = "Capture failed"
          })).next
  in
  let props kind capture ?error ?(retry = false) ?(reuse_draft = false)
      ?(image_editing = false) () =
    { Journal_composer_view.kind = kind
    ; capture
    ; saving = Journal_capture.phase capture = Journal_capture.Saving
    ; enabled = true
    ; error
    ; assets = None
    ; bots = None
    ; retry
    ; reuse_draft
    ; image_editing
    }
  in
  let failed_capture = capture_failed () in
  with_composer_render
    (props Capture failed_capture ~error:"Capture failed" ~retry:true ())
    (fun (node_id, enabled, strings, press, actions) ->
       Alcotest.(check bool) "Capture failed exposes Retry" true
         (Option.is_some (node_id "journal-capture-retry"));
       Alcotest.(check (option bool)) "Capture Retry is enabled" (Some true)
         (enabled "journal-capture-retry");
       Alcotest.(check bool) "Capture failed does not expose reuse" false
         (Option.is_some (node_id "journal-capture-reuse-draft"));
       Alcotest.(check bool) "Capture Retry label is visible" true (List.mem "Retry" strings);
       press "journal-capture-retry";
       Alcotest.(check bool) "Capture Retry emits Retry" true
         (match !actions with [Journal_composer_view.Retry] -> true | _ -> false));
  let failed_append = append_failed () in
  let append_capture = Option.get (Journal_detail.child_capture failed_append) in
  with_composer_render
    (props Append append_capture ~error:"Append failed" ~retry:true ())
    (fun (node_id, enabled, strings, press, actions) ->
       Alcotest.(check bool) "Append failed exposes Retry" true
         (Option.is_some (node_id "journal-append-retry"));
       Alcotest.(check (option bool)) "Append Retry is enabled" (Some true)
         (enabled "journal-append-retry");
       Alcotest.(check bool) "Append failed does not expose reuse" false
         (Option.is_some (node_id "journal-append-reuse-draft"));
       Alcotest.(check bool) "Append Retry label is visible" true (List.mem "Retry" strings);
       press "journal-append-retry";
       Alcotest.(check bool) "Append Retry emits Retry" true
         (match !actions with [Journal_composer_view.Retry] -> true | _ -> false));
  with_composer_render
    (props Capture (composer_test_capture "Waiting draft")
       ~error:"Save not confirmed. Retrying automatically." ())
    (fun (node_id, _, strings, _, _) ->
       Alcotest.(check bool) "automatic recovery explains backoff" true
         (List.mem "Save not confirmed. Retrying automatically." strings);
       Alcotest.(check bool) "automatic recovery has no Retry control yet" false
         (Option.is_some (node_id "journal-capture-retry")));
  let restored_capture = composer_test_locked_capture "Restored capture draft" in
  with_composer_render
    (props Capture restored_capture
       ~error:"Restored draft needs action." ~reuse_draft:true ())
    (fun (node_id, enabled, strings, press, actions) ->
       Alcotest.(check bool) "restored draft exposes no retry" false
         (Option.is_some (node_id "journal-capture-retry"));
       Alcotest.(check (option bool)) "restored draft reuse is enabled" (Some true)
         (enabled "journal-capture-reuse-draft");
       Alcotest.(check bool) "restored draft shows reuse instructions" true
         (List.mem "Use as new draft" strings
          && List.mem "Restored draft needs action." strings);
       Alcotest.(check bool) "restored draft is not a destructive discard" false
         (List.mem "Discard draft" strings
          || Option.is_some (node_id "journal-capture-discard-draft"));
       press "journal-capture-reuse-draft";
       Alcotest.(check bool) "restored draft Reuse emits Reuse_draft" true
         (match !actions with [Journal_composer_view.Reuse_draft] -> true | _ -> false))
;;

let test_recovered_composer_reuse () =
  let source = "Recovered draft 中文" in
  let locked = composer_test_locked_capture source in
  Alcotest.(check bool) "loaded draft is reusable" true
    (Journal_capture.can_reuse_interrupted locked);
  Alcotest.(check bool) "loaded draft is locked" false (Journal_capture.can_save locked);
  Alcotest.(check (option string)) "loaded draft does not replay unknown request" None
    (Option.map (fun _ -> "request") (snd (capture_retry_request locked)));
  let edited = (Journal_capture.Test.step locked (Replace_source "Changed")).next in
  Alcotest.(check string) "locked draft text cannot be lost by edit" source
    (Journal_capture.source edited);
  let reused = (Journal_capture.Test.step locked Reuse_interrupted).next in
  Alcotest.(check bool) "reused draft is editable" true (Journal_capture.can_save reused);
  Alcotest.(check bool) "reused draft releases lock" false
    (Journal_capture.retry_identity_locked reused);
  Alcotest.(check string) "reused draft keeps text" source (Journal_capture.source reused);
  Alcotest.(check int) "reused draft keeps attachments" 1
    (List.length (Journal_capture.pending_attachments reused));
  let creation_time = Journal_model.creation_time (composer_test_block ()) in
  let saving, request =
    Journal_capture.admit_save reused
      ~mutation_id:"70000000-0000-4000-9000-000000000031"
      ~block_id:"70000000-0000-4000-a000-000000000031" ~sibling_order:"a"
      ~calendar_generation:1L ~creation_time
  in
  Alcotest.(check bool) "reused draft admits a new attempt explicitly" true
    (Journal_capture.phase saving = Journal_capture.Saving && Option.is_some request);
  (match request with
   | Some (Journal_graph_request.Capture { command; _ }) ->
     Alcotest.(check string) "new attempt keeps recovered text" source command.source
   | _ -> Alcotest.fail "reused Capture did not admit");
  let root = composer_test_block () in
  let initial_detail =
    Result.get_ok
      (Journal_detail.Test.initial
         { session_number = 22L; projection = { root; children = { blocks = []; continuation = None } } })
  in
  let draft = Journal_detail.recover_composer ~parent:(Journal_model.id root) locked in
  let restored = Journal_detail.restore_composer initial_detail draft in
  Alcotest.(check bool) "restored append is locked" false
    (Option.exists Journal_capture.can_save (Journal_detail.child_capture restored));
  Alcotest.(check bool) "restored append offers explicit reuse" true
    (Journal_detail.can_reuse_child_draft restored);
  Alcotest.(check (option string)) "restored append does not retry unknown request" None
    (Option.map (fun _ -> "request") (snd (detail_retry_request restored)));
  let blocked = (Journal_detail.Test.step restored (Edit_child_source "Changed")).next in
  Alcotest.(check string) "restored append edit cannot lose draft" source
    (Option.get (Journal_detail.child_capture blocked) |> Journal_capture.source);
  let reused_detail = (Journal_detail.Test.step restored Reuse_child_draft).next in
  Alcotest.(check bool) "restored append reuse unlocks editing" true
    (Journal_detail.mode reused_detail = Journal_detail.Reading
     && Journal_detail.can_reuse_child_draft reused_detail = false
     && Option.exists Journal_capture.can_save (Journal_detail.child_capture reused_detail));
  Alcotest.(check string) "restored append reuse keeps text" source
    (Option.get (Journal_detail.child_capture reused_detail) |> Journal_capture.source);
  Alcotest.(check int) "restored append reuse keeps attachments" 1
    (Option.get (Journal_detail.child_capture reused_detail)
     |> Journal_capture.pending_attachments |> List.length);
  let re_admitted, request =
    Journal_detail.admit_child reused_detail
      ~mutation_id:"70000000-0000-4000-9000-000000000032"
      ~calendar_generation:1L ~block_id:"70000000-0000-4000-a000-000000000032"
      ~sibling_order:"a" ~creation_time
  in
  Alcotest.(check bool) "restored append admits a new attempt explicitly" true
    (Journal_detail.mode re_admitted = Journal_detail.Saving_child && Option.is_some request);
  (match request with
   | Some (Journal_graph_request.Create_child command) ->
     Alcotest.(check string) "new append keeps recovered text" source command.source
   | _ -> Alcotest.fail "reused Append did not admit");
  let root_state = Root_state.create ~graph_generation:1 in
  let awaiting = Root_state.step root_state (Capture_admitted locked) in
  let reused_root = Root_state.step awaiting Capture_reused in
  let direct = Option.get (Root_state.capture reused_root) in
  Alcotest.(check bool) "Timeline recovered Capture reuses text" true
    (Journal_capture.can_save direct
     && Journal_capture.source direct = source
     && not (Journal_capture.retry_identity_locked direct)
     && List.length (Journal_capture.pending_attachments direct) = 1);
  let interrupted, request =
    (Journal_detail.Test.step initial_detail (Edit_child_source "Interrupted append")).next
    |> fun drafted ->
    Journal_detail.admit_child drafted
      ~mutation_id:"70000000-0000-4000-9000-000000000033"
      ~calendar_generation:1L ~block_id:"70000000-0000-4000-a000-000000000033"
      ~sibling_order:"a" ~creation_time
  in
  let retained =
    Option.get (Journal_detail.retain_composer interrupted)
    |> Journal_detail.interrupt_retained_composer
  in
  let restored_interrupted =
    Journal_detail.restore_composer initial_detail retained
  in
  Alcotest.(check bool) "interrupted retained append does not offer reuse" false
    (Journal_detail.can_reuse_child_draft restored_interrupted);
  Alcotest.(check (option string)) "interrupted retained append retries same request" (Some "same")
    (Option.map (fun actual -> if actual = Option.get request then "same" else "changed")
       (snd (detail_retry_request restored_interrupted)))
;;

let check_composer_action props identifier expected =
  with_composer_render props (fun (node_id, enabled, _, press, actions) ->
    Alcotest.(check bool) "production Retry control is visible" true
      (Option.is_some (node_id identifier));
    Alcotest.(check (option bool)) "production Retry control is enabled" (Some true)
      (enabled identifier);
    press identifier;
    match !actions with
    | [ actual ] -> Alcotest.(check bool) "production Retry action" true (actual = expected)
    | _ -> Alcotest.fail "production Retry control emitted the wrong action")
;;

let test_composer_waiting_recovery () =
  let module Insertion = Journal_graph_mutation_confirmation.Pure_insertion in
  let technical_message =
    Logseq_db_types.Failure_diagnostic.of_source ~operation:"commitLocal"
      ~reason:"persistenceFailed" "SQLite database is locked"
    |> Logseq_db_types.Failure_diagnostic.encode
  in
  List.iter
    (fun case ->
       let expected_message = test_retry_message case in
       let expected_retry = case <> `Scheduled in
       (* Capture waiting response through the production mapping and presenter. *)
       let base = Root_state.create ~graph_generation:1 in
       let edited =
         Root_state.step base (Capture_edited "Production capture recovery")
       in
       let capture = Option.get (Root_state.capture edited) in
       let saving, request =
         Journal_capture.admit_save capture
           ~mutation_id:"70000000-0000-4000-9000-000000000051"
           ~block_id:"70000000-0000-4000-a000-000000000051" ~sibling_order:"a"
           ~calendar_generation:1L ~creation_time:(composer_creation_time ())
       in
       let original = Option.get request in
       let command =
         match original with
         | Journal_graph_request.Capture { command; _ } -> command
         | _ -> Alcotest.fail "production Capture admission lost its command"
       in
       let base_chain = test_capture_chain command in
       let chain =
         if case = `Missing
         then None
         else Some (test_chain_for_case case base_chain)
       in
       let linked =
         match chain with
         | None -> saving
         | Some chain ->
           (Journal_capture.Test.step saving (Retain_capture_chain chain)).next
       in
       let admitted = Root_state.step edited (Capture_admitted linked) in
       let status =
         match chain with
         | None -> None
         | Some chain -> Some (Insertion.recovery_status chain)
       in
       let waiting =
         { Journal_graph_runtime.payload =
             Capture_waiting { command; message = technical_message }
         }
       in
       let resolved = Application.resolve_waiting_response ~recovery_status:status waiting in
       (match case, resolved.payload with
        | `Scheduled, Capture_waiting _ -> ()
        | (`Paused | `Idle | `Missing), Mutation_failed { failure = Projection_failure message; _ } ->
          Alcotest.(check string) "unscheduled wait uses actionable feedback" expected_message message
        | _ -> Alcotest.fail "waiting response recovery mapping lost its shape");
       let state = Root_state.step admitted (Completed resolved) in
       let failed = Option.get (Root_state.capture state) in
       Alcotest.(check bool) "Capture pending command identity is retained" true
         (Journal_capture.pending_command failed = Some command
          && Journal_capture.retained_chain failed = chain);
       let props =
         Option.get
           (Application.capture_composer_props ~enabled:true ~bots:None
              ~camera:None state)
       in
       Alcotest.(check bool) "production Capture Retry visibility follows recovery" true
         (props.retry = expected_retry && props.saving = not expected_retry
          && props.error = Some expected_message
          && props.reuse_draft = false);
       if case = `Scheduled then (
         Alcotest.(check bool) "diagnostic cause remains available" true
           (List.exists
              (fun (name, value) ->
                 name = "Reason"
                 && String.starts_with ~prefix:"The save could not be confirmed. commitLocal"
                      value)
              (Root_state.diagnostic_rows state));
         with_composer_render props (fun (node_id, _, strings, _, _) ->
           Alcotest.(check bool) "scheduled recovery explains automatic retry" true
             (List.mem expected_message strings
              && not (List.mem (test_retry_message `Idle) strings));
           Alcotest.(check bool) "scheduled recovery has no Retry control yet" false
             (Option.is_some (node_id "journal-capture-retry"))))
       else (
         Alcotest.(check bool) "unscheduled wait never promises automatic retry" false
           (List.mem "Save not confirmed. Retrying automatically." [ expected_message ]);
         with_composer_render props (fun (node_id, _, strings, _, _) ->
           Alcotest.(check bool) "unscheduled Capture copy is actionable" true
             (List.mem expected_message strings
              && not (List.mem "Save not confirmed. Retrying automatically." strings));
           Alcotest.(check bool) "unscheduled Capture exposes Retry" true
             (Option.is_some (node_id "journal-capture-retry")));
         check_composer_action props "journal-capture-retry" Journal_composer_view.Retry;
         let retrying, retried = capture_retry_request failed in
         Alcotest.(check bool) "Capture Retry preserves same pending identity" true
           (retried = Some original
            && Journal_capture.pending_command retrying = Some command
            && Journal_capture.source retrying = Journal_capture.source failed
            && Journal_capture.phase retrying = Journal_capture.Saving
            && Journal_capture.retry_identity_locked retrying
            && Journal_capture.retained_chain retrying = chain));
       (* Append waiting response through the same production mapping and presenter. *)
       let root = composer_test_block () in
       let routes = Result.get_ok (Journal_routes.Test.initial ()) in
       let target = Journal_routes.prepare_open routes ~block_id:(Journal_model.id root) in
       let routes = (Journal_routes.Test.step routes (Open_detail (target, 1L))).next in
       let routes =
         (Journal_routes.Test.step routes
            (Detail_loaded (1L, { root; children = { blocks = []; continuation = None } }))).next
       in
       let detail = Option.get (Journal_routes.detail routes) in
       let drafted =
         (Journal_detail.Test.step detail (Edit_child_source "Production append recovery")).next
       in
       let saving, request =
         Journal_detail.admit_child drafted
           ~mutation_id:"70000000-0000-4000-9000-000000000052"
           ~calendar_generation:1L ~block_id:"70000000-0000-4000-a000-000000000052"
           ~sibling_order:"a" ~creation_time:(composer_creation_time ())
       in
       let original = Option.get request in
       let command =
         match original with
         | Journal_graph_request.Create_child command -> command
         | _ -> Alcotest.fail "production Append admission lost its command"
       in
       let routes =
         (Journal_routes.Test.step routes (Update_detail { entry_id = None; detail = saving })).next
       in
       let base_chain = test_append_chain command in
       let chain =
         if case = `Missing
         then None
         else Some (test_chain_for_case case base_chain)
       in
       let routes =
         match chain with
         | None -> routes
         | Some chain ->
           (Journal_routes.Test.step routes (Retain_child_chain (command, chain))).next
       in
       let status =
         match chain with
         | None -> None
         | Some chain -> Some (Insertion.recovery_status chain)
       in
       let waiting =
         { Journal_graph_runtime.payload = Child_waiting { command; message = "waiting" } }
       in
       let resolved = Application.resolve_waiting_response ~recovery_status:status waiting in
       let routes = Application.apply_child_composer_response routes resolved in
       let props =
         Option.get
           (Application.append_composer_props ~enabled:true ~composer_error:None
              ~camera:None routes)
       in
       let detail = Option.get (Journal_routes.detail routes) in
       Alcotest.(check bool) "Append pending request identity is retained" true
         (Journal_detail.has_child_request detail command
          && Journal_detail.child_chain detail ~command = chain);
       Alcotest.(check bool) "production Append Retry visibility follows recovery" true
         (props.retry = expected_retry && props.saving = not expected_retry
          && props.error = Some expected_message
          && props.reuse_draft = false);
       if case = `Scheduled then (
         with_composer_render props (fun (node_id, _, strings, _, _) ->
           Alcotest.(check bool) "scheduled Append explains automatic retry" true
             (List.mem expected_message strings
              && not (List.mem (test_retry_message `Idle) strings));
           Alcotest.(check bool) "scheduled Append has no Retry control yet" false
             (Option.is_some (node_id "journal-append-retry"))))
       else (
         with_composer_render props (fun (node_id, _, strings, _, _) ->
           Alcotest.(check bool) "unscheduled Append copy is actionable" true
             (List.mem expected_message strings
              && not (List.mem "Save not confirmed. Retrying automatically." strings));
           Alcotest.(check bool) "unscheduled Append exposes Retry" true
             (Option.is_some (node_id "journal-append-retry")));
         check_composer_action props "journal-append-retry" Journal_composer_view.Retry;
         let retrying, retried = detail_retry_request detail in
         Alcotest.(check bool) "Append Retry preserves same pending identity" true
           (retried = Some original
            && Journal_detail.mode retrying = Journal_detail.Saving_child
            && Journal_detail.has_child_request retrying command
            && Journal_detail.child_chain retrying ~command = chain
            && Option.exists
                 (fun capture -> Journal_capture.source capture = command.source)
                 (Journal_detail.child_capture retrying))))
    test_composer_cases
;;

let test_paused_reopen_does_not_auto_resume () =
  let module Insertion = Journal_graph_mutation_confirmation.Pure_insertion in
  let root = composer_test_block () in
  let initial_routes = Result.get_ok (Journal_routes.Test.initial ()) in
  let target = Journal_routes.prepare_open initial_routes ~block_id:(Journal_model.id root) in
  let opened = (Journal_routes.Test.step initial_routes (Open_detail (target, 1L))).next in
  let loaded_routes =
    (Journal_routes.Test.step opened
       (Detail_loaded (1L, { root; children = { blocks = []; continuation = None } }))).next
  in
  let make_routes ~mutation_id ~block_id =
    let detail = Option.get (Journal_routes.detail loaded_routes) in
    let drafted =
      (Journal_detail.Test.step detail
         (Edit_child_source ("Recovery draft " ^ block_id))).next
    in
    let saving, request =
      Journal_detail.admit_child drafted ~mutation_id ~calendar_generation:1L ~block_id
        ~sibling_order:"a" ~creation_time:(composer_creation_time ())
    in
    let original = Option.get request in
    let command =
      match original with
      | Journal_graph_request.Create_child command -> command
      | _ -> Alcotest.fail "production Append admission lost its command"
    in
    let routes =
      (Journal_routes.Test.step loaded_routes
         (Update_detail { entry_id = None; detail = saving })).next
    in
    routes, command, original
  in
  let mark_failed routes ~block_id ~message =
    (Journal_routes.Test.step routes (Child_failed { block_id; message })).next
  in
  let check_manual_append_retry ~block_id ~mutation_id ~paused =
    let runtime = Journal_graph_runtime.create () in
    let routes, command, original =
      make_routes ~mutation_id ~block_id
    in
    let base_chain = test_append_chain command in
    let chain =
      if paused then test_paused_chain base_chain else test_scheduled_chain base_chain
    in
    let routes =
      (Journal_routes.Test.step routes (Retain_child_chain (command, chain))).next
    in
    let routes = mark_failed routes ~block_id ~message:"Save interrupted." in
    let candidates = Application.resumable_children ~runtime routes in
    if paused then
      Alcotest.(check int) "paused Append is excluded from automatic reopen resume" 0
        (Rrbvec.length candidates)
    else
      Alcotest.(check bool) "non-paused Append remains eligible for automatic resume" true
        (Rrbvec.length candidates = 1
         && (let current, _ = Rrbvec.nth candidates 0 in current = command));
    if paused then
      let detail = Option.get (Journal_routes.detail routes) in
      let retrying, retried = detail_retry_request detail in
      Alcotest.(check bool) "manual paused Append Retry keeps same identity" true
        (retried = Some original
         && Journal_detail.mode retrying = Journal_detail.Saving_child
         && Journal_detail.has_child_request retrying command);
      let retained = Journal_detail.child_chain retrying ~command in
      let output =
        Journal_graph_runtime.submit ?child_chain:retained runtime original
      in
      Alcotest.(check bool) "manual paused Append Retry submits original chain" true
        (output.requests <> []
         && Journal_graph_runtime.child_recovery_status runtime ~command <> None);
      match Journal_graph_runtime.child_recovery_status runtime ~command with
      | Some (Insertion.Paused _) ->
        Alcotest.fail "manual Append Retry left the chain paused"
      | Some Insertion.Idle | Some (Insertion.Scheduled _) | None -> ()
  in
  let make_capture ~mutation_id ~block_id =
    let base = Root_state.create ~graph_generation:1 in
    let edited =
      Root_state.step base (Capture_edited ("Recovery capture " ^ block_id))
    in
    let capture = Option.get (Root_state.capture edited) in
    let saving, request =
      Journal_capture.admit_save capture ~mutation_id ~block_id ~sibling_order:"a"
        ~calendar_generation:1L ~creation_time:(composer_creation_time ())
    in
    let original = Option.get request in
    let command =
      match original with
      | Journal_graph_request.Capture { command; _ } -> command
      | _ -> Alcotest.fail "production Capture admission lost its command"
    in
    edited, saving, command, original
  in
  let check_capture ~paused =
    let runtime = Journal_graph_runtime.create () in
    let mutation_id = "70000000-0000-4000-9000-000000000061"
    and block_id = "70000000-0000-4000-a000-000000000061" in
    let edited, saving, command, original =
      make_capture ~mutation_id ~block_id
    in
    let base_chain = test_capture_chain command in
    let chain =
      if paused then test_paused_chain base_chain else test_scheduled_chain base_chain
    in
    let linked = (Journal_capture.Test.step saving (Retain_capture_chain chain)).next in
    let failed =
      (Journal_capture.Test.step linked (Fail "Save was interrupted.")).next
    in
    let admitted = Root_state.step edited (Capture_admitted failed) in
    let state =
      if paused then
        Root_state.step admitted
          (Completed
             (Application.resolve_waiting_response
                ~recovery_status:(Some (Insertion.recovery_status chain))
                { Journal_graph_runtime.payload =
                    Capture_waiting { command; message = "waiting" }
                }))
      else admitted
    in
    let current = Option.get (Root_state.capture state) in
    let resume = Application.resumable_capture ~runtime current in
    if paused then
      Alcotest.(check bool) "paused Capture is excluded from automatic reopen resume" true
        (resume = None
         && Journal_capture.pending_command current = Some command
         && Journal_capture.retained_chain current = Some chain)
    else
      Alcotest.(check bool) "non-paused Capture remains eligible for automatic resume" true
        (resume = Some command);
    if paused then (
      let retrying, retried = capture_retry_request current in
      Alcotest.(check bool) "manual paused Capture Retry keeps same identity" true
        (retried = Some original
         && Journal_capture.pending_command retrying = Some command
         && Journal_capture.retained_chain retrying = Some chain);
      let output =
        Journal_graph_runtime.submit
          ?capture_chain:(Journal_capture.retained_chain retrying) runtime original
      in
      Alcotest.(check bool) "manual paused Capture Retry submits original chain" true
        (output.requests <> []
         && Journal_graph_runtime.capture_chain runtime ~command <> None);
      match Journal_graph_runtime.capture_recovery_status runtime ~command with
      | Some (Insertion.Paused _) ->
        Alcotest.fail "manual Capture Retry left the chain paused"
      | Some Insertion.Idle | Some (Insertion.Scheduled _) | None -> ())
  in
  check_capture ~paused:true;
  check_capture ~paused:false;
  check_manual_append_retry ~block_id:"70000000-0000-4000-a000-000000000062"
    ~mutation_id:"70000000-0000-4000-9000-000000000062" ~paused:true;
  check_manual_append_retry ~block_id:"70000000-0000-4000-a000-000000000064"
    ~mutation_id:"70000000-0000-4000-9000-000000000064" ~paused:false
;;

let test_attachment_saving_ownership () =
  let root1 = composer_test_block () in
  let root2 =
    Journal_model.create
      ~id:"70000000-0000-4000-a000-000000000002"
      ~page_id:(Journal_model.page_id root1)
      ~journal_day:20260901 ~parent_id:None ~sibling_order:"b"
      ~source:"Other parent" ~task_state:Journal_model.No_status ~child_count:0
      ~creation_time:(Journal_model.creation_time root1) ~revision:"r1"
      ~last_mutation_id:"70000000-0000-4000-9000-000000000003"
    |> Result.get_ok
  in
  let load routes ~root ~generation =
    let target = Journal_routes.prepare_open routes ~block_id:(Journal_model.id root) in
    let routes = (Journal_routes.Test.step routes (Open_detail (target, generation))).next in
    (Journal_routes.Test.step routes
       (Detail_loaded
          (generation, { root; children = { blocks = []; continuation = None } }))).next
  in
  let attach detail =
    let detail =
      (Journal_detail.Test.step detail (Edit_child_source "Attachment draft")).next
    in
    let capture = Option.get (Journal_detail.child_capture detail) in
    let capture =
      (Journal_capture.Test.step capture
         (Add_attachment (composer_test_staged "Draft attachment"))).next
    in
    Journal_detail.map_child_capture detail ~f:(fun _ -> capture)
  in
  let admit detail ~mutation_id ~block_id =
    let saving, request =
      Journal_detail.admit_child detail ~mutation_id ~calendar_generation:1L ~block_id
        ~sibling_order:"a" ~creation_time:(composer_creation_time ())
    in
    let command =
      match Option.get request with
      | Journal_graph_request.Create_child command -> command
      | _ -> Alcotest.fail "child admission lost its command"
    in
    saving, command
  in
  let attached_routes =
    let routes = load (Result.get_ok (Journal_routes.Test.initial ())) ~root:root1 ~generation:1L in
    let detail = attach (Option.get (Journal_routes.detail routes)) in
    let saving, command =
      admit detail ~mutation_id:"70000000-0000-4000-9000-000000000071"
        ~block_id:"70000000-0000-4000-a000-000000000071"
    in
    let routes = (Journal_routes.Test.step routes (Update_detail { entry_id = None; detail = saving })).next in
    routes, command
  in
  let routes, command = attached_routes in
  Alcotest.(check bool) "saving attachment command is owned by its exact request" true
    (Journal_routes.child_attachment_saving routes command);
  let retained = (Journal_routes.Test.step routes Back).next in
  Alcotest.(check bool) "retained offscreen draft still owns the exact attachment save" true
    (Journal_routes.pending_attachments retained <> []
     && Journal_routes.child_attachment_saving retained command);
  let failed =
    (Journal_routes.Test.step routes (Child_failed { block_id = command.block_id; message = "Interrupted." })).next
  in
  Alcotest.(check bool) "failed child attachment save is excluded" false
    (Journal_routes.child_attachment_saving failed command);
  let mixed =
    let routes = load (Result.get_ok (Journal_routes.Test.initial ())) ~root:root1 ~generation:1L in
    let detail = attach (Option.get (Journal_routes.detail routes)) in
    let routes = (Journal_routes.Test.step routes (Update_detail { entry_id = None; detail })).next in
    let routes = load routes ~root:root2 ~generation:2L in
    let detail = Option.get (Journal_routes.detail routes) in
    let detail = (Journal_detail.Test.step detail (Edit_child_source "Plain save")).next in
    let saving, command =
      admit detail ~mutation_id:"70000000-0000-4000-9000-000000000072"
        ~block_id:"70000000-0000-4000-a000-000000000072"
    in
    let routes = (Journal_routes.Test.step routes (Update_detail { entry_id = None; detail = saving })).next in
    routes, command
  in
  let mixed_routes, plain_command = mixed in
  Alcotest.(check bool) "unrelated attachment draft exists on the route state" true
    (Journal_routes.pending_attachments mixed_routes <> []);
  Alcotest.(check bool) "unrelated attachment draft does not associate with another save" false
    (Journal_routes.child_attachment_saving mixed_routes plain_command)
;;

let test_detail_composer_launcher_hidden () =
  let root = composer_test_block () in
  let detail =
    Result.get_ok
      (Journal_detail.Test.initial
         { session_number = 23L; projection = { root; children = { blocks = []; continuation = None } } })
  in
  let noop = Journal_view.Event.Handler.create (fun _ -> ()) in
  let props ~platform composer_open : Journal_detail_view.props =
    { content = Journal_detail_view.Ready detail
    ; scope = "detail-launcher"
    ; enabled = true
    ; copy_enabled = true
    ; copy_feedback = None
    ; import_request = Journal_asset_import.staged_request ~id:0 ~source:Files ~max_selections:9 ()
    ; import_completion = None
    ; render_title = (fun title -> Journal_model.Title.render title)
    ; status_name = (fun _ -> "No status")
    ; platform
    ; composer_open
    }
  in
  let build ~platform composer_open _state =
    Journal_detail_view.view (props ~platform composer_open)
      ~render_media:(fun ~known_images:_ ~title:_ ~root:_ child -> child)
      ~on_scroll_completed:noop ~on_action:(fun _ -> ())
    |> Journal_view.View.Body.Private.to_widget
  in
  let bar payloads =
    Hashtbl.fold
      (fun _ json found ->
         if Yojson.Safe.Util.member "mode" json = `String "detail-bottom-bar"
         then Some json else found)
      payloads None
  in
  with_chrome_payloads () (build ~platform:"ios" false) (fun _ payloads ->
    let json = Option.get (bar payloads) in
    let open Yojson.Safe.Util in
    Alcotest.(check bool) "launcher is available before composer opens" true
      (member "controls" json = `Bool true
       && member "captureAvailable" json = `Bool true
       && member "visible" json = `Bool true));
  with_chrome_payloads () (build ~platform:"ios" true) (fun _ payloads ->
    let json = Option.get (bar payloads) in
    let open Yojson.Safe.Util in
    Alcotest.(check bool) "launcher and scroll controls hide while composer open" true
      (member "controls" json = `Bool true
       && member "captureAvailable" json = `Bool false
       && member "visible" json = `Bool false));
  ignore (build ~platform:"ios" false ());
  let ops_for ~platform composer_open =
    let ops = ref [] in
    let backend : Lui_protocol.backend =
      { backend_profile = Lui_protocol.profile IOS SwiftUIHost
      ; apply_batch = (fun batch -> ops := !ops @ batch.Lui_protocol.ops; true)
      }
    in
    let app =
      Lui_app.create_with_extensions backend Journal_lui_native.registry () (fun () () -> ())
        (fun _ _ _ -> Journal_view.mount (build ~platform composer_open ()))
    in
    Fun.protect
      ~finally:(fun () -> ignore (Lui_app.dispose app))
      (fun () ->
         Alcotest.(check bool) "detail view mounts" true (Lui_app.start app);
         ignore (Lui_app.flush app);
         !ops)
  in
  let has_launcher ops =
    List.exists
      (function
        | Lui_protocol.SetProp (_, AccessibilityIdentifier, StringValue value)
          when value = "journal-detail-capture-open" -> true
        | _ -> false)
      ops
  in
  Alcotest.(check bool) "fallback launcher present when closed" true
    (has_launcher (ops_for ~platform:"macos" false));
  Alcotest.(check bool) "fallback launcher hidden while composer open" false
    (has_launcher (ops_for ~platform:"macos" true))
;;

let test_asset_only_retry_controls () =
  let staged = composer_test_staged "Single asset" in
  let attached () =
    composer_test_capture ""
    |> fun capture -> (Journal_capture.Test.step capture (Add_attachment staged)).next
  in
  let creation_time = Journal_model.creation_time (composer_test_block ()) in
  let saving = Journal_capture.admit_asset_save (attached ()) ~creation_time in
  let import = Option.get (Journal_capture.asset_import saving) in
  let operation = Logseq_db_types.Graph_types.Uuid.to_string import.operation in
  let failed definitive =
    (Journal_capture.Test.step saving
       (Asset_failed { operation; message = "Import failed"; definitive })).next
  in
  List.iter
    (fun definitive ->
       let capture = failed definitive in
       let state =
         Root_state.step (Root_state.create ~graph_generation:1) (Capture_admitted capture)
       in
       let props =
         Option.get
           (Application.capture_composer_props ~enabled:true ~bots:None
              ~camera:None state)
       in
       Alcotest.(check bool) "asset-only Capture exposes Retry" true props.retry;
       Alcotest.(check bool) "live asset failure never exposes reuse" false
         props.reuse_draft;
       with_composer_render props (fun (node_id, enabled, _, press, actions) ->
         Alcotest.(check bool) "rendered Capture Retry control exists" true
           (Option.is_some (node_id "journal-capture-retry"));
         Alcotest.(check (option bool)) "rendered Capture Retry enabled" (Some true)
           (enabled "journal-capture-retry");
         Alcotest.(check (option bool)) "rendered frozen Task control is disabled"
           (Some false) (enabled "journal-capture-task");
         press "journal-capture-retry";
         Alcotest.(check bool) "rendered Retry emits Retry"
           true
           (match !actions with [Journal_composer_view.Retry] -> true | _ -> false));
       let retrying, retried = Journal_capture.retry_attempt capture in
       let same_import =
         match retried with
         | Some (Journal_capture.Retry_asset next) -> next = import
         | _ -> false
       in
       Alcotest.(check bool) "asset retry retains exact identity and returns Saving"
         true
         (same_import && Journal_capture.phase retrying = Journal_capture.Saving);
       Alcotest.(check bool) "live asset failure stays locked while Worker may own it"
         false
         (Journal_capture.can_reuse_interrupted capture))
    [ false; true ];
  (* Detail control through the production presenter. *)
  let root = composer_test_block () in
  let routes = Result.get_ok (Journal_routes.Test.initial ()) in
  let target = Journal_routes.prepare_open routes ~block_id:(Journal_model.id root) in
  let routes = (Journal_routes.Test.step routes (Open_detail (target, 1L))).next in
  let routes =
    (Journal_routes.Test.step routes
       (Detail_loaded
          (1L, { root; children = { blocks = []; continuation = None } }))).next
  in
  let detail = Option.get (Journal_routes.detail routes) in
  let detail = (Journal_detail.step detail (Edit_child_source "")).next in
  let detail =
    List.fold_left
      (fun detail staged ->
         Journal_detail.map_child_capture detail ~f:(fun capture ->
           (Journal_capture.step capture (Add_attachment staged)).next))
      detail [ staged ]
  in
  let saving_detail, _, _ = Journal_detail.admit_asset_child detail in
  let import_detail = Option.get (Journal_detail.asset_import saving_detail) in
  let operation_detail =
    Logseq_db_types.Graph_types.Uuid.to_string import_detail.operation
  in
  let failed_detail =
    (Journal_detail.step saving_detail
       (Asset_failed { operation = operation_detail; message = "Import failed"; definitive = true })).next
  in
  let routes =
    (Journal_routes.Test.step routes (Update_detail { entry_id = None; detail = failed_detail })).next
  in
  let props =
    Option.get
      (Application.append_composer_props ~enabled:true ~composer_error:None ~camera:None routes)
  in
  Alcotest.(check bool) "asset-only Append exposes Retry without live reuse" true
    (props.retry && not props.reuse_draft);
  with_composer_render props (fun (node_id, enabled, _, press, actions) ->
    Alcotest.(check bool) "rendered Append Retry control exists" true
      (Option.is_some (node_id "journal-append-retry"));
    Alcotest.(check (option bool)) "rendered Append Retry enabled" (Some true)
      (enabled "journal-append-retry");
    Alcotest.(check (option bool)) "rendered frozen Append Task control is disabled"
      (Some false) (enabled "journal-append-task");
    press "journal-append-retry";
    Alcotest.(check bool) "rendered Append Retry emits Retry" true
      (match !actions with [Journal_composer_view.Retry] -> true | _ -> false));
  let retrying, retried = Journal_detail.retry_attempt failed_detail in
  Alcotest.(check bool) "Detail asset retry preserves identity and returns Saving"
    true
    (match retried with
     | Some (Journal_detail.Retry_import next) ->
       next = import_detail
       && Journal_detail.mode retrying = Journal_detail.Saving_child
     | _ -> false);
  (* Task controls stay locked while an asset attempt is frozen. *)
  let toggle =
    (Journal_detail.step failed_detail
       (Set_child_task Journal_model.Default_status)).next
  in
  Alcotest.(check bool) "task edit cannot change a frozen asset attempt" true
    (match Journal_detail.child_capture toggle with
     | Some capture ->
       Journal_detail.mode toggle = Journal_detail.mode failed_detail
       && Journal_capture.task_state capture = Journal_model.No_status
       && Journal_capture.asset_import capture = Some import_detail
     | None -> false)
;;

let test_capture_editable_image_card () =
  let image =
    composer_test_staged ~file_type:"png" ~source_identity:"photos:asset-1"
      ~path:"/pure-fixture/photo.png" "photo.png"
  in
  let token = Journal_asset_import.staged_token image in
  let attached =
    composer_test_capture ""
    |> fun capture -> (Journal_capture.Test.step capture (Add_attachment image)).next
  in
  let props ?(kind = Journal_composer_view.Capture) ?(enabled = true)
      ?(image_editing = true) ?(assets = Some { Journal_composer_view.camera = true })
      capture =
    { Journal_composer_view.kind
    ; capture
    ; saving = Journal_capture.phase capture = Journal_capture.Saving
    ; enabled
    ; error = None
    ; assets
    ; bots = None
    ; retry = false
    ; reuse_draft = false
    ; image_editing
    }
  in
  let container = "composer-attachment:" ^ token in
  let edit = "composer-attachment-edit:" ^ token in
  let remove = "composer-attachment-remove:" ^ token in
  let node_kind ops id =
    List.find_map
      (function
        | Lui_protocol.CreateNode (node, kind) when node = id -> Some kind
        | _ -> None)
      ops
  in
  let prop ops id property =
    List.find_map
      (function
        | Lui_protocol.SetProp (node, key, value) when node = id && key = property ->
          Some value
        | _ -> None)
      ops
  in
  with_composer_render_ops (props attached) (fun (ops, (node_id, enabled, strings, press, actions)) ->
      Alcotest.(check bool) "120pt card identifier preserved" true
        (Option.is_some (node_id container));
      Alcotest.(check bool) "edit target exists on editable image" true
        (Option.is_some (node_id edit));
      Alcotest.(check bool) "edit label exposes action" true (List.mem "Edit photo.png" strings);
      Alcotest.(check bool) "remove target exists" true (Option.is_some (node_id remove));
      Alcotest.(check (option bool)) "remove target enabled" (Some true) (enabled remove);
      let edit_id = Option.get (node_id edit) in
      let remove_id = Option.get (node_id remove) in
      Alcotest.(check bool) "edit is a bounded native button" true
        (node_kind ops edit_id = Some Lui_protocol.Button
         && prop ops edit_id Lui_protocol.WidthValue = Some (Lui_protocol.IntValue 120)
         && prop ops edit_id Lui_protocol.HeightValue = Some (Lui_protocol.IntValue 120)
         && prop ops edit_id Lui_protocol.AccessibilityLabel
            = Some (Lui_protocol.StringValue "Edit photo.png"));
      Alcotest.(check bool) "remove is a 44pt native button" true
        (node_kind ops remove_id = Some Lui_protocol.Button
         && prop ops remove_id Lui_protocol.WidthValue = Some (Lui_protocol.IntValue 44)
         && prop ops remove_id Lui_protocol.HeightValue = Some (Lui_protocol.IntValue 44));
      let image_ids =
        List.filter_map
          (function
            | Lui_protocol.CreateNode (node, Lui_protocol.FileImage) -> Some node
            | _ -> None)
          ops
      in
      Alcotest.(check bool) "preview image is contained by aspect fit" true
        (image_ids <> []
         && List.for_all
              (fun id ->
                 prop ops id Lui_protocol.ImageFitValue
                 = Some (Lui_protocol.StringValue "fit")
                 && prop ops id Lui_protocol.WidthValue = Some (Lui_protocol.IntValue 120)
                 && prop ops id Lui_protocol.HeightValue = Some (Lui_protocol.IntValue 120))
              image_ids);
      List.iter
        (fun id ->
           Alcotest.(check bool) "preview image is decorative" false
             (List.exists
                (function
                  | Lui_protocol.SetProp (node, Lui_protocol.PressEnabled, _) when node = id -> true
                  | Lui_protocol.SetProp (node, Lui_protocol.AccessibilityLabel, _) when node = id -> true
                  | _ -> false)
                ops))
        image_ids;
      press edit;
      Alcotest.(check bool) "edit press emits Edit_attachment" true
        (match !actions with [ Journal_composer_view.Edit_attachment key ] -> key = token | _ -> false);
      actions := [];
      press remove;
      Alcotest.(check bool) "remove press still emits Remove_attachment" true
        (match !actions with [ Journal_composer_view.Remove_attachment key ] -> key = token | _ -> false));
  let check_locked_editable label p =
    with_composer_render_ops p (fun (ops, (node_id, enabled, strings, press, actions)) ->
        Alcotest.(check bool) (label ^ " keeps preview card identifier") true
          (Option.is_some (node_id container));
        Alcotest.(check bool) (label ^ " has no fake edit target") false
          (Option.is_some (node_id edit));
        Alcotest.(check bool) (label ^ " has no Edit label") false
          (List.mem "Edit photo.png" strings);
        Alcotest.(check (option bool)) (label ^ " keeps disabled remove") (Some false)
          (enabled remove);
        Alcotest.(check bool) (label ^ " keeps prior read-only preview label") true
          (List.mem "Preview photo.png" strings);
        let image_ids =
          List.filter_map
            (function
              | Lui_protocol.CreateNode (node, Lui_protocol.FileImage) -> Some node
              | _ -> None)
            ops
        in
        Alcotest.(check bool) (label ^ " preview keeps its tappable enlargement target") true
          (image_ids <> []
           && List.for_all
                (fun id ->
                   prop ops id Lui_protocol.PressEnabled = Some (Lui_protocol.BoolValue true)
                   && prop ops id Lui_protocol.AccessibilityLabel
                      = Some (Lui_protocol.StringValue "Preview photo.png"))
                image_ids);
        press remove;
        Alcotest.(check bool) (label ^ " disabled remove ignores press") true (!actions = []))
  in
  check_locked_editable "write-disabled" (props ~enabled:false attached);
  let locked = (Journal_capture.Test.step attached Lock_for_retry).next in
  check_locked_editable "retry-locked" (props locked);
  let check_locked label p =
    with_composer_render p (fun (node_id, _, strings, _, _) ->
        Alcotest.(check bool) (label ^ " keeps locked attachment identifier") true
          (Option.is_some (node_id container));
        Alcotest.(check bool) (label ^ " has no editable target") false
          (Option.is_some (node_id edit));
        Alcotest.(check bool) (label ^ " keeps preview label") true
          (List.mem "Preview photo.png" strings))
  in
  check_locked "Append" (props ~kind:Journal_composer_view.Append ~image_editing:false attached);
  check_locked "macOS Capture"
    (props ~image_editing:false ~assets:(Some { Journal_composer_view.camera = false }) attached);
  let document =
    composer_test_staged ~file_type:"pdf" ~source_identity:"photos:document"
      ~path:"/pure-fixture/document.pdf" "document.pdf"
  in
  let with_document =
    composer_test_capture ""
    |> fun capture -> (Journal_capture.Test.step capture (Add_attachment document)).next
  in
  with_composer_render (props with_document)
    (fun (node_id, _, strings, _, _) ->
       let token = Journal_asset_import.staged_token document in
       Alcotest.(check bool) "document keeps locked attachment" true
         (Option.is_some (node_id ("composer-attachment:" ^ token)));
       Alcotest.(check bool) "document has no edit target" false
         (Option.is_some (node_id ("composer-attachment-edit:" ^ token)));
       Alcotest.(check bool) "document keeps preview label" true
         (List.mem "Preview document.pdf" strings));
  (* Adjacent cards each keep bounded action targets and address their own
     ordered token. The landscape/portrait pair mirrors the two-card removal
     regression where an inflated edit frame intercepted the first remove. *)
  let second =
    composer_test_staged ~file_type:"jpg" ~source_identity:"camera:asset-2"
      ~path:"/pure-fixture/landscape.jpg" "landscape.jpg"
  in
  let two =
    attached |> fun capture -> (Journal_capture.Test.step capture (Add_attachment second)).next
  in
  let second_token = Journal_asset_import.staged_token second in
  with_composer_render_ops (props two)
    (fun (ops, (node_id, _, _, press, actions)) ->
       let image_ids =
         List.filter_map
           (function
             | Lui_protocol.CreateNode (node, Lui_protocol.FileImage) -> Some node
             | _ -> None)
           ops
       in
       Alcotest.(check bool) "both cards keep bounded aspect-fit previews" true
         (List.length image_ids = 2
          && List.for_all
               (fun id ->
                  prop ops id Lui_protocol.ImageFitValue = Some (Lui_protocol.StringValue "fit")
                  && prop ops id Lui_protocol.WidthValue = Some (Lui_protocol.IntValue 120)
                  && prop ops id Lui_protocol.HeightValue = Some (Lui_protocol.IntValue 120))
               image_ids);
       List.iter
         (fun (token, name) ->
            let edit_id = Option.get (node_id ("composer-attachment-edit:" ^ token)) in
            let remove_id = Option.get (node_id ("composer-attachment-remove:" ^ token)) in
            Alcotest.(check bool) (name ^ " bounded edit target") true
              (prop ops edit_id Lui_protocol.WidthValue = Some (Lui_protocol.IntValue 120)
               && prop ops edit_id Lui_protocol.HeightValue = Some (Lui_protocol.IntValue 120));
            Alcotest.(check bool) (name ^ " bounded remove target") true
              (prop ops remove_id Lui_protocol.WidthValue = Some (Lui_protocol.IntValue 44)
               && prop ops remove_id Lui_protocol.HeightValue = Some (Lui_protocol.IntValue 44));
            Alcotest.(check bool) (name ^ " edit routes to its own token") true
              (actions := [];
               press ("composer-attachment-edit:" ^ token);
               match !actions with
               | [ Journal_composer_view.Edit_attachment key ] -> key = token
               | _ -> false);
            Alcotest.(check bool) (name ^ " remove routes to its own token") true
              (actions := [];
               press ("composer-attachment-remove:" ^ token);
               match !actions with
               | [ Journal_composer_view.Remove_attachment key ] -> key = token
               | _ -> false))
         [ token, "first card"; second_token, "second card" ])
;;

let test_asset_import_edit_host_payload () =
  let staged =
    composer_test_staged ~file_type:"png" ~source_identity:"photos:edit-host"
      ~path:"/pure-fixture/edit-host.png" "edit-host.png"
  in
  let token = Journal_asset_import.staged_token staged in
  let request =
    Journal_asset_import.staged_request ~id:12 ~source:Photos ~max_selections:0 ()
  in
  let edit : Journal_asset_import.edit_request =
    { id = 5
    ; token
    ; path = Journal_asset_import.staged_path staged
    ; title = Journal_asset_import.staged_title staged
    ; source_identity = Some "photos:edit-host"
    }
  in
  let ops = ref [] in
  let backend : Lui_protocol.backend =
    { backend_profile = Lui_protocol.profile IOS SwiftUIHost
    ; apply_batch = (fun batch -> ops := !ops @ batch.Lui_protocol.ops; true)
    }
  in
  let app =
    Lui_app.create_with_extensions backend Journal_lui_native.registry () (fun () () -> ())
      (fun _ _ _ ->
         Journal_view.mount
           (Journal_asset_import.view ~key:(Journal_view.Key.string "edit-host-import")
              ~enabled:false ~completion:None ~edit ~request
              ~pending:[ staged ] ~on_select:(fun _ -> ())
              (Journal_view.View.Body.static (Journal_view.View.empty ()))))
  in
  Fun.protect
    ~finally:(fun () -> ignore (Lui_app.dispose app))
    (fun () ->
       Alcotest.(check bool) "attachment import host mounts" true (Lui_app.start app);
       ignore (Lui_app.flush app);
       Alcotest.(check bool) "edit request rides on existing asset import child" true
         (List.exists
            (function
              | Lui_protocol.CreateExtension (_, "journal-asset-import", _) -> true
              | _ -> false)
            !ops
          && not
               (List.exists
                  (function
                    | Lui_protocol.CreateExtension (_, "journal-capture-attachment", _) -> true
                    | _ -> false)
                  !ops));
       let payload =
         List.find_map
           (function
             | Lui_protocol.SetExtensionProp (_, "payload", Lui_protocol.StringValue json) ->
               Some (Yojson.Safe.from_string json)
             | _ -> None)
           !ops
         |> Option.get
       in
       let open Yojson.Safe.Util in
       let edit_json = member "edit" payload in
       Alcotest.(check bool) "picker enabled flag stays false at attachment limit" true
         (member "enabled" payload = `Bool false);
       Alcotest.(check bool) "edit request keeps its fence token path title and identity" true
         (member "id" edit_json = `Int 5
          && member "token" edit_json = `String token
          && member "path" edit_json = `String (Journal_asset_import.staged_path staged)
          && member "title" edit_json = `String "edit-host.png"
          && member "sourceIdentity" edit_json = `String "photos:edit-host");
       Alcotest.(check bool) "picker request and pending list are preserved" true
         (member "id" (member "request" payload) = `Int 12
          && member "source" (member "request" payload) = `String "photos"
          && List.length (to_list (member "pending" payload)) = 1));
;;

let composer_bot_page index =
  let module G = Logseq_db_types.Graph_types in
  let uuid =
    G.Uuid.of_string (Printf.sprintf "b1000000-0000-4000-8000-%012d" (index + 1))
    |> Result.get_ok
  in
  ({ uuid; title = Printf.sprintf "Bot %d" (index + 1) } : G.bot_page)
;;

let with_bot_sheet_render_ops props ~page f =
  let ops = ref [] in
  let actions = ref [] in
  let backend : Lui_protocol.backend =
    { backend_profile = Lui_protocol.profile IOS SwiftUIHost
    ; apply_batch = (fun batch -> ops := !ops @ batch.Lui_protocol.ops; true)
    }
  in
  let app =
    Lui_app.create_with_extensions backend Journal_lui_native.registry () (fun () () -> ())
      (fun _ _ _ ->
         Journal_view.mount
           (Journal_composer_view.bot_sheet props ~page ~on_action:(fun action ->
              actions := action :: !actions)))
  in
  Fun.protect
    ~finally:(fun () -> ignore (Lui_app.dispose app))
    (fun () ->
       Alcotest.(check bool) "bot sheet mounts" true (Lui_app.start app);
       ignore (Lui_app.flush app);
       let node_id identifier =
         List.find_map
           (function
             | Lui_protocol.SetProp (id, AccessibilityIdentifier, StringValue value)
               when value = identifier -> Some id
             | _ -> None)
           !ops
       in
       let enabled identifier =
         match node_id identifier with
         | None -> None
         | Some id ->
           List.find_map
             (function
               | Lui_protocol.SetProp (node, Enabled, BoolValue value) when node = id -> Some value
               | _ -> None)
             !ops
       in
       let strings =
         List.filter_map
           (function
             | Lui_protocol.SetProp (_, _, StringValue text) -> Some text
             | _ -> None)
           !ops
       in
       let press identifier =
         let id = Option.get (node_id identifier) in
         ignore (Lui_app.dispatch_event app (Lui_protocol.Press id));
         ignore (Lui_app.flush app)
       in
       f (!ops, (node_id, enabled, strings, press, actions)))
;;

let composer_props_with_bots ?selected ?(enabled = true) ?(saving = false) bots =
  let capture =
    match selected with
    | None -> composer_test_capture "Draft text"
    | Some page -> Journal_capture.select_bot (composer_test_capture "Draft text") (Some page)
  in
  ({ Journal_composer_view.kind = Capture
   ; capture
   ; saving
   ; enabled
   ; error = None
   ; assets = None
   ; bots
   ; retry = false
   ; reuse_draft = false
   ; image_editing = false
   }
    : Journal_composer_view.props)
;;

let bot_sheet_option_id index =
  let module G = Logseq_db_types.Graph_types in
  "journal-capture-bot-sheet-option:" ^ G.Uuid.to_string (composer_bot_page index).uuid
;;

let test_bot_page_options_bounds () =
  let module G = Logseq_db_types.Graph_types in
  let pages = Rrbvec.of_list (List.init 9801 composer_bot_page) in
  let page0 = Journal_composer_view.bot_page_options pages ~page:0 in
  Alcotest.(check int) "first page has at most 100 rows" 100 (List.length page0);
  Alcotest.(check string) "first bot" "Bot 1" (List.hd page0).title;
  Alcotest.(check string) "last row on first page" "Bot 100" (List.nth page0 99).title;
  let page1 = Journal_composer_view.bot_page_options pages ~page:1 in
  Alcotest.(check string) "second page starts at 101" "Bot 101" (List.hd page1).title;
  Alcotest.(check string) "second page ends at 200" "Bot 200" (List.nth page1 99).title;
  let last = Journal_composer_view.bot_page_options pages ~page:98 in
  Alcotest.(check int) "last page retains the final range" 1 (List.length last);
  Alcotest.(check string) "last bot title" "Bot 9801" (List.hd last).title;
  let last_uuid = (composer_bot_page 9800).uuid in
  Alcotest.(check bool) "last bot keeps UUID identity" true
    (G.Uuid.equal last_uuid (List.hd last).uuid);
  Alcotest.(check int) "negative page clamps to first" 0
    (Journal_composer_view.clamp_bot_page pages (-7));
  Alcotest.(check int) "large page clamps to last" 98
    (Journal_composer_view.clamp_bot_page pages 1000);
  let max_pages = Rrbvec.of_list (List.init 10000 composer_bot_page) in
  let max_last = Journal_composer_view.bot_page_options max_pages ~page:99 in
  Alcotest.(check int) "10000 bots keep the last page bounded" 100 (List.length max_last);
  Alcotest.(check string) "max catalog last range starts at 9901" "Bot 9901"
    (List.hd max_last).title;
  Alcotest.(check string) "max catalog last range ends at 10000" "Bot 10000"
    (List.nth max_last 99).title;
  Alcotest.(check int) "max catalog clamps to page 99" 99
    (Journal_composer_view.clamp_bot_page max_pages 1000)
;;

let test_composer_bot_menu_and_sheet_trigger () =
  let bots_100 = Rrbvec.of_list (List.init 100 composer_bot_page) in
  let selected = Rrbvec.nth bots_100 49 in
  let small = composer_props_with_bots ~selected (Some (Ok bots_100)) in
  with_composer_render_ops small (fun (_, (node_id, _, strings, _, actions)) ->
    Alcotest.(check bool) "100 bots keep the Bot menu capsule" true
      (Option.is_some (node_id "journal-capture-bot"));
    Alcotest.(check bool) "100 bots retain every menu entry and selected clear" true
      (List.mem "Bot 1" strings && List.mem "Bot 100" strings && List.mem "No bot" strings);
    Alcotest.(check bool) "small menu does not open the sheet" true (!actions = []));
  let bots_101 = Rrbvec.of_list (List.init 101 composer_bot_page) in
  let large = composer_props_with_bots (Some (Ok bots_101)) in
  with_composer_render_ops large (fun (_, (_, enabled, strings, press, actions)) ->
    Alcotest.(check (option bool)) "large Bot control is available" (Some true)
      (enabled "journal-capture-bot");
    Alcotest.(check bool) "large Bot control does not map the catalog" true
      (not (List.mem "Bot 1" strings) && not (List.mem "Bot 101" strings));
    press "journal-capture-bot";
    Alcotest.(check bool) "large Bot press requests the sheet" true
      (!actions = [ Journal_composer_view.Open_bots ]));
  let disabled = composer_props_with_bots ~enabled:false (Some (Ok bots_101)) in
  with_composer_render_ops disabled (fun (_, (node_id, enabled, _, press, actions)) ->
    Alcotest.(check bool) "disabled large Bot control stays mounted" true
      (Option.is_some (node_id "journal-capture-bot"));
    Alcotest.(check (option bool)) "disabled large Bot control is visibly disabled" (Some false)
      (enabled "journal-capture-bot");
    press "journal-capture-bot";
    Alcotest.(check bool) "disabled large Bot control does not silently act" true
      (!actions = []))
;;

let test_bot_sheet_bounds_selection_clear () =
  let pages = Rrbvec.of_list (List.init 250 composer_bot_page) in
  let selected = Rrbvec.nth pages 150 in
  let props = composer_props_with_bots ~selected (Some (Ok pages)) in
  with_bot_sheet_render_ops props ~page:0
    (fun (_, (node_id, _, strings, press, actions)) ->
       Alcotest.(check bool) "sheet page mounts" true
         (Option.is_some (node_id "journal-capture-bot-sheet-page"));
       Alcotest.(check bool) "first page has first and last rows" true
         (Option.is_some (node_id (bot_sheet_option_id 0))
          && Option.is_some (node_id (bot_sheet_option_id 99)));
       Alcotest.(check bool) "first page omits later rows" true
         (Option.is_none (node_id (bot_sheet_option_id 100)));
       Alcotest.(check bool) "clear is above the rows and reachable" true
         (Option.is_some (node_id "journal-capture-bot-sheet-option:clear"));
       Alcotest.(check bool) "current selection is shown across pages" true
         (List.mem "Current · Bot 151" strings && List.mem "Page 1 of 3" strings);
       Alcotest.(check bool) "sheet does not render the full catalog" true
         (not (List.mem "Bot 101" strings) && not (List.mem "Bot 151" strings));
       Alcotest.(check bool) "jump menu includes the last page" true
         (Option.is_some (node_id "journal-capture-bot-sheet-jump:3"));
       press (bot_sheet_option_id 0);
       Alcotest.(check bool) "selecting a bot uses canonical page record" true
         (!actions = [ Journal_composer_view.Select_bot (Some (composer_bot_page 0)) ]);
       actions := [];
       press "journal-capture-bot-sheet-option:clear";
       Alcotest.(check bool) "clear selects no bot" true
         (!actions = [ Journal_composer_view.Select_bot None ]);
       actions := [];
       press "journal-capture-bot-sheet-jump:3";
       Alcotest.(check bool) "direct jump requests the last bounded page" true
         (!actions = [ Journal_composer_view.Bot_page 2 ]);
       actions := [];
       press "journal-capture-bot-close";
       Alcotest.(check bool) "cancel closes the sheet back to the draft" true
         (!actions = [ Journal_composer_view.Close_bots ]));
  with_bot_sheet_render_ops props ~page:2
    (fun (_, (node_id, _, strings, _, actions)) ->
       Alcotest.(check bool) "last page shows its final range" true
         (Option.is_some (node_id (bot_sheet_option_id 200))
          && Option.is_some (node_id (bot_sheet_option_id 249))
          && Option.is_none (node_id (bot_sheet_option_id 250)));
       Alcotest.(check bool) "last page reports its position" true
         (List.mem "Page 3 of 3" strings && !actions = []));
  with_bot_sheet_render_ops props ~page:(-5)
    (fun (_, (node_id, _, strings, _, _)) ->
       Alcotest.(check bool) "negative page renders first range" true
         (Option.is_some (node_id (bot_sheet_option_id 0))
          && List.mem "Page 1 of 3" strings));
  with_bot_sheet_render_ops props ~page:99
    (fun (_, (node_id, _, strings, _, _)) ->
       Alcotest.(check bool) "oversized page renders last range" true
         (Option.is_some (node_id (bot_sheet_option_id 249))
          && List.mem "Page 3 of 3" strings && Option.is_none (node_id (bot_sheet_option_id 0))))
;;

let test_bot_sheet_bounded_catalog_and_disabled () =
  let policy_bots = Rrbvec.of_list (List.init 10000 composer_bot_page) in
  let props = composer_props_with_bots (Some (Ok policy_bots)) in
  with_bot_sheet_render_ops props ~page:0
    (fun (ops, (_, _, strings, press, actions)) ->
       let titles =
         List.sort_uniq String.compare
           (List.filter (fun text -> String.starts_with ~prefix:"Bot " text) strings)
       in
       Alcotest.(check int) "one page maps only 100 bot titles" 100 (List.length titles);
       Alcotest.(check bool) "max catalog row names stay on the current page" true
         (List.mem "Bot 1" titles && List.mem "Bot 100" titles
          && not (List.mem "Bot 101" titles) && not (List.mem "Bot 10000" titles));
       let jump_ids =
         List.sort_uniq String.compare
           (List.filter_map
              (function
                | Lui_protocol.SetProp (_, AccessibilityIdentifier, StringValue value)
                  when String.starts_with ~prefix:"journal-capture-bot-sheet-jump:" value ->
                  Some value
                | _ -> None)
              ops)
       in
       Alcotest.(check int) "direct page jump menu stays bounded at 100 entries" 100
         (List.length jump_ids);
       press "journal-capture-bot-sheet-jump:100";
       Alcotest.(check bool) "bounded jump reaches the final page" true
         (!actions = [ Journal_composer_view.Bot_page 99 ]));
  with_bot_sheet_render_ops props ~page:99
    (fun (_, (node_id, _, strings, _, _)) ->
       Alcotest.(check bool) "max catalog last range is rendered" true
         (Option.is_some (node_id (bot_sheet_option_id 9900))
          && Option.is_some (node_id (bot_sheet_option_id 9999))
          && List.mem "Page 100 of 100" strings));
  with_composer_render_ops props (fun (_, (_, _, strings, _, _)) ->
    Alcotest.(check int) "composer trigger never maps the max catalog" 0
      (List.length (List.filter (fun text -> String.starts_with ~prefix:"Bot " text) strings)));
  let disabled_props = composer_props_with_bots ~enabled:false (Some (Ok policy_bots)) in
  with_bot_sheet_render_ops disabled_props ~page:0
    (fun (_, (_, enabled, _, press, actions)) ->
       Alcotest.(check (option bool)) "disabled bot row is visibly unavailable" (Some false)
         (enabled (bot_sheet_option_id 0));
       Alcotest.(check (option bool)) "disabled clear row is visibly unavailable" (Some false)
         (enabled "journal-capture-bot-sheet-option:clear");
       press (bot_sheet_option_id 0);
       press "journal-capture-bot-sheet-option:clear";
       Alcotest.(check bool) "disabled rows emit no selection or clear" true (!actions = []);
       press "journal-capture-bot-close";
       Alcotest.(check bool) "cancel still dismisses a disabled sheet to the draft" true
         (!actions = [ Journal_composer_view.Close_bots ]))
;;

let test_bot_clear_allowed_without_catalog () =
  let selected = Some (composer_bot_page 0) in
  List.iter
    (fun (label, bots) ->
       Alcotest.(check bool)
         ("clear accepted while " ^ label)
         true
         (Journal_composer_view.resolve_bot_choice ~bots None = Some None);
       Alcotest.(check bool)
         ("selecting rejected while " ^ label)
         true
         (Journal_composer_view.resolve_bot_choice ~bots selected = None))
    [ "loading", None
    ; "error", Some (Error "Bots unavailable")
    ; "empty", Some (Ok Rrbvec.empty)
    ];
  let page = composer_bot_page 0 in
  let renamed : Logseq_db_types.Graph_types.bot_page =
    { page with title = "Renamed bot" }
  in
  let catalog = Some (Ok (Rrbvec.of_list [ renamed ])) in
  Alcotest.(check bool) "selection returns the current UUID match" true
    (match Journal_composer_view.resolve_bot_choice ~bots:catalog (Some page) with
     | Some (Some canonical) ->
       Logseq_db_types.Graph_types.Uuid.equal canonical.uuid page.uuid
       && canonical.title = "Renamed bot"
     | Some None | None -> false)
;;

let test_bot_selection_preserves_draft () =
  let first = composer_bot_page 0 in
  let draft = composer_test_capture "Draft with bot" in
  let selected = Journal_capture.select_bot draft (Some first) in
  Alcotest.(check string) "selecting a bot retains draft text" "Draft with bot"
    (Journal_capture.source selected);
  Alcotest.(check (option string)) "selecting a bot retains UUID identity"
    (Some (Logseq_db_types.Graph_types.Uuid.to_string first.uuid))
    (Option.map
       (fun (page : Logseq_db_types.Graph_types.bot_page) ->
          Logseq_db_types.Graph_types.Uuid.to_string page.uuid)
       (Journal_capture.bot_page selected));
  let cleared = Journal_capture.select_bot selected None in
  Alcotest.(check string) "clearing a bot retains draft text" "Draft with bot"
    (Journal_capture.source cleared);
  Alcotest.(check bool) "clearing removes only the bot selection" true
    (Option.is_none (Journal_capture.bot_page cleared))
;;

let () =
  if Sys.getenv_opt "JOURNAL_UNLOCK_SYNTHETIC_HOST" = Some "1"
  then (
    let hooks, _, _, _ = unlock_fixture () in
    Journal_bridge.register hooks)
  else Alcotest.run
    "application view"
    [ ( "Capture Composer recovery",
        [ Alcotest.test_case "failed saves expose working Retry controls" `Quick
            test_composer_recovery_controls
        ; Alcotest.test_case "waiting recovery gates automatic copy and Retry visibility" `Quick
            test_composer_waiting_recovery
        ; Alcotest.test_case "paused reopen stays paused while manual Retry keeps identity" `Quick
            test_paused_reopen_does_not_auto_resume
        ; Alcotest.test_case "recovered drafts reuse text without replaying unknown requests" `Quick
            test_recovered_composer_reuse
        ; Alcotest.test_case "launcher hides while composer is open" `Quick
            test_detail_composer_launcher_hidden
        ; Alcotest.test_case "attachment ownership excludes unrelated drafts" `Quick
            test_attachment_saving_ownership
        ; Alcotest.test_case "asset-only retry exposes rendered controls" `Quick
            test_asset_only_retry_controls
        ; Alcotest.test_case "editable Capture image card and locks" `Quick
            test_capture_editable_image_card
        ; Alcotest.test_case "edit request rides on existing attachment import host" `Quick
            test_asset_import_edit_host_payload
        ] )
    ; ( "Capture Composer bot picker",
        [ Alcotest.test_case "bot page slices stay bounded" `Quick test_bot_page_options_bounds
        ; Alcotest.test_case "small list keeps menu and large list opens sheet" `Quick
            test_composer_bot_menu_and_sheet_trigger
        ; Alcotest.test_case "paged sheet selects clears cancels and clamps pages" `Quick
            test_bot_sheet_bounds_selection_clear
        ; Alcotest.test_case "bounded catalog maps one page and respects disabled state" `Quick
            test_bot_sheet_bounded_catalog_and_disabled
        ; Alcotest.test_case "clear stays accepted while bots load or fail" `Quick
            test_bot_clear_allowed_without_catalog
        ; Alcotest.test_case "selecting and clearing retain draft text" `Quick
            test_bot_selection_preserves_draft
        ] )
    ; ( "Worker admission owner", [
      Alcotest.test_case "exclusive channel response routing" `Quick test_worker_response_routing])
    ; ( "Timeline filter dismissal", [
      Alcotest.test_case "late dismissal cannot close replacement" `Quick
        (fun () -> run_favorites_native_visibility ~check_filter_dismissal:true ()) ])
    ; ( "diagnostic identity", [ Alcotest.test_case "actual worker identity" `Quick test_diagnostic_identity_comes_from_worker ])
    ; ( "diagnostic failure", [
      Alcotest.test_case "integrity attention survives read success and bounded history" `Quick test_integrity_attention_survives_unrelated_read_success;
      Alcotest.test_case "retired feed Worker failure is ignored" `Quick
        (fun () -> test_retired_feed_failure_does_not_publish_diagnostics false);
      Alcotest.test_case "retired feed projection failure is ignored" `Quick
        (fun () -> test_retired_feed_failure_does_not_publish_diagnostics true);
      Alcotest.test_case "mounted malformed list reaches Diagnostics" `Quick (fun () -> run_favorites_native_visibility ~malformed_native_event:`List ());
      Alcotest.test_case "mounted malformed row reaches Diagnostics" `Quick (fun () -> run_favorites_native_visibility ~malformed_native_event:`Row ());
      Alcotest.test_case "mounted malformed extension reaches Diagnostics" `Quick (fun () -> run_favorites_native_visibility ~malformed_native_event:`Extension ());
      Alcotest.test_case "reconcile calendar producer to ledger" `Quick (fun () -> test_detail_reconciliation_diagnostics `Calendar);
      Alcotest.test_case "reconcile projection producer to ledger" `Quick (fun () -> test_detail_reconciliation_diagnostics `Projection);
      Alcotest.test_case "healthy reconciliation has no issue" `Quick (fun () -> test_detail_reconciliation_diagnostics `Healthy);
      Alcotest.test_case "retired reconciliation has no issue" `Quick (fun () -> test_detail_reconciliation_diagnostics `Retired);
 Alcotest.test_case "failed init disposes context" `Quick test_failed_init_disposes_context; Alcotest.test_case "current error and clearing" `Quick test_diagnostic_phase_rows_retain_current_error
        ; Alcotest.test_case "current admission failure reaches Diagnostics" `Quick
            (fun () -> run_unlock_application ~queue_full:true ~check_diagnostics:true ())
        ; Alcotest.test_case "native extension failure reaches Diagnostics" `Quick
            (fun () -> run_unlock_application ~worker_failure:true ~native_report:true ())
        ; Alcotest.test_case "unknown native suffix uses a safe reason" `Quick
            (fun () -> run_unlock_application ~worker_failure:true ~native_report:true ~native_report_unknown:true ())
        ; Alcotest.test_case "short platform response reaches Diagnostics" `Quick
            (fun () -> run_unlock_application ~worker_failure:true ~malformed_platform:"response" ())
        ; Alcotest.test_case "short platform failure reaches Diagnostics" `Quick
            (fun () -> run_unlock_application ~worker_failure:true ~malformed_platform:"failure" ()) ])
    ; ( "direct delete", List.map (fun scenario ->
        Alcotest.test_case scenario `Quick (fun () -> run_favorites_native_visibility ~delete_scenario:scenario ()))
        ["success"; "failure"])
    ; ("durable delete UI",[Alcotest.test_case "committed deletion confirms absence and ACKs" `Quick(fun()->
        run_favorites_native_visibility ~delete_scenario:"success" ~check_durable_delete:true());
      Alcotest.test_case "known deletion rejection is applied before ACK" `Quick(fun()->
        run_favorites_native_visibility ~delete_scenario:"failure" ~check_durable_delete:true());
      Alcotest.test_case "held absence cannot settle deletion" `Quick(fun()->
        run_favorites_native_visibility ~delete_scenario:"success" ~check_durable_delete:true ~durable_delete:`Held());
      Alcotest.test_case "Unknown deletion reuses complete intent" `Quick(fun()->
        run_favorites_native_visibility ~delete_scenario:"success" ~check_durable_delete:true ~durable_delete:`Unknown());
      Alcotest.test_case "failed deletion readback retries Confirm" `Quick(fun()->
        run_favorites_native_visibility ~delete_scenario:"success" ~check_durable_delete:true ~durable_delete:`Confirm_failed());
      Alcotest.test_case "failed deletion ACK retries cleanup only" `Quick(fun()->
        run_favorites_native_visibility ~delete_scenario:"success" ~check_durable_delete:true ~durable_delete:`Ack_failed());
      Alcotest.test_case "rejected deletion refreshes canonical conflict" `Quick(fun()->
        run_favorites_native_visibility ~delete_scenario:"failure" ~check_durable_delete:true ~durable_delete:`Conflict());
      Alcotest.test_case "committed deletion preserves a reappeared canonical block" `Quick(fun()->
        run_favorites_native_visibility ~delete_scenario:"success" ~check_durable_delete:true ~durable_delete:`Reappeared())])
    ; ( "status list", List.map (fun scenario ->
        Alcotest.test_case scenario `Quick (fun () -> run_favorites_native_visibility ~status_scenario:scenario ()))
            [ "expanded"
            ; "none"
            ; "now"
            ; "waiting"
            ; "later"
            ; "select"
            ; "clear"
            ; "dismiss"
            ; "failure"
            ; "duplicate"
            ; "custom"
            ; "pagination"
            ] )
    ; ( "durable status UI"
      , [Alcotest.test_case "canonical status projection before durable ACK" `Quick(fun()->
           run_favorites_native_visibility ~status_scenario:"select" ~durable_status:`Happy ());
         Alcotest.test_case "held Confirm retains pending status" `Quick(fun()->
           run_favorites_native_visibility ~status_scenario:"select" ~durable_status:`Held ());
         Alcotest.test_case "Unknown retry keeps original intent" `Quick(fun()->
           run_favorites_native_visibility ~status_scenario:"select" ~durable_status:`Unknown ());
         Alcotest.test_case "canonical read failure retries confirmation" `Quick(fun()->
           run_favorites_native_visibility ~status_scenario:"select" ~durable_status:`Confirm_failed ());
         Alcotest.test_case "known rejection is presented then ACKed" `Quick(fun()->
           run_favorites_native_visibility ~status_scenario:"failure" ~durable_status:`Rejected ());
        Alcotest.test_case "ACK failure retains explicit cleanup Retry" `Quick (fun()->
           run_favorites_native_visibility ~status_scenario:"select" ~durable_status:`Ack_failed ());
        Alcotest.test_case "canonical absence unlocks status" `Quick (fun()->
           run_favorites_native_visibility ~status_scenario:"select" ~durable_status:`Absence ());
        Alcotest.test_case "known conflict refreshes without rewriting" `Quick (fun()->
           run_favorites_native_visibility ~status_scenario:"failure" ~durable_status:`Conflict ());
        Alcotest.test_case "canonical More applies before ACK" `Quick (fun()->
           run_favorites_native_visibility ~status_scenario:"select" ~durable_status:`Paged ());
        Alcotest.test_case "late ACK at another resident resumes on return" `Quick(fun()->
           run_favorites_native_visibility ~status_scenario:"select" ~durable_status:`Background_ack ());
        Alcotest.test_case "focus re-confirmation failure restores Retry" `Quick(fun()->
           run_favorites_native_visibility ~status_scenario:"select" ~durable_status:`Reconfirm_failed ())])
    ; ("Favorites compact title",[Alcotest.test_case "Favorite Page uses shared reference lookup" `Quick test_favorite_page_uses_shared_reference_lookup; Alcotest.test_case "page property values keep name without duplication" `Quick test_detail_page_property_value_presentation; Alcotest.test_case "root Capture only in Journals" `Quick test_root_capture_placement; Alcotest.test_case "LUI titles icons and no arrow" `Quick test_favorites_compact_shared_titles; Alcotest.test_case "page outline click and native Back" `Quick (fun () -> run_favorites_native_visibility ~check_favorite_targets:true ())])
    ; ( "local account retry", [
        Alcotest.test_case "transient failure retries local discovery" `Quick (fun () -> test_local_account_failure_retries_local_discovery ());
        Alcotest.test_case "typed native reason completes local discovery" `Quick (fun () -> test_local_account_failure_retries_local_discovery ~typed_reason:true ());
        Alcotest.test_case "retired native scope cannot fail local discovery" `Quick (fun () -> test_local_account_failure_retries_local_discovery ~retired_scope:true ())])
    ; ( "graph picker", [
        Alcotest.test_case "presence updates preserve native node lifecycle" `Quick test_picker_presence_native_patch_lifecycle;
        Alcotest.test_case "failed resident local retry restarts open" `Quick (test_graph_picker_controls `Retry_local);
        Alcotest.test_case "manager startup event opens picker before graph" `Quick (test_graph_picker_controls `Manager_startup);
        Alcotest.test_case "failed worker local retry restarts retained mirror" `Quick (test_graph_picker_controls `Retry_graph_phase);
        Alcotest.test_case "offline deletion is disabled with explanation" `Quick (test_graph_picker_controls `Offline);
        Alcotest.test_case "refresh failure replaces old presence failure" `Quick (test_graph_picker_controls `Refresh_after_presence_failure);
        Alcotest.test_case "catalog refresh failure is visible" `Quick (test_graph_picker_controls `Refresh_failure);
        Alcotest.test_case "termination waits for accepted delete then consumes its own stop round" `Quick (test_graph_picker_controls `Terminate_during_delete);
        Alcotest.test_case "direct new native identity survives internal revocation ticket change" `Quick (test_graph_picker_controls `Automatic_direct);
        Alcotest.test_case "termination revokes queued native identity installation" `Quick (test_graph_picker_controls `Automatic_stop);
        Alcotest.test_case "failed accepted deletion cleans before a fresh confirmed round" `Quick (test_graph_picker_controls `Failure_retry);
        Alcotest.test_case "automatic revocation joins old owner before latest identity" `Quick (test_graph_picker_controls `Automatic_auth);
        Alcotest.test_case "sign out lost consume reply finishes by read-only original receipt" `Quick (test_graph_picker_controls `Sign_out_unknown);
        Alcotest.test_case "termination lost consume reply finishes by read-only original receipt" `Quick (test_graph_picker_controls `Terminate_unknown);
        Alcotest.test_case "manual sign out settles original account before revocation" `Quick (test_graph_picker_controls `Sign_out);
        Alcotest.test_case "termination consumes actual stop permission before native Ready" `Quick (test_graph_picker_controls `Terminate);
        Alcotest.test_case "resident replacement closes old owner before new admission" `Quick (test_graph_picker_controls `Replace);
        Alcotest.test_case "fresh binding failure releases close intent visibly" `Quick (test_graph_picker_controls `Remove_retry_registration_failure);
        Alcotest.test_case "failed close retries original owner after fresh binding" `Quick (test_graph_picker_controls `Remove_retry);
        Alcotest.test_case "later reopen cancels close waiting for fresh binding" `Quick (test_graph_picker_controls `Remove_retry_reopen);
        Alcotest.test_case "sign out cancels a graph close before queued prepare" `Quick (test_graph_picker_controls `Remove_queued_sign_out);
        Alcotest.test_case "termination outranks close waiting for fresh binding" `Quick (test_graph_picker_controls `Remove_retry_terminate);
        Alcotest.test_case "sign out outranks close waiting for fresh binding" `Quick (test_graph_picker_controls `Remove_retry_sign_out);
        Alcotest.test_case "fresh graph generation cannot inherit old close retry" `Quick (test_graph_picker_controls `Remove_retry_generation);
        Alcotest.test_case "failed close round releases navigation after real rebind" `Quick (test_graph_picker_controls `Remove_failure);
        Alcotest.test_case "sign out cancels selection waiting for close" `Quick (test_graph_picker_controls `Remove_sign_out);
        Alcotest.test_case "closing picker cancels selection waiting for close" `Quick (test_graph_picker_controls `Remove_cancel);
        Alcotest.test_case "latest selection during close does not restore old slots" `Quick (test_graph_picker_controls `Remove_select);
        Alcotest.test_case "reopen during close retains one original click" `Quick (test_graph_picker_controls `Remove_reopen);
        Alcotest.test_case "resident removal uses one-use host permission" `Quick (test_graph_picker_controls `Remove);
        Alcotest.test_case "current resident removal preserves base navigation" `Quick (test_graph_picker_controls `Remove_current);
        Alcotest.test_case "last cancelled graph refresh unblocks current resident removal" `Quick
          (test_graph_picker_controls ~hold_graph_refresh:true `Remove_current);
        Alcotest.test_case "resident picker keeps native patch references alive" `Quick (test_graph_picker_controls `Current);
        Alcotest.test_case "close retains current session" `Quick (test_graph_picker_controls `Close);
        Alcotest.test_case "focus graph-state refresh survives full Worker lane" `Quick (test_graph_picker_controls `Reordered_full);
        Alcotest.test_case "graph open before membership still presents after focus" `Quick (test_graph_picker_controls `Reordered_open);
        Alcotest.test_case "name switches graph" `Quick (test_graph_picker_controls `Select);
        Alcotest.test_case "old graph cancellation cannot publish a new-scope error" `Quick
          (test_graph_picker_controls `Late_graph_cancel);
        Alcotest.test_case "row deletion confirmation" `Quick (test_graph_picker_controls `Delete_menu);
        Alcotest.test_case "current row deletion protection" `Quick (test_graph_picker_controls `Current_menu);
        Alcotest.test_case "cancel deletion keeps local copy" `Quick (test_graph_picker_controls `Cancel);
        Alcotest.test_case "confirmed deletion preserves downloadable row" `Quick (test_graph_picker_controls `Confirm);
        Alcotest.test_case "presence failure is bounded and visible" `Quick (test_graph_picker_controls `Presence_failure);
        Alcotest.test_case "visible presence is bounded and cached" `Quick (test_graph_picker_controls `Visible);
        Alcotest.test_case "reopened copy invalidates absence observation" `Quick (test_graph_picker_controls `Reopen);
        Alcotest.test_case "deletion failure keeps live row callback identity" `Quick (test_graph_picker_controls `Failure_select);
        Alcotest.test_case "noncurrent deletion keeps current Timeline interactive" `Quick (test_graph_picker_controls `During_delete);
        Alcotest.test_case "late inspection cannot overwrite deletion" `Quick (test_graph_picker_controls `Late_presence);
        Alcotest.test_case "restored catalog checks visible copies after same-account Refresh" `Quick
          (test_graph_picker_controls `Restored_catalog_refresh);
        Alcotest.test_case "ordinary restart preserves resident recovered drafts" `Quick
          (test_graph_picker_controls `Restart_resident);
        Alcotest.test_case "removed resident restart control preserves recovered drafts" `Quick
          (test_graph_picker_controls `Restart_unresident);
        Alcotest.test_case "cooperative shutdown preserves drafts after A to B to A" `Quick
          (test_graph_picker_controls `Shutdown_aba);
        Alcotest.test_case "single graph cooperative shutdown preserves draft" `Quick
          (test_graph_picker_controls `Shutdown_single);
        Alcotest.test_case "explicit clear removes only cleared graph draft" `Quick
          (test_graph_picker_controls `Restart_clear);
        Alcotest.test_case "resident generation transition preserves draft" `Quick
          (test_graph_picker_controls `Restart_generation)])
    ; ( "relative date chrome", [
        Alcotest.test_case "calendar boundaries and date updates" `Quick test_timeline_relative_date_headers;
        Alcotest.test_case "empty Detail navigation title" `Quick test_detail_empty_navigation_title;
        Alcotest.test_case "foreground day updates before delayed or failed feed" `Quick
          (fun () -> run_favorites_native_visibility ~calendar_change:`Day ());
        Alcotest.test_case "foreground zone updates before delayed or failed feed" `Quick
          (fun () -> run_favorites_native_visibility ~calendar_change:`Zone ())] )
    ; ( "token control transport"
      , [ Alcotest.test_case
            "full data lane host response"
            `Quick
            (test_application_token_control ~saturated:true ~failure:false)
        ; Alcotest.test_case
            "full data lane host failure"
            `Quick
            (test_application_token_control ~saturated:true ~failure:true)
        ; Alcotest.test_case
            "normal host response"
            `Quick
            (test_application_token_control ~saturated:false ~failure:false)
        ; Alcotest.test_case
            "normal host failure"
            `Quick
            (test_application_token_control ~saturated:false ~failure:true)
        ] )
    ; ( "native auth admission"
      , [Alcotest.test_case "pure latest identity waits for actual owner retirement" `Quick test_account_pure_lifecycle_latest_after_actual_retirement;
        Alcotest.test_case "100 shrinking account revocation/ACK traces" `Quick test_account_pure_lifecycle_properties;
        Alcotest.test_case "Full older auth is superseded by accepted newer auth" `Quick
            (fun () -> test_pending_auth_never_replays_older_identity ~newer_accepted:true ())
        ; Alcotest.test_case "Full auth retains only latest identity" `Quick
            (fun () -> test_pending_auth_never_replays_older_identity ~newer_accepted:false ())
        ; Alcotest.test_case "SDK authority supersedes delayed local cache" `Quick test_native_authority_precedes_delayed_local_binding
        ; Alcotest.test_case "foreground remount reuses live local resident and rejects invalid ownership" `Quick test_foreground_resident_remount_reuses_local_lifetime ] )
    ; ( "native online permission"
      , [ Alcotest.test_case "same-phase sign-in acknowledges every current intent" `Quick
            test_repeated_native_sign_in_intent_receives_permission ] )
    ; ( "E2EE input"
      , [ Alcotest.test_case "Application admission and recovery" `Quick test_unlock_application
        ; Alcotest.test_case "existing mirror attach manager first" `Quick
            (test_unlock_attached_mirror ~graph_first:false)
        ; Alcotest.test_case "existing mirror attach graph first" `Quick
            (test_unlock_attached_mirror ~graph_first:true)
        ; Alcotest.test_case "Application unlock worker failure releases pending" `Quick
            (fun () -> run_unlock_application ~worker_failure:true ())
        ; Alcotest.test_case "Application unlock Full releases pending" `Quick
            (fun () -> run_unlock_application ~queue_full:true ())
        ; Alcotest.test_case "Application unlock Stopping releases pending" `Quick
            (fun () -> run_unlock_application ~stopping:true ()) ] )
    ; ( "native navigation"
      , [ Alcotest.test_case
            "retained root across actual push and native Back"
            `Quick
            (fun () -> run_favorites_native_visibility ~check_navigation:true ())
        ; Alcotest.test_case "covered target row at N=50" `Quick (fun () ->
            run_favorites_native_visibility
              ~check_navigation:true
              ~check_covered_update:true
              ~timeline_rows:50
              ())
        ; Alcotest.test_case "Detail initial staging and native range ownership" `Quick (fun () ->
            run_favorites_native_visibility ~check_detail_discovery:true ())
        ; Alcotest.test_case "Detail disabled branch explains serialized wait" `Quick (fun () ->
            run_favorites_native_visibility ~check_detail_wait:true ())
        ; Alcotest.test_case "Copy menus and replacement ownership" `Quick (fun () ->
            run_favorites_native_visibility ~check_copy:true ())
        ; Alcotest.test_case "Detail native context menu dispatch" `Quick (fun () ->
            run_favorites_native_visibility
              ~check_navigation:true
              ~check_detail_row_action:true
              ())
        ] )
    ; ( "application regions"
      , [ Alcotest.test_case
            "visible demand isolation"
            `Quick
            test_application_region_visible
        ; Alcotest.test_case
            "hidden Timeline is not constructed"
            `Quick
            test_application_region_hidden
        ; Alcotest.test_case
            "draft isolation on both destinations"
            `Quick
            test_application_region_draft
        ; Alcotest.test_case
            "append draft isolation"
            `Quick
            test_application_region_detail
        ; Alcotest.test_case "chrome sync isolation" `Quick test_application_region_chrome
        ; Alcotest.test_case
            "current chrome error action"
            `Quick
            test_application_region_error_control
        ; Alcotest.test_case
            "current reactive header controls"
            `Quick
            test_reactive_header_current_controls
        ; Alcotest.test_case
            "graph generation replaces native list"
            `Quick
            test_application_region_generation
        ; Alcotest.test_case "iOS Capture persists" `Quick test_application_ios_capture
        ; Alcotest.test_case "fixture failure releases Worker" `Quick (fun () ->
            test_fixture_exception_cleanup (Failure "fixture body failure"))
        ; Alcotest.test_case "fixture early exit releases Worker" `Quick (fun () ->
            test_fixture_exception_cleanup Exit)
        ; Alcotest.test_case "Status close publishes loading bot result" `Quick
            (fun () -> test_application_region_capture_bots_during_status `Close)
        ; Alcotest.test_case "Status selection publishes loading bot result" `Quick
            (fun () -> test_application_region_capture_bots_during_status `Select)
        ] )
    ; ( "Pending changes recovery"
      , [Alcotest.test_case "keeps original Diagnostics without recovery controls" `Quick (fun () ->
          run_favorites_native_visibility ~check_pending_changes:true ())] )
    ; ( "Detail observation",[
        Alcotest.test_case "actual registration and native Back release" `Quick
          (fun ()->run_favorites_native_visibility ~detail_capture:"text" ~check_detail_observation:true ());
        Alcotest.test_case "invalidation refresh applies actual Detail DTO" `Quick
          (fun ()->run_favorites_native_visibility ~detail_capture:"text" ~check_detail_observation:true ~detail_observation_case:`Refresh ());
        Alcotest.test_case "missing data retains and recovers the observation" `Quick
          (fun ()->run_favorites_native_visibility ~detail_capture:"text" ~check_detail_observation:true ~detail_observation_case:`Missing ());
        Alcotest.test_case "read failure retains and recovers the observation" `Quick
          (fun ()->run_favorites_native_visibility ~detail_capture:"text" ~check_detail_observation:true ~detail_observation_case:`Failure ())])
    ; ( "Detail shared Composer"
      , List.map
          (fun scenario ->
             Alcotest.test_case scenario `Quick (fun () ->
               run_favorites_native_visibility ~detail_capture:scenario ()))
          [ "text"
          ; "navigation"
          ; "duplicate"
          ; "failure"
          ; "attachments"
          ; "shutdown-imports"
          ; "shutdown-reply"
          ; "shutdown-refusal"
          ; "shutdown-mixed"
          ; "shutdown-resync"
          ; "attachment-only"
          ; "offscreen-attachments"
          ; "selection-error"
          ; "picker-owner"
          ; "retry-imports"
          ; "attachment-limit"
          ; "interrupted-imports"
          ; "legacy-interrupted"
          ; "initial-status"
          ] )
    ; ( "Capture attachment imports"
      , [ Alcotest.test_case "durable draft lock failure prevents dispatch" `Quick
            (fun () ->
              let support=Filename.temp_file "journal-draft-dispatch-" "" in
              Unix.unlink support;Unix.mkdir support 0o700;
              let rec remove path =
                if (Unix.lstat path).st_kind=Unix.S_DIR then (
                  Array.iter(fun name->remove(Filename.concat path name))(Sys.readdir path);
                  Unix.rmdir path)
                else Unix.unlink path in
              Fun.protect ~finally:(fun()->remove support) (fun()->
                let before_capture_send () =
                  let owned=Filename.concat support "JournalDrafts-v1" in
                  let deadline = Unix.gettimeofday () +. 5. in
                  let rec await_picker_checkpoint () =
                    let checkpoint =
                      if not (Sys.file_exists owned) then None else
                      match Sys.readdir owned with
                      | [| account |] ->
                        let manifest = Filename.concat (Filename.concat owned account) "state.json" in
                        if not (Sys.file_exists manifest) then None else
                        let open Yojson.Safe.Util in
                        let drafts = Yojson.Safe.from_file manifest |> member "drafts" |> to_list in
                        if List.exists (fun draft ->
                          List.map (fun asset -> asset |> member "title" |> to_string)
                            (draft |> member "assets" |> to_list)
                          = ["First attachment"; "Second attachment"]) drafts
                        then Some manifest else None
                      | _ -> None in
                    match checkpoint with
                    | Some manifest -> manifest
                    | None when Unix.gettimeofday () < deadline ->
                      Unix.sleepf 0.001;
                      await_picker_checkpoint ()
                    | None -> Alcotest.fail "picker draft checkpoint was not published" in
                  let manifest = await_picker_checkpoint () in
                  Unix.unlink manifest; Unix.mkdir manifest 0o700 in
                try run_favorites_native_visibility ~single_graph_shape:true
                  ~support_directory:support ~check_capture_imports:true
                  ~before_capture_send ~check_draft_write_failure:true ()
                with Exit->()));
          Alcotest.test_case
            "direct asset draft validation gates Timeline submit and retry"
            `Quick
            (fun () ->
              try
                run_favorites_native_visibility ~single_graph_shape:true
                  ~check_capture_imports:true ~asset_draft_surface:`Timeline ()
              with Exit -> ());
          Alcotest.test_case
            "direct asset draft validation gates Detail submit and retry"
            `Quick
            (fun () ->
              try
                run_favorites_native_visibility ~detail_capture:"asset-draft"
                  ~asset_draft_surface:`Detail ()
              with Exit -> ());
          Alcotest.test_case
            "ordered partial failure and staging release"
            `Quick
            (fun () -> run_favorites_native_visibility ~check_capture_imports:true ());
          Alcotest.test_case "atomic Append waits for canonical UI application" `Quick
            (fun ()->run_favorites_native_visibility ~check_capture_imports:true ~capture_case:`Held ());
          Alcotest.test_case "atomic unknown Append preserves later native edits" `Quick
            (fun ()->run_favorites_native_visibility ~check_capture_imports:true ~capture_case:`Edit_pending ());
          Alcotest.test_case "closed and reopened unknown Append resumes original submission" `Quick
            (fun ()->run_favorites_native_visibility ~check_capture_imports:true ~capture_case:`Reopen_pending ());
          Alcotest.test_case "atomic Append ACK retry preserves draft and attachments" `Quick
            (fun ()->run_favorites_native_visibility ~check_capture_imports:true ~capture_case:`Ack_failed ());
          Alcotest.test_case "atomic Append unknown retry keeps exact intent" `Quick
            (fun ()->run_favorites_native_visibility ~check_capture_imports:true ~capture_case:`Unknown ());
          Alcotest.test_case "partial Append summary keeps an applied lower bound" `Quick
            (fun ()->run_favorites_native_visibility ~check_capture_imports:true ~capture_case:`Paged ());
          Alcotest.test_case "retired typed import retains unstaged source" `Quick
            (fun ()->run_favorites_native_visibility ~check_capture_imports:true ~capture_case:`Closed_import ());
          Alcotest.test_case "retired Unknown import retains failed batch source" `Quick
            (fun ()->run_favorites_native_visibility ~check_capture_imports:true ~capture_case:`Closed_failed_import ());
          Alcotest.test_case "accepted attachment save drains both imports before shutdown" `Quick
            (fun ()->run_favorites_native_visibility ~check_capture_imports:true ~capture_case:`Shutdown_imports ());
            Alcotest.test_case "public filter change during shutdown preserves accepted imports" `Quick
            (fun ()->run_favorites_native_visibility ~check_capture_imports:true ~capture_case:`Shutdown_filter ());
          Alcotest.test_case "offscreen sibling completion preserves visible held attachment save" `Quick
            (fun () ->
              run_favorites_native_visibility ~check_capture_imports:true
                ~capture_case:`Multigraph_shutdown ())
        ] )
    ; ( "offline asset coordination"
      , [ Alcotest.test_case "mounted catalog and asset scans use typed owner" `Quick
            (fun ()->run_favorites_native_visibility ~check_asset_scan_owner:true ());
          Alcotest.test_case "held offline DTO prevents ACK" `Quick
            (fun ()->run_favorites_native_visibility ~asset_change:`Held ());
          Alcotest.test_case "failed offline DTO retains window across delivery" `Quick
            (fun ()->run_favorites_native_visibility ~asset_change:`Failure ());
          Alcotest.test_case "owned stale asset continuation retries once from fresh cursor" `Quick
            (fun ()->run_favorites_native_visibility ~asset_change:`Stale ());
          Alcotest.test_case "exhausted stale retry remains visible" `Quick
            (fun ()->run_favorites_native_visibility ~asset_change:`Stale_exhausted ());
          Alcotest.test_case "demand deferred More retains original cause" `Quick
            (fun ()->run_favorites_native_visibility ~asset_change:`More ());
          Alcotest.test_case "unconfigured offline owner does not block" `Quick
            (fun ()->run_favorites_native_visibility ~asset_change:`Unconfigured ()) ] )
    ; ( "media changes application barrier"
      , [Alcotest.test_case "held typed Media Facts prevents ACK" `Quick (fun()->
          run_favorites_native_visibility ~media_rows:3 ~media_navigation:`Offscreen
            ~check_point_read_owner:true ~check_media_change_ack:true ());
         Alcotest.test_case "failed typed Media Facts preserves window" `Quick (fun()->
          run_favorites_native_visibility ~media_rows:3 ~media_navigation:`Offscreen
            ~check_point_read_owner:true ~check_media_change_ack:true ~media_change_failure:true ());
         Alcotest.test_case "derived typed Media listing prevents ACK" `Quick (fun()->
          run_favorites_native_visibility ~media_rows:3 ~media_navigation:`Offscreen
            ~check_point_read_owner:true ~check_media_change_ack:true ~media_change_descendant:true ());
         Alcotest.test_case "failed Media interest can explicitly retire" `Quick (fun()->
          run_favorites_native_visibility ~media_rows:3 ~media_navigation:`Offscreen
            ~check_point_read_owner:true ~check_media_change_ack:true ~media_change_failure:true ~media_change_retire:true ());
         Alcotest.test_case "failed Listing survives repeated attempts and Retry" `Quick (fun()->
          run_favorites_native_visibility ~media_rows:3 ~media_navigation:`Offscreen
            ~check_point_read_owner:true ~check_media_change_ack:true ~media_change_descendant:true ~media_descendant_failure:true ())] )
    ; ( "targeted media subscriptions"
      , [ Alcotest.test_case "single-graph baseline owns media without manager resident scopes" `Quick(fun()->
          run_favorites_native_visibility ~media_rows:3 ~single_graph_shape:true ~check_point_read_owner:true ());
        Alcotest.test_case "ordinary display renews after authority rebind" `Quick(fun()->
          run_favorites_native_visibility ~media_rows:3 ~check_media_rebind:true ());
        Alcotest.test_case "dependency points use typed owner" `Quick (fun () ->
          run_favorites_native_visibility ~media_rows:3 ~media_navigation:`Offscreen ~check_point_read_owner:true ());
 Alcotest.test_case "single Ready and Acquire N=3" `Quick (fun () ->
            run_favorites_native_visibility ~media_rows:3 ())
        ; Alcotest.test_case "single Ready and Acquire N=50" `Quick (fun () ->
            run_favorites_native_visibility ~media_rows:50 ())
        ; Alcotest.test_case "shared asset independent consumers" `Quick (fun () ->
            run_favorites_native_visibility ~media_rows:3 ~shared_media:true ())
        ; Alcotest.test_case "ready push/Back and pre-path range" `Quick (fun () ->
            run_favorites_native_visibility ~media_rows:3 ~media_navigation:`Ready ())
        ; Alcotest.test_case "in-flight acquire through Back" `Quick (fun () ->
            run_favorites_native_visibility ~media_rows:3 ~media_navigation:`Opening ())
        ; Alcotest.test_case
            "same block multiple Detail owners and final release"
            `Quick
            (fun () ->
               run_favorites_native_visibility ~media_rows:3 ~media_navigation:`Owners ())
        ; Alcotest.test_case "actual offscreen release and stale Ready" `Quick (fun () ->
            run_favorites_native_visibility ~media_rows:3 ~media_navigation:`Offscreen ())
        ; Alcotest.test_case
            "shared asset root consumers release independently"
            `Quick
            (fun () ->
               run_favorites_native_visibility
                 ~media_rows:3
                 ~shared_media:true
                 ~media_navigation:`Shared
                 ())
        ; Alcotest.test_case "graph switch retires covered owners" `Quick (fun () ->
            run_favorites_native_visibility ~media_rows:3 ~media_navigation:`Graph ())
        ; Alcotest.test_case
            "offscreen pending acquire releases stale result"
            `Quick
            (fun () ->
               run_favorites_native_visibility ~media_rows:3 ~media_navigation:`Late ())
        ; Alcotest.test_case
            "graph replacement during acquire fences old result"
            `Quick
            (fun () ->
               run_favorites_native_visibility
                 ~media_rows:3
                 ~media_navigation:`Late_graph
                 ())
        ; Alcotest.test_case
            "disposing retires coordination while headless worker stays alive"
            `Quick
            (fun () ->
               run_favorites_native_visibility
                 ~media_rows:3
                 ~media_navigation:`Disposed
                 ())
        ; Alcotest.test_case "Detail asset appears before its root" `Quick (fun () ->
            run_favorites_native_visibility ~media_rows:3 ~media_navigation:`Leaf_first ())
        ; Alcotest.test_case
            "returning root appearance precedes Back path"
            `Quick
            (fun () ->
               run_favorites_native_visibility
                 ~media_rows:3
                 ~media_navigation:`Restore_early
                 ())
        ; Alcotest.test_case "Detail range exit retires media ownership" `Quick (fun () ->
            run_favorites_native_visibility
              ~media_rows:3
              ~media_navigation:`Detail_range_exit
              ())
        ; Alcotest.test_case "review preview offscreen reference" `Quick (fun () ->
            run_favorites_native_visibility
              ~media_rows:3
              ~media_navigation:`Preview_offscreen
              ())
        ; Alcotest.test_case "Detail range reentry after media retirement" `Quick (fun () ->
            run_favorites_native_visibility
              ~media_rows:3
              ~media_navigation:`Detail_range_reentry
              ())
        ; Alcotest.test_case
            "Detail range exit preserves Timeline shared owner"
            `Quick
            (fun () ->
               run_favorites_native_visibility
                 ~media_rows:3
                 ~media_navigation:`Detail_shared
                 ())
        ; Alcotest.test_case "Detail range exit fences pending Acquire" `Quick (fun () ->
            run_favorites_native_visibility
              ~media_rows:3
              ~media_navigation:`Detail_pending
              ())
        ; Alcotest.test_case
            "Detail actual offscreen releases child media"
            `Quick
            (fun () ->
               run_favorites_native_visibility
                 ~media_rows:3
                 ~media_navigation:`Detail_offscreen
                 ())
        ; Alcotest.test_case "Detail retirement followed by graph reset" `Quick (fun () ->
            run_favorites_native_visibility
              ~media_rows:3
              ~media_navigation:`Detail_graph
              ())
        ; Alcotest.test_case "Detail offscreen preview retains until dismissal" `Quick (fun () ->
            run_favorites_native_visibility
              ~media_rows:3
              ~media_navigation:`Detail_preview
              ())
        ; Alcotest.test_case
            "preview closes while Detail still owns file"
            `Quick
            (fun () ->
               run_favorites_native_visibility
                 ~media_rows:3
                 ~media_navigation:`Preview_navigation
                 ())
        ; Alcotest.test_case "Detail pop retires its open preview" `Quick (fun () ->
            run_favorites_native_visibility
              ~media_rows:3
              ~media_navigation:`Preview_detail_pop
              ())
        ; Alcotest.test_case "graph reset retires open preview" `Quick (fun () ->
            run_favorites_native_visibility
              ~media_rows:3
              ~media_navigation:`Preview_graph
              ())
        ; Alcotest.test_case "late Failed preserves successful preview URL" `Quick (fun () ->
            run_favorites_native_visibility
              ~media_rows:3
              ~media_navigation:`Preview_invalidated
              ())
        ; Alcotest.test_case
            "repeated preview open and close does not leak"
            `Quick
            (fun () ->
               run_favorites_native_visibility
                 ~media_rows:3
                 ~media_navigation:`Preview_repeat
                 ())
        ; Alcotest.test_case "same UUID metadata preserves preview" `Quick (fun () ->
            run_favorites_native_visibility
              ~media_rows:3
              ~media_navigation:`Preview_replaced
              ())
        ; Alcotest.test_case
            "repeated offscreen preview selection remains valid"
            `Quick
            (fun () ->
               run_favorites_native_visibility
                 ~media_rows:3
                 ~media_navigation:`Preview_duplicate
                 ())
        ] )
    ; ( "stable media identity"
      , [ Alcotest.test_case
            "retained Timeline route transitions"
            `Quick
            test_timeline_media_identity_across_detail_routes
        ; Alcotest.test_case
            "bounded body and presentation replacement"
            `Quick
            test_timeline_media_bounded_body_and_owner_replacement
        ] )
    ; ( "reference Worker terminals"
      , [ Alcotest.test_case "outer Failed releases hydration" `Quick (fun () ->
            test_reference_outer_terminals false)
        ; Alcotest.test_case
            "outer Cancelled fences late return and drains"
            `Quick
            (fun () -> test_reference_outer_terminals true)
        ] )
    ; ( "initial timeline presentation"
      , [ Alcotest.test_case "waits for the complete bounded feed" `Quick
            (fun () -> run_favorites_native_visibility ~check_initial_feed:true ()) ] )
    ; ( "Timeline metadata"
      , [ Alcotest.test_case "Worker tags and local creator updates" `Quick
            (fun () -> run_favorites_native_visibility ~timeline_rows:50 ~check_timeline_metadata:true ()) ] )
    ; ( "Timeline filter scroll"
      , [ Alcotest.test_case "filter reset preserves scroll tokens" `Quick
            (fun () -> run_favorites_native_visibility ~check_filter_scroll_epoch:true ()) ] )
    ; ( "root navigation"
      , [ Alcotest.test_case "Timeline reselect ownership" `Quick
            (fun () -> run_favorites_native_visibility ~check_reselect:true ())
        ; Alcotest.test_case
            "native Favorites media visibility"
            `Quick
            test_favorites_native_visibility_retires_media
        ; Alcotest.test_case
            "draft, save, and graph lifetime"
            `Quick
            test_root_navigation_capture_lifecycle
        ] )
    ; ( "block identity adapter"
      , [ Alcotest.test_case
            "failure retains admission and state"
            `Quick
            test_block_identity_admission_boundary
        ; Alcotest.test_case
            "serialization and native entropy"
            `Quick
            test_block_identity_serialization_and_native_entropy
        ] )
    ; ( "attachment input recovery", [Alcotest.test_case "keeps original Diagnostics without input review controls" `Quick
        (fun()->run_favorites_native_visibility ~check_import_recovery:true())])
    ; ( "worker presentation"
      , [ Alcotest.test_case "phase labels" `Quick test_phase_names
        ; Alcotest.test_case
            "current diagnostic rows are preserved"
            `Quick
            test_current_diagnostic_rows
        ; Alcotest.test_case
            "graph lifecycle survives missing snapshot"
            `Quick
            test_missing_snapshot_keeps_graph_lifecycle_visible
        ; Alcotest.test_case
            "admission rows are compact"
            `Quick
            test_admission_rows_are_compact_and_complete
        ; Alcotest.test_case "byte formatting" `Quick test_byte_formatting
        ; Alcotest.test_case
            "admission refresh coalesces and fences"
            `Quick
            test_admission_refresh_coalesces_and_fences_generations
        ] )
    ]
;;
