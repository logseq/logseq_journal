module ID = Journal_worker_ids

type state =
  | Not_started
  | Idle
  | Attached
  | Stopping
  | Stopped
  | Terminal

module Lifecycle = struct
  type t =
    | Before_spawn
    | Spawning
    | Running of [ `Idle | `Attached ]
    | Shutting_down of [ `Stopping_session | `Joining | `Failed ]
    | Finished
    | Failed

  type input_event =
    | Start_requested
    | Domain_spawned
    | Domain_spawn_failed
    | Attach_requested
    | Session_finished
    | Loop_failed
    | Shutdown_requested
    | Shutdown_finished

  type start_error =
    | Busy
    | Not_running
    | Already_stopped
    | Unrecoverable

  type output_instruction =
    | Spawn_domain
    | Await_spawn
    | Start_ready
    | Start_rejected of start_error
    | Attach_session
    | Join_domain
    | Stop_session_and_join_domain
    | Await_shutdown

  type transition =
    { next : t
    ; effects : output_instruction list
    }

  type config = unit
  type init_error = |

  let initial () = Ok Before_spawn

  let phase = function
    | Before_spawn | Spawning -> Not_started
    | Running `Idle -> Idle
    | Running `Attached -> Attached
    | Shutting_down (`Stopping_session | `Joining) -> Stopping
    | Finished -> Stopped
    | Failed | Shutting_down `Failed -> Terminal
  ;;

  let step state event =
    let stay instruction = { next = state; effects = [ instruction ] } in
    let move next = { next; effects = [] } in
    let reject error = stay (Start_rejected error) in
    match event, state with
    | Start_requested, Before_spawn -> { next = Spawning; effects = [ Spawn_domain ] }
    | Start_requested, Spawning -> stay Await_spawn
    | Start_requested, Running `Idle -> stay Start_ready
    | Attach_requested, Running `Idle ->
      { next = Running `Attached; effects = [ Attach_session ] }
    | Attach_requested, (Before_spawn | Spawning) -> reject Not_running
    | (Start_requested | Attach_requested),
      (Running `Attached | Shutting_down (`Stopping_session | `Joining)) ->
      reject Busy
    | (Start_requested | Attach_requested), Finished -> reject Already_stopped
    | (Start_requested | Attach_requested), (Failed | Shutting_down `Failed) ->
      reject Unrecoverable
    | Domain_spawned, Spawning | Session_finished, Running `Attached ->
      move (Running `Idle)
    | Domain_spawn_failed, Spawning | Loop_failed, Running _ -> move Failed
    | Session_finished, Shutting_down `Stopping_session -> move (Shutting_down `Joining)
    | Loop_failed, Shutting_down _ -> move (Shutting_down `Failed)
    | Shutdown_requested, Before_spawn -> move Finished
    | Shutdown_requested, Spawning -> stay Await_spawn
    | Shutdown_requested, (Running `Idle | Failed) ->
      { next = Shutting_down `Joining; effects = [ Join_domain ] }
    | Shutdown_requested, Running `Attached ->
      { next = Shutting_down `Stopping_session; effects = [ Stop_session_and_join_domain ] }
    | Shutdown_requested, Shutting_down _ -> stay Await_shutdown
    | Shutdown_requested, Finished -> move Finished
    | Shutdown_finished, Shutting_down (`Joining | `Failed) -> move Finished
    | (Domain_spawned | Domain_spawn_failed | Session_finished | Loop_failed | Shutdown_finished),
      _ ->
      move state
  ;;

  let show = function
    | Before_spawn -> "not started"
    | Spawning -> "spawning"
    | Running `Idle -> "idle"
    | Running `Attached -> "attached"
    | Shutting_down `Joining -> "joining worker"
    | Shutting_down `Stopping_session -> "stopping session"
    | Shutting_down `Failed -> "joining failed worker"
    | Finished -> "stopped"
    | Failed -> "terminal"
  ;;

  let show_input_event = function
    | Start_requested -> "start requested"
    | Domain_spawned -> "domain spawned"
    | Domain_spawn_failed -> "domain spawn failed"
    | Attach_requested -> "attachment requested"
    | Session_finished -> "session finished"
    | Loop_failed -> "worker loop failed"
    | Shutdown_requested -> "shutdown requested"
    | Shutdown_finished -> "shutdown finished"
  ;;
end

module Test = struct
  include Lifecycle

  let precond state = function
    | Start_requested | Attach_requested | Shutdown_requested -> true
    | Domain_spawned | Domain_spawn_failed -> state = Spawning
    | Session_finished ->
      state = Running `Attached || state = Shutting_down `Stopping_session
    | Loop_failed ->
      (match phase state with
       | Idle | Attached | Stopping -> true
       | Not_started | Stopped | Terminal -> false)
    | Shutdown_finished -> state = Shutting_down `Joining || state = Shutting_down `Failed
  ;;

  let postcond before event { next; effects } =
    let unchanged = before = next in
    let observed = phase before in
    let after = phase next in
    let rejected_as error = unchanged && effects = [ Start_rejected error ] in
    if not (precond before event)
    then unchanged && effects = []
    else
      match event with
      | Start_requested ->
        (match observed with
         | Not_started ->
           if before = Spawning
           then unchanged && effects = [ Await_spawn ]
           else next = Spawning && effects = [ Spawn_domain ]
         | Idle -> unchanged && effects = [ Start_ready ]
         | Attached | Stopping -> rejected_as Busy
         | Stopped -> rejected_as Already_stopped
         | Terminal -> rejected_as Unrecoverable)
      | Attach_requested ->
        (match observed with
         | Idle -> after = Attached && effects = [ Attach_session ]
         | Not_started -> rejected_as Not_running
         | Attached | Stopping -> rejected_as Busy
         | Stopped -> rejected_as Already_stopped
         | Terminal -> rejected_as Unrecoverable)
      | Domain_spawned -> after = Idle && effects = []
      | Domain_spawn_failed -> next = Failed && effects = []
      | Session_finished ->
        effects = []
        && (if observed = Attached then after = Idle else next = Shutting_down `Joining)
      | Loop_failed ->
        effects = []
        && (if observed = Stopping then next = Shutting_down `Failed else next = Failed)
      | Shutdown_requested ->
        (match effects with
         | [] ->
           (observed = Not_started && before <> Spawning || observed = Stopped)
           && after = Stopped
         | [ Await_spawn ] -> unchanged && before = Spawning
         | [ Join_domain ] ->
           (observed = Idle || before = Failed) && next = Shutting_down `Joining
         | [ Stop_session_and_join_domain ] ->
           observed = Attached && next = Shutting_down `Stopping_session
         | [ Await_shutdown ] ->
           unchanged && (observed = Stopping || before = Shutting_down `Failed)
         | _ -> false)
      | Shutdown_finished -> after = Stopped && effects = []
  ;;

  let arb_input_event state =
    [ Start_requested
    ; Domain_spawned
    ; Domain_spawn_failed
    ; Attach_requested
    ; Session_finished
    ; Loop_failed
    ; Shutdown_requested
    ; Shutdown_finished
    ]
    |> List.filter (precond state)
    |> QCheck.oneof_list ~print:show_input_event
  ;;
end

type diagnostics =
  { state : state
  ; spawn_count : int
  ; join_count : int
  ; worker_domain_id : ID.Worker.domain_id option
  ; active_sessions : int
  ; peak_active_sessions : int
  ; idle_wait_count : int
  ; backend_run_count : int
  ; backend_running : bool
  ; coordinator_start_count : int
  ; active_coordinators : int
  ; peak_active_coordinators : int
  ; coordinator_yield_count : int
  ; configured_concurrency_limit : int option
  ; queued_requests : int
  ; active_request_fibers : int
  ; waiting_request_fibers : int
  ; active_handlers : int
  ; peak_active_handlers : int
  ; active_background_fibers : int
  ; peak_active_background_fibers : int
  ; logical_live_fibers : int
  ; request_queue_wait_count : int
  ; max_request_queue_wait_ns : int64
  ; handler_wall_count : int
  ; max_handler_wall_ns : int64
  ; cancellation_unwind_count : int
  ; max_cancellation_unwind_ns : int64
  ; session_cancellation_duration_ns : int64 option
  ; shutdown_duration_ns : int64 option
  ; backend_identity : string
  ; backend_version : string
  }

type startup_reply =
  { mutex : Mutex.t
  ; condition : Condition.t
  ; mutable result : (unit, string) result option
  }

type attachment =
  { startup : Journal_worker.Private.packed_startup
  ; client : Journal_worker.Private.packed_client
  ; reply : startup_reply
  }

type control =
  { mutex : Mutex.t
  ; condition : Condition.t
  ; mutable lifecycle : Lifecycle.t
  ; mutable pending_attachment : attachment option
  ; mutable current_client : Journal_worker.Private.packed_client option
  ; mutable crash_requested : bool
  ; mutable domain_handle : unit Domain.t option
  ; mutable worker_domain_id : ID.Worker.domain_id option
  ; mutable spawn_count : int
  ; mutable join_count : int
  ; mutable active_sessions : int
  ; mutable peak_active_sessions : int
  ; mutable idle_wait_count : int
  ; mutable backend_run_count : int
  ; mutable backend_running : bool
  ; mutable coordinator_start_count : int
  ; mutable active_coordinators : int
  ; mutable peak_active_coordinators : int
  ; mutable coordinator_yield_count : int
  ; mutable last_session_metrics : Journal_worker.Private.metrics option
  ; mutable next_generation : ID.Worker.generation
  ; mutable fail_next_spawn : exn option
  }

let control =
  { mutex = Mutex.create ()
  ; condition = Condition.create ()
  ; lifecycle = Result.get_ok (Lifecycle.initial ())
  ; pending_attachment = None
  ; current_client = None
  ; crash_requested = false
  ; domain_handle = None
  ; worker_domain_id = None
  ; spawn_count = 0
  ; join_count = 0
  ; active_sessions = 0
  ; peak_active_sessions = 0
  ; idle_wait_count = 0
  ; backend_run_count = 0
  ; backend_running = false
  ; coordinator_start_count = 0
  ; active_coordinators = 0
  ; peak_active_coordinators = 0
  ; coordinator_yield_count = 0
  ; last_session_metrics = None
  ; next_generation = ID.Worker.Generation.one
  ; fail_next_spawn = None
  }
;;

let with_control f =
  Mutex.lock control.mutex;
  Fun.protect ~finally:(fun () -> Mutex.unlock control.mutex) f
;;

let phase () = Lifecycle.phase control.lifecycle

(* The caller holds the control mutex and publishes any dependent resources
   before waking waiters. *)
let advance event =
  let { Lifecycle.next; effects } = Lifecycle.step control.lifecycle event in
  control.lifecycle <- next;
  effects
;;

let report event =
  match advance event with
  | [] -> Condition.broadcast control.condition
  | _ -> assert false
;;

let start_error = function
  | Lifecycle.Busy -> "Worker Domain session is already attached"
  | Not_running -> "Worker Domain did not start"
  | Already_stopped -> "Worker Domain subsystem is stopped"
  | Unrecoverable -> "Worker Domain subsystem is terminal"
;;

let signal_reply (reply : startup_reply) result =
  Mutex.lock reply.mutex;
  if Option.is_none reply.result
  then (
    reply.result <- Some result;
    Condition.broadcast reply.condition);
  Mutex.unlock reply.mutex
;;

let await_reply (reply : startup_reply) =
  Mutex.lock reply.mutex;
  while Option.is_none reply.result do
    Condition.wait reply.condition reply.mutex
  done;
  let result = Option.get reply.result in
  Mutex.unlock reply.mutex;
  result
;;

let set_terminal_from_loop exception_ =
  let module D = Logseq_db_types.Failure_diagnostic in
  let source = match exception_ with
    | Failure message | Invalid_argument message -> message
    | _ -> Printexc.to_string exception_ in
  let detail = D.of_source ~operation:"workerOperation" ~reason:"resourceFailed" source in
  let detail = if Option.is_some (D.decode source) || D.source_class detail <> "unknown"
    then detail else
    D.of_source ~operation:"workerOperation" ~reason:"resourceFailed" (Printexc.to_string exception_) in
  let error = D.message detail in
  with_control (fun () ->
    Option.iter
      (fun client -> Journal_worker.Private.fail_unrecoverable client error)
      control.current_client;
    Option.iter
      (fun attachment -> signal_reply attachment.reply (Error error))
      control.pending_attachment;
    control.pending_attachment <- None;
    control.current_client <- None;
    control.active_sessions <- 0;
    report Loop_failed)
;;

let coordinator_started () =
  with_control (fun () ->
    control.coordinator_start_count <- control.coordinator_start_count + 1;
    control.active_coordinators <- control.active_coordinators + 1;
    control.peak_active_coordinators
    <- Int.max control.peak_active_coordinators control.active_coordinators)
;;

let coordinator_stopped () =
  with_control (fun () ->
    control.active_coordinators <- control.active_coordinators - 1;
    Condition.broadcast control.condition)
;;

let run_coordinator environment session_switch attachment =
  coordinator_started ();
  Fun.protect ~finally:coordinator_stopped (fun () ->
    Journal_worker.Private.run_session
      attachment.startup
      ~environment
      ~session_switch
      ~on_startup:(signal_reply attachment.reply)
      ~on_idle_wait:(fun () ->
        with_control (fun () ->
          control.idle_wait_count <- control.idle_wait_count + 1;
          Condition.broadcast control.condition))
      ~on_yield:(fun () ->
        with_control (fun () ->
          control.coordinator_yield_count <- control.coordinator_yield_count + 1;
          Condition.broadcast control.condition)))
;;

let run_session environment attachment =
  Eio.Switch.run (fun session_switch ->
    Eio.Fiber.fork_promise ~sw:session_switch (fun () ->
      run_coordinator environment session_switch attachment)
    |> Eio.Promise.await_exn)
;;

let backend_started () =
  with_control (fun () ->
    control.backend_run_count <- control.backend_run_count + 1;
    control.backend_running <- true;
    Condition.broadcast control.condition)
;;

let backend_stopped () =
  with_control (fun () ->
    control.backend_running <- false;
    Condition.broadcast control.condition)
;;

let worker_loop environment =
  with_control (fun () ->
    control.worker_domain_id <- Some (ID.Worker.Domain_id.of_domain_id (Domain.self ()));
    Condition.broadcast control.condition);
  let rec await_action () =
    let attachment =
      with_control (fun () ->
        while
          Option.is_none control.pending_attachment
          && phase () <> Stopping
          && not control.crash_requested
        do
          Condition.wait control.condition control.mutex
        done;
        if control.crash_requested
        then (
          control.crash_requested <- false;
          failwith "Injected uncaught Worker Domain loop failure");
        (* A shutdown can stop a client before this loop claims it. The session
           still needs to settle startup and acknowledge that stop. *)
        let attachment = control.pending_attachment in
        control.pending_attachment <- None;
        attachment)
    in
    match attachment with
    | None -> ()
    | Some attachment ->
      let result = run_session environment attachment in
      let session_metrics = Journal_worker.Private.metrics attachment.client in
      with_control (fun () ->
        control.last_session_metrics <- Some session_metrics;
        control.current_client <- None;
        control.active_sessions <- 0;
        report Session_finished);
      (match result with
       | Journal_worker.Private.Session_startup_failed error ->
         signal_reply attachment.reply (Error error)
       | Session_stopped | Session_callback_failed _ -> ());
      await_action ()
  in
  await_action ()
;;

let worker_entrypoint () =
  (* Wait for the spawner to publish the Domain handle before reporting any
     backend activity or loop failure. *)
  with_control (fun () ->
    while phase () = Not_started do
      Condition.wait control.condition control.mutex
    done);
  try
    Journal_worker_eio_backend.run (fun environment ->
      backend_started ();
      Fun.protect ~finally:backend_stopped (fun () -> worker_loop environment))
  with
  | exception_ -> set_terminal_from_loop exception_
;;

let ensure_started () =
  let rec start_action () =
    match advance Start_requested with
    | [ Spawn_domain ] ->
      let injected_failure = control.fail_next_spawn in
      control.fail_next_spawn <- None;
      `Spawn injected_failure
    | [ Await_spawn ] ->
      Condition.wait control.condition control.mutex;
      start_action ()
    | [ Start_ready ] -> `Ready
    | [ Start_rejected error ] -> `Error (start_error error)
    | _ -> assert false
  in
  match with_control start_action with
  | `Ready -> Ok ()
  | `Error error -> Error error
  | `Spawn injected_failure ->
    (try
       Option.iter raise injected_failure;
       let domain = Domain.spawn worker_entrypoint in
       with_control (fun () ->
         control.domain_handle <- Some domain;
         control.spawn_count <- control.spawn_count + 1;
         report Domain_spawned);
       Ok ()
     with
     | exception_ ->
       let error = match exception_ with
         | Unix.Unix_error ((Unix.EACCES | Unix.EPERM), _, _) -> "worker.start.permissionDenied"
         | Unix.Unix_error (Unix.ENOSPC, _, _) -> "worker.start.noSpace"
         | Invalid_argument _ -> "worker.start.invalidArgument"
         | Sys_error _ | Unix.Unix_error _ -> "worker.start.systemError"
         | Failure _ -> "worker.start.failure"
         | _ -> "worker.start.unknown" in
       with_control (fun () -> report Domain_spawn_failed);
       Error error)
;;

let fresh_generation () =
  with_control (fun () ->
    let generation = control.next_generation in
    if ID.Worker.Generation.equal generation ID.Worker.Generation.max_value
    then failwith "Worker generation counter exhausted"
    else control.next_generation <- ID.Worker.Generation.succ generation;
    generation)
;;

let start ~runtime_epoch service config =
  match ensure_started () with
  | Error _ as error -> error
  | Ok () ->
    let generation = fresh_generation () in
    let client, startup =
      Journal_worker.Private.prepare
        ~runtime_epoch
        ~worker_generation:generation
        service
        config
    in
    let packed_client = Journal_worker.Private.pack_client client in
    let reply =
      { mutex = Mutex.create (); condition = Condition.create (); result = None }
    in
    let attached =
      with_control (fun () ->
        match advance Attach_requested with
        | [ Attach_session ] ->
          control.current_client <- Some packed_client;
          control.pending_attachment <- Some { startup; client = packed_client; reply };
          control.active_sessions <- 1;
          control.peak_active_sessions <- Int.max control.peak_active_sessions 1;
          Condition.broadcast control.condition;
          Ok ()
        | [ Start_rejected error ] -> Error (start_error error)
        | _ -> assert false)
    in
    (match attached with
     | Error _ as error -> error
     | Ok () ->
       (match await_reply reply with
        | Ok () -> Ok client
        | Error error ->
          with_control (fun () ->
            while phase () = Attached do
              Condition.wait control.condition control.mutex
            done);
          Error error))
;;

let stop client =
  Journal_worker.Private.request_stop client;
  Journal_worker.Private.await_stopped client;
  with_control (fun () ->
    while phase () = Attached do
      Condition.wait control.condition control.mutex
    done)
;;

let diagnostics () =
  with_control (fun () ->
    let current_metrics =
      Option.map Journal_worker.Private.metrics control.current_client
    in
    let session_metrics =
      match current_metrics, control.last_session_metrics with
      | Some metrics, _ | None, Some metrics -> Some metrics
      | None, None -> None
    in
    let metric get default = Option.fold ~none:default ~some:get session_metrics in
    let active_request_fibers = metric (fun metrics -> metrics.active_request_fibers) 0 in
    let active_background_fibers =
      metric (fun metrics -> metrics.active_background_fibers) 0
    in
    { state = phase ()
    ; spawn_count = control.spawn_count
    ; join_count = control.join_count
    ; worker_domain_id = control.worker_domain_id
    ; active_sessions = control.active_sessions
    ; peak_active_sessions = control.peak_active_sessions
    ; idle_wait_count = control.idle_wait_count
    ; backend_run_count = control.backend_run_count
    ; backend_running = control.backend_running
    ; coordinator_start_count = control.coordinator_start_count
    ; active_coordinators = control.active_coordinators
    ; peak_active_coordinators = control.peak_active_coordinators
    ; coordinator_yield_count = control.coordinator_yield_count
    ; configured_concurrency_limit =
        Option.map
          (fun (metrics : Journal_worker.Private.metrics) ->
             metrics.configured_concurrency_limit)
          current_metrics
    ; queued_requests = metric (fun metrics -> metrics.queued_requests) 0
    ; active_request_fibers
    ; waiting_request_fibers = metric (fun metrics -> metrics.waiting_request_fibers) 0
    ; active_handlers = metric (fun metrics -> metrics.active_handlers) 0
    ; peak_active_handlers = metric (fun metrics -> metrics.peak_active_handlers) 0
    ; active_background_fibers
    ; peak_active_background_fibers =
        metric (fun metrics -> metrics.peak_active_background_fibers) 0
    ; logical_live_fibers =
        (if control.backend_running then 1 else 0)
        + control.active_coordinators
        + active_request_fibers
        + active_background_fibers
    ; request_queue_wait_count =
        metric (fun metrics -> metrics.request_queue_wait_count) 0
    ; max_request_queue_wait_ns =
        metric (fun metrics -> metrics.max_request_queue_wait_ns) 0L
    ; handler_wall_count = metric (fun metrics -> metrics.handler_wall_count) 0
    ; max_handler_wall_ns = metric (fun metrics -> metrics.max_handler_wall_ns) 0L
    ; cancellation_unwind_count =
        metric (fun metrics -> metrics.cancellation_unwind_count) 0
    ; max_cancellation_unwind_ns =
        metric (fun metrics -> metrics.max_cancellation_unwind_ns) 0L
    ; session_cancellation_duration_ns =
        metric (fun metrics -> metrics.session_cancellation_duration_ns) None
    ; shutdown_duration_ns = metric (fun metrics -> metrics.shutdown_duration_ns) None
    ; backend_identity = "eio_posix"
    ; backend_version = "1.2"
    })
;;

let await_state state =
  with_control (fun () ->
    while phase () <> state do
      Condition.wait control.condition control.mutex
    done)
;;

let await_idle_wait_count count =
  with_control (fun () ->
    while control.idle_wait_count < count do
      Condition.wait control.condition control.mutex
    done)
;;

let final_shutdown () =
  let rec shutdown_action () =
    let join client =
      Option.iter Journal_worker.Private.request_stop_packed client;
      Condition.broadcast control.condition;
      Some (control.domain_handle, client)
    in
    match advance Shutdown_requested with
    | [] ->
      Condition.broadcast control.condition;
      None
    | [ Await_spawn ] | [ Await_shutdown ] ->
      Condition.wait control.condition control.mutex;
      shutdown_action ()
    | [ Join_domain ] -> join None
    | [ Stop_session_and_join_domain ] -> join control.current_client
    | _ -> assert false
  in
  match with_control shutdown_action with
  | None -> ()
  | Some (handle, client) ->
    Option.iter Journal_worker.Private.await_stopped_packed client;
    Option.iter Domain.join handle;
    with_control (fun () ->
      if Option.is_some handle then control.join_count <- 1;
      control.current_client <- None;
      control.pending_attachment <- None;
      control.active_sessions <- 0;
      report Shutdown_finished)
;;

let crash_worker_loop () =
  with_control (fun () ->
    match phase () with
    | Idle ->
      control.crash_requested <- true;
      Condition.broadcast control.condition
    | Not_started | Attached | Stopping | Stopped | Terminal ->
      invalid_arg "Journal_worker_runtime.For_testing.crash_worker_loop requires Idle")
;;

let fail_next_spawn exception_ =
  with_control (fun () ->
    match control.lifecycle with
    | Lifecycle.Before_spawn -> control.fail_next_spawn <- Some exception_
    | _ ->
      invalid_arg
        "Journal_worker_runtime.For_testing.fail_next_spawn requires Not_started")
;;

module For_testing = struct
  let diagnostics = diagnostics
  let await_state = await_state
  let await_idle_wait_count = await_idle_wait_count
  let final_shutdown = final_shutdown
  let crash_worker_loop = crash_worker_loop
  let fail_next_spawn = fail_next_spawn
end
