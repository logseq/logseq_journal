open Logseq_db_worker_lui
module Background = Journal_background
module Session = Journal_worker_session
module Service = Session.Service
module Worker = Journal_worker
module Cognito = Journal_cognito_session

let check label = Alcotest.(check bool) label true

let await pump label ready =
  let deadline = Unix.gettimeofday () +. 5. in
  let rec loop () =
    pump ();
    if not (ready ()) then (
      if Unix.gettimeofday () >= deadline then Alcotest.fail label;
      Unix.sleepf 0.001;
      loop ())
  in
  loop ()
;;

let config origin support =
  Logseq_db_worker.Config.create
    ~application_support_directory:support
    ~target:(Managed_sync { base_url = origin })
    ~compatibility_profile:Logseq_65_33_or_newer
    ~response_budget_bytes:262_144 ~default_page_size:25
  |> Result.get_ok
;;

let rec remove_tree path =
  match (Unix.lstat path).st_kind with
  | Unix.S_DIR ->
    Array.iter (fun name -> remove_tree (Filename.concat path name)) (Sys.readdir path);
    Unix.rmdir path
  | _ -> Unix.unlink path
;;

let with_support_directory test () =
  let support = Filename.temp_dir "journal-background-test-" "" in
  Fun.protect
    ~finally:(fun () -> remove_tree support)
    (fun () -> test support)
;;

let test_headless_and_ui support =
  let origin = "https://example.invalid" in
  let graph_id =
    Journal_graph_runtime.Worker.Uuid.of_string "94000000-0000-4000-8000-000000000001"
    |> Result.get_ok
  in
  let config = config origin support in
  let entered_binding = Atomic.make false in
  let hold_binding = Atomic.make false in
  let suspended = Atomic.make false in
  let restored = Atomic.make 0 in
  let timeline = Atomic.make false in
  let shutdown = Atomic.make false in
  let fixture =
    Worker.Service.create ~push_topic_count:9 ~concurrency:Serial
      ~init:(fun _ _ -> Ok ())
      ~handle:(fun context () request ->
        (match request with
         | Service.Client_command (Set_foreground false) -> Atomic.set suspended true
         | Client_command (Restore_local_account _) ->
           let attempt = Atomic.fetch_and_add restored 1 in
           if attempt < 2 then (
             let snapshot : Service.snapshot =
               { sync_phase = Failed; catalog = []; selected_graph = Some graph_id
               ; resident_graphs = []; resident_scopes = []; applied_server_t = None
               ; timeline_presentation_pending = false; local_deletion = None
               ; unlock = Unlock_failed (Retry_preparation "local mirror could not be opened")
               ; last_error = None; last_error_attention = None
               ; startup =
                   { authenticated = false; local_access = Local_unavailable Local_restore_failed
                   ; network_phase = Local_only; catalog_loading = false; awaiting_selection = false
                   ; restoring_local = false; bootstrapping = false; awaiting_e2ee_password = false
                   ; failure = Some During_local_restore
                   ; account_generation = 2; graph_generation = 0; presentation_generation = 0
                   }
               }
             in
             let snapshot = if attempt = 1 then snapshot else
               { snapshot with sync_phase = Offline; unlock = Unlock_inactive
               ; startup = { snapshot.startup with account_generation = 1; bootstrapping = true
                           ; local_access = Local_pending; failure = None } } in
             Worker.Request_context.emit context ~topic:Service.manager_topic
               (Service.Client_state_changed { snapshot; diagnostics = { groups = [] } }))
         | Client_command (Acknowledge_timeline_presented _) -> Atomic.set timeline true
         | _ -> ());
        Ok Service.Client_command_completed)
      ~shutdown:(fun () -> Atomic.set shutdown true) ()
  in
  let owner =
    let unsupported = Error (Cognito.Failure `Null) in
    Cognito.create ~now:Unix.gettimeofday
      { configuration = (fun () -> Ok { issuer = origin; client_id = "fixture"; redirect_uri = "app:test" })
      ; load = (fun () -> Ok (Some {|{"idToken":"id","accessToken":"access","refreshToken":"refresh","userID":"fixture","issuer":"https://example.invalid","clientID":"fixture","expiresAt":4000000000}|}))
      ; save = (fun _ -> unsupported); clear = (fun () -> Ok ())
      ; retire_legacy = (fun () -> Ok ()); changed = ignore
      ; request = (fun _ _ -> unsupported)
      ; verify_rs256 = (fun ~modulus:_ ~exponent:_ ~message:_ ~signature:_ -> unsupported)
      }
  in
  let headless_wakeups = Atomic.make 0 in
  let clock = Atomic.make 100. in
  let start () =
    Background.start ~monotonic_now:(fun () -> Atomic.get clock)
      ~service:fixture ~config ~cognito:owner
      ~load_binding:(fun () ->
        Atomic.set entered_binding true;
        while Atomic.get hold_binding do Thread.delay 0.001 done;
        Ok (Some ("fixture", origin)))
      ~wakeup:(fun () -> Atomic.incr headless_wakeups) ()
    |> Result.get_ok
  in
  let client = ref None in
  let roots = ref 0 in
  let platform_timeline = ref false in
  let binding_requested = ref false in
  let hooks = Application.For_testing.app_with_service fixture
      ~on_client:(fun value -> client := Some value)
      ~on_platform_request:(fun request ->
        if Bytes.length request >= 8 then
          match Bytes.get_uint16_le request 6 with
          | 20 -> binding_requested := true
          | 22 -> platform_timeline := true
          | _ -> ())
      ~on_view_region:(fun _ -> incr roots) in
  let background = start () in
  let session = Background.session background in
  let pump () = Background.pump background in
  let deliver task_id = Background.deliver background ~task_id in
  let outcome ?next_wake id reason =
    let received = ref None in
    await pump "task outcome" (fun () ->
      received := Background.take_outcome background;
      Option.is_some !received);
    match !received with
    | Some outcome ->
      check "matching task and reason" (outcome.task_id = id && outcome.reason = reason);
      Option.iter (fun wake -> check "matching retry decision" (outcome.next_wake = wake)) next_wake
    | None -> assert false
  in
  Fun.protect
    ~finally:(fun () ->
      Atomic.set hold_binding false;
      ignore (hooks.dispose () : string);
      Background.stop background)
    (fun () ->
      await pump "cold worker suspends" (fun () -> Atomic.get suspended);
      check "no UI root before foreground init" (!roots = 0 && hooks.pump () = "");
      check "cold worker did not admit Timeline" (not (Atomic.get timeline));
      Atomic.set hold_binding true;
      check "accept task while headless" (deliver 1L);
      await pump "begin binding verification" (fun () -> Atomic.get entered_binding);
      check "unknown task has no expiration wake" (Background.expire background ~task_id:2L = None);
      let wake = Background.expire background ~task_id:1L in
      check "live task returns a retry" (wake = Some (After_seconds 300));
      check "queued outcome retains its expiration wake" (Background.expire background ~task_id:1L = wake);
      outcome ?next_wake:wake 1L System_expired;
      check "consumed outcome has no expiration wake" (Background.expire background ~task_id:1L = None);
      check "reject duplicate task" (not (deliver 1L));
      check "no duplicate outcome" (Background.take_outcome background = None);
      Atomic.set hold_binding false;
      check "accept restore" (deliver 2L);
      await pump "account bootstrap reached controller" (fun () ->
        Option.exists (fun state -> state.Service.snapshot.startup.bootstrapping)
          (Session.manager session));
      check "bootstrap waits for a stable snapshot" (Background.take_outcome background = None);
      let payload = Journal_startup.encode config |> Result.get_ok |> Bytes.to_string in
      check "no mount or Timeline admission during restore"
        (!roots = 0 && hooks.pump () = "" && not !platform_timeline && not (Atomic.get timeline));
      check "foreground mount patch" (hooks.init 2 2 payload <> "");
      check "foreground reused the headless worker"
        (Option.exists ((==) (Session.client session)) !client);
      outcome 2L Foreground_active;
      let incompatible = { config with target = Managed_sync { base_url = "https://other.invalid" } } in
      check "worker rejects different startup config"
        (Session.acquire Headless fixture incompatible = Error "worker.session.incompatibleConfiguration");
      let headless_events = ref [] in
      let foreground_events = ref [] in
      let foreground_wakeups = Atomic.make 0 in
      let unsubscribe_headless = Session.subscribe session ~wakeup:ignore
          (fun event -> headless_events := event :: !headless_events) in
      let unsubscribe_foreground = Session.subscribe session
          ~wakeup:(fun () -> Atomic.incr foreground_wakeups)
          (fun event -> foreground_events := event :: !foreground_events) in
      let request () =
        match Session.send session (Service.Client_command (Set_foreground (Session.foreground session))) with
        | Accepted id -> id
        | _ -> Alcotest.fail "worker refused test request"
      in
      let contains id = List.exists (function
        | Worker.Response { request_id; _ } -> id = request_id
        | _ -> false) in
      let before_headless = Atomic.get headless_wakeups in
      let before_foreground = Atomic.get foreground_wakeups in
      let first = request () in
      await (fun () -> ignore (hooks.pump () : string)) "both owners observe one response"
        (fun () -> contains first !headless_events && contains first !foreground_events
                   && Atomic.get headless_wakeups > before_headless
                   && Atomic.get foreground_wakeups > before_foreground);
      unsubscribe_foreground ();
      ignore (hooks.dispose () : string);
      let second = request () in
      await pump "headless worker still processes output" (fun () -> contains second !headless_events);
      check "disposed owner no longer consumes events"
        (not (contains second !foreground_events) && hooks.pump () = "" && not (Atomic.get shutdown));
      unsubscribe_headless ();
      check "accept task before mirror restore fails" (deliver 3L);
      outcome ~next_wake:(After_seconds 300) 3L Local_restore_failed;
      check "terminal log retains the failed restore target after outcome consumption"
        (Background.target_graph background ~task_id:3L = Some graph_id);
      binding_requested := false;
      ignore (hooks.init 2 2 payload : string);
      let pump_ui () = ignore (hooks.pump () : string) in
      await pump_ui "foreground requests its saved binding" (fun () -> !binding_requested);
      let body = Printf.sprintf {|{"userId":"fixture","managedSyncOrigin":"%s"}|} origin in
      let reply = Bytes.make (32 + String.length body) '\000' in
      Bytes.blit_string "LJP2" 0 reply 0 4;
      Bytes.set_uint16_le reply 4 2;
      Bytes.set_uint16_le reply 6 21;
      Bytes.set_int32_le reply 24 (Int32.of_int (String.length body));
      Bytes.blit_string body 0 reply 32 (String.length body);
      hooks.platform_response (Bytes.to_string reply);
      await pump_ui "foreground retries the failed headless restore" (fun () -> Atomic.get restored = 3);
      ignore (hooks.dispose () : string);
      Atomic.set hold_binding true;
      Atomic.set entered_binding false;
      check "accept task before sign-out" (deliver 4L);
      await pump "verification in flight" (fun () -> Atomic.get entered_binding);
      check "overlapping task queues a busy outcome" (deliver 5L);
      check "unverified and busy deliveries do not inherit the last graph"
        (Background.target_graph background ~task_id:4L = None
         && Background.target_graph background ~task_id:5L = None);
      ignore (Cognito.sign_out owner |> Result.get_ok : unit);
      check "queued wake cannot rearm after sign-out"
        (Background.expire background ~task_id:5L = Some No_wake);
      outcome ~next_wake:No_wake 5L Revoked;
      check "expiration respects sign-out" (Background.expire background ~task_id:4L = Some No_wake);
      outcome ~next_wake:No_wake 4L Revoked;
      check "accept task with a soft deadline" (deliver 6L);
      Atomic.set clock 200.;
      outcome 6L Deadline_elapsed;
      Atomic.set hold_binding false;
      ignore (hooks.init 2 2 payload : string);
      Background.stop background;
      let attached = start () in
      Fun.protect ~finally:(fun () -> Background.stop attached) (fun () ->
        check "headless reused a foreground-owned worker"
          (Session.client (Background.session attached) == Session.client session)))
;;

let test_initial_wake_demand support =
  let origin = "https://example.invalid" in
  let status = Atomic.make (true, false, false) in
  let credential_calls = Atomic.make 0 in
  let unexpected () =
    Atomic.incr credential_calls;
    Error (Cognito.Failure `Null)
  in
  let owner =
    Cognito.create ~now:Unix.gettimeofday
      { configuration = unexpected
      ; load = unexpected
      ; save = (fun _ -> unexpected ()); clear = unexpected
      ; retire_legacy = unexpected; changed = ignore
      ; request = (fun _ _ -> unexpected ())
      ; verify_rs256 = (fun ~modulus:_ ~exponent:_ ~message:_ ~signature:_ -> unexpected ())
      }
  in
  let fixture =
    Worker.Service.create ~push_topic_count:9 ~concurrency:Serial
      ~init:(fun _ _ -> Ok ())
      ~handle:(fun context () request ->
        (match request with
         | Service.Get_graph_state ->
           let authenticated, restoring_local, bootstrapping = Atomic.get status in
           let startup : Service.startup_facts =
             { authenticated; local_access = Local_pending
             ; network_phase = Local_only; catalog_loading = false; awaiting_selection = false
             ; restoring_local; bootstrapping; awaiting_e2ee_password = false
             ; failure = None; account_generation = 1; graph_generation = 0
             ; presentation_generation = 0
             }
           in
           let snapshot : Service.snapshot =
             { sync_phase = Offline; catalog = []; selected_graph = None
             ; resident_graphs = []; resident_scopes = []; applied_server_t = None
             ; timeline_presentation_pending = false; local_deletion = None
             ; unlock = Unlock_inactive; last_error = None; last_error_attention = None; startup
             }
           in
           Worker.Request_context.emit context ~topic:Service.manager_topic
             (Service.Client_state_changed { snapshot; diagnostics = { groups = [] } })
         | Client_command (Set_foreground false) -> ()
         | _ -> failwith "Initial wake query sent an unexpected worker request");
        Ok Service.Client_command_completed)
      ~shutdown:ignore ()
  in
  let background =
    Background.start ~service:fixture ~config:(config origin support) ~cognito:owner
      ~load_binding:unexpected ~wakeup:ignore ()
    |> Result.get_ok
  in
  let session = Background.session background in
  Fun.protect ~finally:(fun () -> Background.stop background) (fun () ->
    let demand () = Background.recommended_next_wake background in
    let publish ?(restoring = false) ?(bootstrap = false) value =
      Atomic.set status (value, restoring, bootstrap);
      (match Session.send session Service.Get_graph_state with
       | Accepted _ -> ()
       | _ -> Alcotest.fail "worker refused snapshot request");
      await (fun () -> Background.pump background) "account snapshot observed" (fun () ->
        Option.exists (fun state ->
          let startup = state.Service.snapshot.startup in
          (startup.authenticated, startup.restoring_local, startup.bootstrapping) = Atomic.get status)
          (Session.manager session))
    in
    check "missing manager preserves demand" (demand () = After_seconds 600);
    publish ~restoring:true false;
    check "local restore preserves demand" (demand () = After_seconds 600);
    publish ~bootstrap:true false;
    check "bootstrap preserves demand" (demand () = After_seconds 600);
    publish true;
    check "authenticated account requests the normal interval even without a selected graph"
      (demand () = After_seconds 600);
    publish false;
    check "signed-out snapshot requests no wake" (demand () = No_wake);
    publish true;
    let terminal =
      "workerOperation: Resource could not be opened. Cause: Operation timed out.\n\
       workerOperation: Resource could not be opened. Cause: SQLite database is locked."
    in
    Worker.Private.fail_unrecoverable
      (Worker.Private.pack_client (Session.client session)) terminal;
    check "terminal worker requests no wake before the terminal event is pumped"
      (demand () = No_wake);
    check "initial wake query never contacts the credential owners" (Atomic.get credential_calls = 0);
    check "initial wake query produces no task outcome" (Background.take_outcome background = None);
    check "two terminal outcomes queued"
      (Background.deliver background ~task_id:1L && Background.deliver background ~task_id:2L);
    let first = Option.get (Background.take_outcome background) in
    check "first queued task retains the primary failure before shutdown"
      (first.task_id = 1L && first.reason = Worker_unavailable && first.next_wake = After_seconds 300
       && match Background.worker_failure background ~task_id:first.task_id with
          | Some detail -> String.ends_with ~suffix:"Operation timed out" (detail :> string)
          | None -> false))
;;

let () =
  at_exit Journal_worker_runtime.For_testing.final_shutdown;
  Alcotest.run "Journal background"
    [ "shared runtime",
      [ Alcotest.test_case "headless tasks and foreground ownership" `Quick
          (with_support_directory test_headless_and_ui)
      ; Alcotest.test_case "foreground exit reads current wake demand" `Quick
          (with_support_directory test_initial_wake_demand)
      ]
    ]
