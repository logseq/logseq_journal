module Session = Journal_worker_session
module Service = Session.Service
module Worker = Journal_worker
module Sync = Logseq_sync_pure_reducer.Core
module Cognito = Journal_cognito_session

type reason =
  | Completed
  | Foreground_active
  | Authentication_required
  | Unlock_required
  | Storage_unavailable
  | Local_restore_failed
  | Ineligible
  | System_expired
  | Deadline_elapsed
  | Revoked
  | Busy
  | Worker_unavailable

type next_wake = No_wake | After_seconds of int
type outcome = { task_id : int64; reason : reason; success : bool; next_wake : next_wake }

type phase =
  | Verifying of (string, reason) result option Atomic.t
  | Restoring of { user_id : string; after_generation : int option }
  | Reopening of Sync.graph_scope
  | Reconciling of
      { graph : Sync.graph_scope
      ; request_id : Journal_worker_ids.Worker.request_id
      ; mutable acknowledged : bool
      }
  | Granted of Sync.background_task
  | Reading_unread of
      { task : Sync.background_task
      ; request_id : Journal_worker_ids.Worker.request_id
      ; publish : Service.graph_id Rrbvec.t -> unit
      }

type delivery =
  { task_id : int64
  ; soft_deadline : float
  ; authority_generation : int64
  ; live : bool Atomic.t
  ; mutable phase : phase
  }

type t =
  { session : Session.t
  ; unread : Service.asset_scope -> (Service.request * (Service.graph_id Rrbvec.t -> unit)) option
  ; cognito : Cognito.t
  ; origin : string
  ; load_binding : unit -> ((string * string) option, Cognito.error) result
  ; monotonic_now : unit -> float
  ; wakeup : unit -> unit
  ; mutable active : delivery option
  ; mutable last_delivered : int64
  ; mutable last_target : (int64 * Service.graph_id) option
  ; mutable pending_expiration : Sync.background_task option
  ; mutable credential_owner : int64 option
  ; mutable worker_terminal : bool
  ; mutable unsubscribe : unit -> unit
  ; mutable stopped : bool
  ; outcomes : (int64 * outcome) Queue.t
  }

let session t = t.session
let target_graph t ~task_id =
  match t.last_target with
  | Some (id, graph_id) when id = task_id -> Some graph_id
  | _ -> None
;;

let current_authority t = Cognito.authority_generation t.cognito

let current_outcome t (generation, outcome) =
  if generation = current_authority t then outcome
  else { outcome with reason = Revoked; success = false; next_wake = No_wake }
;;

let take_outcome t = Option.map (current_outcome t) (Queue.take_opt t.outcomes)
let monotonic_now () = Int64.to_float (Mtime_clock.elapsed_ns ()) *. 1e-9

let run_budget_seconds = 20.
let normal_wake = After_seconds 600

let needs_unlock (snapshot : Service.snapshot) =
  let s = snapshot.startup in
  let unlocking =
    match snapshot.unlock with
    | Service.Unlock.(Unlock_challenge _ | Unlock_running _ | Unlock_bootstrapping _
                     | Unlock_failed (Retry_password _)) -> true
    | _ -> false
  in
  unlocking || s.awaiting_e2ee_password || s.failure = Some During_e2ee
     || s.local_access = Local_unavailable Local_key_unavailable
;;

let recovering (startup : Service.startup_facts) =
  startup.restoring_local || startup.catalog_loading || startup.bootstrapping
;;

let recommended_next_wake t =
  if t.stopped || t.worker_terminal || Worker.Private.is_stopping (Session.client t.session)
  then No_wake
  else match Session.manager t.session with
  | None -> normal_wake
  | Some { snapshot; _ } ->
    let startup = snapshot.startup in
    if needs_unlock snapshot || snapshot.local_deletion <> None then No_wake
    else if recovering startup then normal_wake
    else match startup.local_access with
    | Local_unavailable Local_restore_failed when startup.failure = Some During_local_restore ->
      After_seconds 300
    | Local_unavailable Local_catalog_unavailable when startup.failure = Some During_catalog ->
      After_seconds 300
    | Local_unavailable (No_local_account | Local_catalog_unavailable | Local_mirror_unavailable) -> No_wake
    | Local_available when snapshot.selected_graph <> None -> normal_wake
    | _ when startup.authenticated || startup.account_generation = 0 -> normal_wake
    | _ -> No_wake
;;

let decision = function
  | Completed | Foreground_active -> true, normal_wake
  | Storage_unavailable | Local_restore_failed | System_expired | Deadline_elapsed | Busy
  | Worker_unavailable -> false, After_seconds 300
  | Authentication_required | Unlock_required | Ineligible | Revoked -> false, No_wake
;;

let report t generation task_id reason =
  let success, next_wake = decision reason in
  Queue.add (generation, { task_id; reason; success; next_wake }) t.outcomes;
  t.wakeup ()
;;

let finish t (delivery : delivery) reason =
  Atomic.set delivery.live false;
  t.active <- None;
  report t delivery.authority_generation delivery.task_id reason
;;

let post t command = Session.send t.session (Service.Client_command command)

let flush_expiration t =
  Option.iter (fun task ->
    match post t (Background_expired task) with
    | Accepted _ | Stopping -> t.pending_expiration <- None
    | Full | Not_ready -> ())
    t.pending_expiration
;;

let interrupt t delivery reason =
  (match delivery.phase with
   | Granted task -> t.pending_expiration <- Some task; flush_expiration t
   | Reading_unread read -> Worker.cancel (Session.client t.session) ~request_id:read.request_id
   | Verifying _ | Restoring _ | Reopening _ | Reconciling _ -> ());
  finish t delivery reason
;;

let result_reason : Sync.background_result -> reason = function
  | Completed -> Completed
  | System_expired -> System_expired
  | Soft_deadline_elapsed -> Deadline_elapsed
  | Revoked -> Revoked
;;

let still_current t (task : Sync.background_task) =
  not (Session.foreground t.session)
  && Session.lifecycle_generation t.session = task.lifecycle_generation
  && Option.exists (fun state ->
       let snapshot = state.Service.snapshot in
       snapshot.selected_graph = Some task.graph.graph_id
       && List.mem task.graph snapshot.resident_scopes)
       (Session.manager t.session)
;;

let unread_result t delivery task =
  if delivery.authority_generation <> current_authority t then Revoked
  else if Session.foreground t.session then Foreground_active
  else if not (still_current t task) then Revoked
  else Completed
;;

let best_effort_unread action =
  try action () with exn ->
    Printf.eprintf "Journal background unread: %s\n%!" (Printexc.to_string exn);
    None
;;

let read_unread t delivery task =
  let reason = unread_result t delivery task in
  if reason <> Completed || t.monotonic_now () >= delivery.soft_deadline
  then finish t delivery reason
  else match best_effort_unread (fun () -> t.unread task.graph) with
  | None -> finish t delivery Completed
  | Some (request, publish) ->
    match Session.send t.session request with
    | Accepted request_id -> delivery.phase <- Reading_unread { task; request_id; publish }
    | Full | Not_ready | Stopping -> finish t delivery Completed
;;

let on_event t = function
  | Worker.Push { payload = Service.Background_finished outcomes; _ } ->
    Rrbvec.iter (fun (task, result) ->
      match t.active with
      | Some ({ phase = Granted granted; _ } as delivery) when granted = task ->
        let reason =
          if delivery.authority_generation <> current_authority t
          then Revoked else result_reason result
        in
        if reason = Completed
        then read_unread t delivery task
        else finish t delivery reason
      | _ -> ()) outcomes
  | Response { request_id; outcome; _ } ->
    (match t.active with
     | Some ({ phase = Reading_unread read; _ } as delivery) when read.request_id = request_id ->
       let reason = unread_result t delivery read.task in
       if reason = Completed && t.monotonic_now () < delivery.soft_deadline then (
         match outcome with
         | Completed (Service.Timeline_unread roots) ->
           ignore (best_effort_unread (fun () -> read.publish roots; None))
         | Failed message -> Printf.eprintf "Journal background unread: %s\n%!" message
         | _ -> ());
       finish t delivery reason
     | Some ({ phase = Reconciling reconciliation; _ } as delivery)
       when reconciliation.request_id = request_id ->
       (match outcome with
        | Completed Service.Client_command_completed -> reconciliation.acknowledged <- true
        | _ -> finish t delivery Worker_unavailable)
     | _ -> ())
  | Terminal _ -> t.worker_terminal <- true
  | _ -> ()
;;

let start ?(monotonic_now = monotonic_now) ?(unread = fun _ -> None)
    ~service ~config ~cognito ~load_binding ~wakeup () =
  Result.map (fun session ->
    let (Logseq_db_worker.Config.Managed_sync { base_url }) = config.Logseq_db_worker.Config.target in
    let t =
      { session; unread; cognito; origin = base_url; load_binding; monotonic_now; wakeup; active = None
      ; last_delivered = 0L; last_target = None; pending_expiration = None; credential_owner = None
      ; worker_terminal = false; unsubscribe = ignore; stopped = false; outcomes = Queue.create ()
      }
    in
    t.unsubscribe <- Session.subscribe session ~wakeup (on_event t);
    Cognito.set_authority_wakeup cognito wakeup;
    t)
    (Session.acquire Headless service config)
;;

let verification_error = function
  | Cognito.Cancelled -> Revoked
  | Authentication_required -> Authentication_required
  | Failure (`Assoc fields) ->
    let field name = List.assoc_opt name fields in
    (match field "category", field "source", field "reason" with
     | Some (`String ("storage" | "unavailable")), _, _ -> Storage_unavailable
     | Some (`String "invalidToken"), Some (`String "tokenValidation"),
       Some (`String "signingKeyMissing") -> Worker_unavailable
     | Some (`String "invalidToken"), Some (`String ("token" | "jwks")),
       Some (`String ("responseShape" | "responseTooLarge")) -> Worker_unavailable
     | Some (`String ("invalidToken" | "invalidGrant")), _, _ -> Authentication_required
     | _ -> Worker_unavailable)
  | Failure _ -> Worker_unavailable
;;

let verify t =
  let open Result in
  let ( let* ) = bind in
  let* binding = map_error verification_error (t.load_binding ()) in
  let* user_id, origin = match binding with Some binding -> Ok binding | None -> Error Authentication_required in
  if origin <> t.origin then Error Authentication_required else
  let* user = map_error verification_error (Cognito.current_user t.cognito) in
  if user = Some user_id then Ok user_id else Error Authentication_required
;;

let task_scope t user_id (snapshot : Service.snapshot) =
  let matching (scope : Sync.graph_scope) =
    Some scope.graph_id = snapshot.selected_graph
    && scope.graph_generation = snapshot.startup.graph_generation
    && scope.account.account_generation = snapshot.startup.account_generation
    && scope.account.user_id = user_id
    && Uri.equal scope.account.managed_sync_origin (Uri.of_string t.origin)
  in
  List.find_opt matching snapshot.resident_scopes
;;

type stage =
  | Checking_account
  | Restoring_graph
  | Reconciling_account
  | Syncing of Service.sync_phase option
  | Updating_unread

let active_progress t ~task_id =
  match t.active with
  | Some delivery when delivery.task_id = task_id ->
    let stage =
      match delivery.phase with
      | Verifying _ -> Checking_account
      | Restoring _ | Reopening _ -> Restoring_graph
      | Reconciling _ -> Reconciling_account
      | Granted task ->
        let phase =
          match Session.manager t.session with
          | Some { snapshot; _ }
            when task_scope t task.graph.account.user_id snapshot = Some task.graph ->
            Some snapshot.sync_phase
          | _ -> None
        in
        Syncing phase
      | Reading_unread _ -> Updating_unread
    in
    let remaining = max 0. (delivery.soft_deadline -. t.monotonic_now ()) in
    Some (stage, int_of_float (remaining *. 1000.))
  | _ -> None
;;

let reconcile_for_grant t (delivery : delivery) user_id (snapshot : Service.snapshot) =
  t.last_target <- Option.map (fun id -> delivery.task_id, id) snapshot.selected_graph;
  let s = snapshot.startup in
  if needs_unlock snapshot
  then finish t delivery Unlock_required
  else if snapshot.local_deletion <> None then finish t delivery Ineligible
  else if recovering s then ()
  else if s.local_access = Local_unavailable No_local_account
  then finish t delivery Authentication_required
  else if s.local_access = Local_unavailable Local_mirror_unavailable
  then finish t delivery Ineligible
  else if s.local_access = Local_unavailable Local_restore_failed
          || s.failure = Some During_local_restore
          || (s.failure = Some During_catalog && s.local_access <> Local_available)
  then finish t delivery Local_restore_failed
  else if snapshot.selected_graph = None
          || s.local_access = Local_unavailable Local_catalog_unavailable
  then finish t delivery Ineligible
  (* Once the mirror has a checkpoint, a failed catalog refresh or a failed
     write on an earlier lease must not veto a new, verified sync attempt. *)
  else if s.failure = Some During_authentication then finish t delivery Authentication_required
  else if s.local_access = Local_available && Option.is_some snapshot.applied_server_t then (
    match task_scope t user_id snapshot with
    | None -> ()
    | Some graph ->
      (match post t (Reconcile_authenticated_user { user_id = Some user_id }) with
       | Stopping -> finish t delivery Worker_unavailable
       | Full | Not_ready -> ()
       | Accepted request_id ->
         delivery.phase <- Reconciling { graph; request_id; acknowledged = false }))
;;

let resume_resident t (delivery : delivery) (graph : Sync.graph_scope) (snapshot : Service.snapshot) =
  let s = snapshot.startup in
  if s.local_access = Local_unavailable Local_restore_failed
     && s.failure = Some During_local_restore && not (recovering s)
     && not (needs_unlock snapshot) && snapshot.local_deletion = None
  then (
    let scope : Service.timeline_scope =
      { graph_id = graph.graph_id; graph_generation = graph.graph_generation
      ; startup = { account_generation = s.account_generation
                  ; presentation_generation = s.presentation_generation }
      }
    in
    t.last_target <- Some (delivery.task_id, graph.graph_id);
    match post t (Begin_online_recovery scope) with
    | Accepted _ -> delivery.phase <- Reopening graph
    | Stopping -> finish t delivery Worker_unavailable
    | Full | Not_ready -> ())
  else (
    let user_id = graph.account.user_id in
    delivery.phase <- Restoring { user_id; after_generation = None };
    reconcile_for_grant t delivery user_id snapshot)
;;

let grant t delivery graph =
  let now = t.monotonic_now () in
  let task : Sync.background_task =
    { task_id = delivery.task_id; graph
    ; lifecycle_generation = Session.lifecycle_generation t.session
    }
  in
  if now >= delivery.soft_deadline then finish t delivery Deadline_elapsed
  else
    match post t (Background_granted { task; now; soft_deadline = delivery.soft_deadline }) with
    | Accepted _ -> delivery.phase <- Granted task
    | Stopping -> finish t delivery Worker_unavailable
    | Full | Not_ready -> ()
;;

let advance t =
  match t.active with
  | None -> ()
  | Some delivery when delivery.authority_generation <> current_authority t ->
    interrupt t delivery Revoked
  | Some ({ phase = Reading_unread read; _ } as delivery)
    when t.worker_terminal || t.monotonic_now () >= delivery.soft_deadline
         || not (still_current t read.task) ->
    interrupt t delivery (unread_result t delivery read.task)
  | Some delivery when t.worker_terminal -> finish t delivery Worker_unavailable
  | Some delivery when t.monotonic_now () >= delivery.soft_deadline ->
    interrupt t delivery Deadline_elapsed
  | Some delivery ->
    match delivery.phase with
    | Granted _ -> ()
    | _ when Session.foreground t.session -> interrupt t delivery Foreground_active
    | Reading_unread _ -> ()
    | Reconciling { graph; acknowledged = true; _ } ->
      let still_current = Option.exists (fun state ->
        task_scope t graph.account.user_id state.Service.snapshot = Some graph)
        (Session.manager t.session) in
      if still_current then grant t delivery graph else finish t delivery Revoked
    | Reconciling _ -> ()
    | Verifying verified ->
      (match Atomic.get verified with
       | None -> ()
       | Some (Error reason) -> finish t delivery reason
       | Some (Ok user_id) ->
         let state = Session.manager t.session in
         let snapshot = Option.map (fun state -> state.Service.snapshot) state in
         match Option.bind snapshot (fun s ->
             Option.map (fun graph -> graph, s) (task_scope t user_id s)) with
         | Some (graph, s) ->
           t.credential_owner <- Some delivery.authority_generation;
           resume_resident t delivery graph s
         | None ->
           match Session.restore_headlessly t.session user_id with
           | Accepted _ ->
             t.credential_owner <- Some delivery.authority_generation;
             delivery.phase <- Restoring { user_id; after_generation =
               Some (Option.fold ~none:0 ~some:(fun s -> s.Service.startup.account_generation) snapshot) }
           | Stopping -> finish t delivery Worker_unavailable
           | Full | Not_ready -> ())
    | Reopening graph ->
      (* Only a new delivery can retry. Wait for the new graph lifetime,
         even if the failed snapshot is observed on several pump turns. *)
      Option.iter (fun state ->
        let snapshot = state.Service.snapshot in
        if snapshot.startup.account_generation <> graph.account.account_generation
           || snapshot.selected_graph <> Some graph.graph_id
        then finish t delivery Revoked
        else if snapshot.startup.graph_generation > graph.graph_generation
        then reconcile_for_grant t delivery graph.account.user_id snapshot)
        (Session.manager t.session)
    | Restoring { user_id; after_generation } ->
      Option.iter (fun state ->
        let snapshot = state.Service.snapshot in
        if Option.for_all (fun old -> snapshot.startup.account_generation > old) after_generation
        then reconcile_for_grant t delivery user_id snapshot)
        (Session.manager t.session)
;;

let pump t =
  if not t.stopped then (
    Session.pump t.session;
    flush_expiration t;
    (match t.credential_owner with
     | Some generation when generation <> current_authority t ->
       if Session.foreground t.session then t.credential_owner <- None
       else
         (match post t (Reconcile_authenticated_user { user_id = None }) with
          | Accepted _ | Stopping -> t.credential_owner <- None
          | Full | Not_ready -> ())
     | _ -> ());
    advance t)
;;

let deliver t ~task_id =
  if t.stopped || task_id <= t.last_delivered then false else (
    let soft_deadline = t.monotonic_now () +. run_budget_seconds in
    t.last_delivered <- task_id;
    pump t;
    let authority_generation = current_authority t in
    if t.worker_terminal then report t authority_generation task_id Worker_unavailable
    else if t.active <> None || t.pending_expiration <> None then report t authority_generation task_id Busy
    else if Session.foreground t.session then report t authority_generation task_id Foreground_active
    else (
      let verified = Atomic.make None in
      let live = Atomic.make true in
      let wakeup () = if Atomic.get live then t.wakeup () in
      let delivery =
        { task_id; soft_deadline; authority_generation
        ; live; phase = Verifying verified
        }
      in
      t.active <- Some delivery;
      (try
         ignore (Thread.create (fun () ->
           let result = try verify t with _ -> Error Worker_unavailable in
           Atomic.set verified (Some result);
           wakeup ()) ());
         ignore (Thread.create (fun () ->
           let rec wait () =
             if Atomic.get live then (
               let remaining = soft_deadline -. t.monotonic_now () in
               if remaining <= 0. then wakeup ()
               else (Thread.delay (min 1. remaining); wait ()))
           in
           wait ()) ())
       with Sys_error _ -> finish t delivery Worker_unavailable));
    true)
;;

let queued_wake t task_id =
  Queue.fold
    (fun found queued ->
      let outcome = current_outcome t queued in
      match found with
      | Some _ -> found
      | None when outcome.task_id = task_id -> Some outcome.next_wake
      | None -> None)
    None t.outcomes
;;

let expire t ~task_id =
  if t.stopped then None
  else (
    Session.pump t.session;
    match t.active with
    | Some delivery when delivery.task_id = task_id ->
      let reason =
        if delivery.authority_generation <> current_authority t then Revoked
        else match delivery.phase with
        | Reading_unread read -> unread_result t delivery read.task
        | Verifying verified ->
          (match Atomic.get verified with Some (Error reason) -> reason | _ -> System_expired)
        | _ -> System_expired
      in
      interrupt t delivery reason;
      queued_wake t task_id
    | _ -> queued_wake t task_id)
;;

let stop t =
  if not t.stopped then (
    Option.iter (fun delivery -> interrupt t delivery Revoked) t.active;
    t.stopped <- true;
    Cognito.set_authority_wakeup t.cognito ignore;
    t.unsubscribe ();
    Session.release t.session Headless)
;;
