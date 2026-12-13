module Service = Logseq_db_worker_lui_service
module Worker = Journal_worker

type client = (Service.request, Service.response, Service.push) Worker.client
type event = (Service.response, Service.push) Worker.event
type owner = Foreground_ui | Headless

type subscription =
  { live : bool Atomic.t
  ; wakeup : unit -> unit
  ; event : event -> unit
  }

type headless_restore =
  { user_id : string
  ; request_id : Journal_worker_ids.Worker.request_id
  ; after_generation : int
  }

type t =
  { client : client
  ; service :
      (Logseq_db_worker.Config.t, Service.request, Service.response, Service.push) Worker.Service.t
  ; config : Logseq_db_worker.Config.t
  ; mutable ui : bool
  ; mutable headless : bool
  ; mutable foreground : bool
  ; mutable suspend_pending : bool
  ; mutable lifecycle_generation : int64
  ; mutable headless_restore : headless_restore option
  ; mutable manager_event : event option
  ; mutable pumping : bool
  ; subscribers : subscription list Atomic.t
  }

let current = ref None
let next_epoch = ref 0L
let client t = t.client
let has_headless_owner t = t.headless
let foreground t = t.foreground
let lifecycle_generation t = t.lifecycle_generation
let restoring_headless_account t user =
  Option.exists (fun restore -> restore.user_id = user) t.headless_restore
;;

let manager t =
  match t.manager_event with
  | Some (Worker.Push { payload = Service.Client_state_changed state; _ }) -> Some state
  | _ -> None
;;

let send t request =
  let result = Worker.send t.client request in
  (match result, request with
   | Accepted _, Service.Client_command (Set_foreground foreground) ->
     t.foreground <- foreground;
     t.suspend_pending <- false;
     t.lifecycle_generation <- Int64.succ t.lifecycle_generation
   | Accepted _, Client_command (Reconcile_authenticated_user { user_id })
     when Option.map (fun restore -> restore.user_id) t.headless_restore <> user_id ->
     t.headless_restore <- None
   | Accepted _, Client_command (Restore_local_account _) ->
     t.headless_restore <- None
   | _ -> ());
  result
;;

let restore_headlessly t user_id =
  let after_generation =
    Option.fold ~none:0
      ~some:(fun state -> state.Service.snapshot.startup.account_generation)
      (manager t)
  in
  let result = send t (Client_command (Restore_local_account { user_id })) in
  (match result with
   | Accepted request_id -> t.headless_restore <- Some { user_id; request_id; after_generation }
   | _ -> ());
  result
;;

let observe_event t event =
  match event with
  | Worker.Push { payload = Service.Client_state_changed state; _ } ->
    t.manager_event <- Some event;
    let startup = state.snapshot.startup in
    if Option.exists (fun restore -> startup.account_generation > restore.after_generation)
         t.headless_restore
    then (
      match startup.local_access, startup.failure with
      | Local_unavailable _, _ | _, Some (During_catalog | During_local_restore) ->
        t.headless_restore <- None
      | _ -> ())
  | Worker.Response { request_id; outcome = (Failed _ | Cancelled | Shutdown); _ }
    when Option.exists (fun restore -> restore.request_id = request_id) t.headless_restore ->
    t.headless_restore <- None
  | Worker.Terminal _ -> t.headless_restore <- None
  | _ -> ()
;;

let set_foreground t foreground = send t (Client_command (Set_foreground foreground))

let suspend t =
  match set_foreground t false with
  | Accepted _ | Stopping -> ()
  | Full | Not_ready -> t.suspend_pending <- true
;;

let start service config =
  next_epoch := Int64.max (Int64.succ !next_epoch)
    (Int64.of_float (Unix.gettimeofday () *. 1e6));
  let runtime_epoch = Journal_worker_ids.Runtime.Epoch.of_int64 !next_epoch in
  Result.map (fun client ->
    let t =
      { client; service; config; ui = false; headless = false; foreground = true
      ; suspend_pending = false; lifecycle_generation = 0L; headless_restore = None
      ; manager_event = None; pumping = false; subscribers = Atomic.make []
      }
    in
    Worker.on_event client (fun event ->
      observe_event t event;
      List.iter (fun subscription ->
        if Atomic.get subscription.live then subscription.event event)
        (Atomic.get t.subscribers));
    Worker.Private.set_output_wakeup client (fun () ->
      List.iter (fun subscription ->
        if Atomic.get subscription.live then subscription.wakeup ())
        (Atomic.get t.subscribers));
    current := Some t;
    t)
    (Journal_worker_runtime.start ~runtime_epoch service config)
;;

let retire_if_unused t =
  if not (t.ui || t.headless) && Option.exists ((==) t) !current then (
    Journal_worker_runtime.stop t.client;
    current := None)
;;

let acquire owner service config =
  let result =
    match !current with
    | None -> start service config
    | Some t when t.service == service && t.config = config -> Ok t
    | Some _ -> Error "worker.session.incompatibleConfiguration"
  in
  Result.bind result (fun t ->
    match owner with
    | Foreground_ui when t.ui -> Error "worker.session.ownerAlreadyAttached"
    | Headless when t.headless -> Error "worker.session.ownerAlreadyAttached"
    | Headless ->
      t.headless <- true;
      if not t.ui then suspend t;
      Ok t
    | Foreground_ui ->
      t.suspend_pending <- false;
      (match if t.foreground then Ok () else
          match set_foreground t true with
          | Accepted _ -> Ok ()
          | _ -> Error "worker.session.foregroundUnavailable"
       with
       | Ok () -> t.ui <- true; Ok t
       | Error _ as error -> retire_if_unused t; error))
;;

let release t = function
  | Headless ->
    t.headless <- false;
    retire_if_unused t
  | Foreground_ui ->
    t.ui <- false;
    if t.headless && t.foreground then suspend t;
    retire_if_unused t
;;

let subscribe t ~wakeup event =
  let subscription = { live = Atomic.make true; wakeup; event } in
  Atomic.set t.subscribers (subscription :: Atomic.get t.subscribers);
  Option.iter event t.manager_event;
  wakeup ();
  fun () ->
    Atomic.set subscription.live false;
    Atomic.set t.subscribers (List.filter ((!=) subscription) (Atomic.get t.subscribers))
;;

let pump t =
  if not t.pumping then (
    t.pumping <- true;
    Fun.protect ~finally:(fun () -> t.pumping <- false) (fun () ->
      Worker.Private.deliver t.client ~max_events:max_int;
      if t.suspend_pending then suspend t))
;;
