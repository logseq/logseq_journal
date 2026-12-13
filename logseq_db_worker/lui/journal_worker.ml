module ID = Journal_worker_ids

type mono_clock = Eio.Time.Mono.ty Eio.Resource.t
type net = [ `Generic ] Eio.Net.ty Eio.Resource.t
type data_dir = Eio.Fs.dir_ty Eio.Path.t
type environment = Journal_worker_eio_backend.environment

type 'response outcome =
  | Completed of 'response
  | Failed of string
  | Cancelled
  | Shutdown

type ('response, 'push) event =
  | Response of
      { runtime_epoch : ID.Runtime.epoch
      ; worker_generation : ID.Worker.generation
      ; request_id : ID.Worker.request_id
      ; outcome : 'response outcome
      }
  | Push of
      { runtime_epoch : ID.Runtime.epoch
      ; worker_generation : ID.Worker.generation
      ; push_sequence : ID.Worker.push_sequence
      ; topic : ID.Worker.push_topic
      ; payload : 'push
      }
  | Terminal of
      { runtime_epoch : ID.Runtime.epoch
      ; worker_generation : ID.Worker.generation
      ; error : string
      }

type send_result =
  | Accepted of ID.Worker.request_id
  | Full
  | Not_ready
  | Stopping

let stopped_during_initialization = "Worker session stopped during initialization"

module Lifecycle = struct
  type phase = Starting | Ready | Stopping | Stopped | Terminal

  type t =
    { phase : phase
    ; stop_requested : bool
    ; startup_pending : bool
    }

  type input_event =
    | Startup_completed
    | Startup_failed
    | Stop_requested
    | Shutdown_completed
    | Terminal_published

  type output_instruction =
    | Report_startup of (unit, string) result
    | Clear_service_controls
    | Close_request_mailbox
    | Wake_coordinator
    | Acknowledge_stopped
    | Wake_output_waiters

  type config = unit
  type init_error = |

  type transition =
    { next : t
    ; effects : output_instruction list
    }

  let initial () : (t, init_error) result =
    Ok { phase = Starting; stop_requested = false; startup_pending = true }
  ;;

  let step state event =
    let finish phase =
      { next = { state with phase; startup_pending = false }
      ; effects = [ Clear_service_controls; Acknowledge_stopped; Wake_output_waiters ]
      }
    in
    match event, state.phase with
    | Stop_requested, phase ->
      let phase =
        match phase with
        | Starting | Ready -> Stopping
        | Stopping | Stopped | Terminal -> phase
      in
      { next = { state with phase; stop_requested = true }
      ; effects = [ Clear_service_controls; Close_request_mailbox; Wake_coordinator ]
      }
    | Startup_completed, Starting when state.startup_pending ->
      { next = { state with phase = Ready; startup_pending = false }
      ; effects = [ Report_startup (Ok ()) ]
      }
    | Startup_completed, Stopping when state.startup_pending ->
      { next = { state with startup_pending = false }
      ; effects = [ Report_startup (Error stopped_during_initialization) ]
      }
    | Startup_failed, (Starting | Stopping) when state.startup_pending -> finish Stopped
    | Shutdown_completed, Stopping when not state.startup_pending -> finish Stopped
    | Terminal_published, (Stopping | Stopped | Terminal) when state.stop_requested ->
      finish Terminal
    | (Startup_completed | Startup_failed | Shutdown_completed | Terminal_published), _ ->
      { next = state; effects = [] }
  ;;

  let show_input_event = function
    | Startup_completed -> "startup completed"
    | Startup_failed -> "startup failed"
    | Stop_requested -> "stop requested"
    | Shutdown_completed -> "shutdown completed"
    | Terminal_published -> "terminal published"
  ;;

  let show { phase; stop_requested; startup_pending } =
    let phase_name =
      match phase with
      | Starting -> "starting"
      | Ready -> "ready"
      | Stopping -> "stopping"
      | Stopped -> "stopped"
      | Terminal -> "terminal"
    in
    Printf.sprintf
      "%s (stop requested: %b, startup pending: %b)"
      phase_name
      stop_requested
      startup_pending
  ;;
end

module Test = struct
  include Lifecycle

  let precond state = function
    | Stop_requested | Startup_completed -> true
    | Startup_failed -> state.startup_pending
    | Shutdown_completed -> state.phase = Stopping && not state.startup_pending
    | Terminal_published -> state.stop_requested
  ;;

  let postcond before event { next; effects } =
    let acknowledges_stop =
      effects = [ Clear_service_controls; Acknowledge_stopped; Wake_output_waiters ]
    in
    precond before event
    && Bool.equal next.stop_requested (before.stop_requested || event = Stop_requested)
    &&
    match event with
    | Stop_requested ->
      let phase_closed =
        match before.phase with
        | Starting | Ready -> next.phase = Stopping
        | Stopping | Stopped | Terminal -> next.phase = before.phase
      in
      phase_closed
      && next.startup_pending = before.startup_pending
      && effects = [ Clear_service_controls; Close_request_mailbox; Wake_coordinator ]
    | Startup_completed when not before.startup_pending -> next = before && effects = []
    | Startup_completed ->
      not next.startup_pending
      && (if before.stop_requested
          then
            next.phase = Stopping
            && (match effects with [ Report_startup (Error _) ] -> true | _ -> false)
          else next.phase = Ready && effects = [ Report_startup (Ok ()) ])
    | Startup_failed | Shutdown_completed ->
      next.phase = Stopped && not next.startup_pending && acknowledges_stop
    | Terminal_published ->
      next.phase = Terminal && not next.startup_pending && acknowledges_stop
  ;;

  let arb_input_event state =
    [ Startup_completed; Startup_failed; Stop_requested; Shutdown_completed; Terminal_published ]
    |> List.filter (precond state)
    |> QCheck.oneof_list ~print:show_input_event
  ;;
end

type control_ticket =
  { topic : int
  ; identity : unit ref
  }

type control_admission =
  | Reply of control_ticket
  | Latest of
      { topic : int
      ; key : string
      ; invalidates : int option
      }

type control_send_result =
  | Control_accepted
  | Control_duplicate
  | Control_stale
  | Control_not_ready
  | Control_stopping
  | Control_unsupported

module Session_context = struct
  type 'push t =
    { switch : Eio.Switch.t
    ; environment : environment
    ; clock : mono_clock
    ; net : net
    ; data_dir : data_dir option
    ; emit : topic:ID.Worker.push_topic -> 'push -> unit
    ; fork_daemon : name:string -> (unit -> unit) -> unit
    ; issue_control : topic:int -> control_ticket option
    ; latest_control_version : topic:int -> int option
    }

  let switch t = t.switch
  let environment t = t.environment
  let clock t = t.clock
  let net t = t.net
  let data_dir t = t.data_dir
  let emit t = t.emit
  let fork_daemon t = t.fork_daemon
  let issue_control t = t.issue_control
  let latest_control_version t = t.latest_control_version
end

module Request_context = struct
  type 'push t =
    { request_id : ID.Worker.request_id
    ; runtime_epoch : ID.Runtime.epoch
    ; worker_generation : ID.Worker.generation
    ; switch : Eio.Switch.t
    ; environment : environment
    ; clock : mono_clock
    ; net : net
    ; data_dir : data_dir option
    ; emit : topic:ID.Worker.push_topic -> 'push -> unit
    }

  let request_id t = t.request_id
  let runtime_epoch t = t.runtime_epoch
  let worker_generation t = t.worker_generation
  let switch t = t.switch
  let environment t = t.environment
  let clock t = t.clock
  let net t = t.net
  let data_dir t = t.data_dir
  let emit t = t.emit
end

module Service = struct
  type concurrency =
    | Serial
    | Concurrent of { max_in_flight : int }

  type ('config, 'request, 'response, 'push, 'state) direct_callbacks =
    { push_topic_count : int
    ; concurrency : concurrency
    ; control_topic_count : int
    ; classify_control : ('request -> control_admission option) option
    ; handle_control : ('state -> 'request -> unit) option
    ; merge_push : topic:ID.Worker.push_topic -> 'push -> 'push -> 'push
    ; data_directory : ('config -> (string, string) result) option
    ; init : 'push Session_context.t -> 'config -> ('state, string) result
    ; handle : 'push Request_context.t -> 'state -> 'request -> ('response, string) result
    ; discard_response : 'state -> request_id:ID.Worker.request_id -> 'request -> 'response -> unit
    ; request_settled : 'state -> request_id:ID.Worker.request_id -> 'request -> unit
    ; shutdown : 'state -> unit
    }

  type ('config, 'request, 'response, 'push) t =
    | Direct :
        ('config, 'request, 'response, 'push, 'state) direct_callbacks
        -> ('config, 'request, 'response, 'push) t

  let validate_push_topic_count push_topic_count =
    if push_topic_count <= 0
    then invalid_arg "Worker.Service.create: push_topic_count must be positive"
  ;;

  let validate_concurrency = function
    | Serial -> ()
    | Concurrent { max_in_flight } when max_in_flight > 0 -> ()
    | Concurrent _ -> invalid_arg "Worker concurrency must be positive"
  ;;

  let create
        ~push_topic_count
        ~concurrency
        ?(merge_push = fun ~topic:_ _ next -> next)
        ?data_directory
        ?(control_topic_count = 0)
        ?classify_control
        ?handle_control
        ?(discard_response = fun _ ~request_id:_ _ _ -> ())
        ?(request_settled = fun _ ~request_id:_ _ -> ())
        ~init
        ~handle
        ~shutdown
        ()
    =
    validate_push_topic_count push_topic_count;
    validate_concurrency concurrency;
    if control_topic_count < 0 || control_topic_count > 64
    then invalid_arg "Worker control topic count must be between zero and 64";
    if
      control_topic_count
      > 0
      <> (Option.is_some classify_control && Option.is_some handle_control)
      || Option.is_some classify_control <> Option.is_some handle_control
    then invalid_arg "Worker control topics require classifier and short handler";
    Direct
      { push_topic_count
      ; concurrency
      ; control_topic_count
      ; classify_control
      ; handle_control
      ; merge_push
      ; data_directory
      ; init
      ; handle
      ; discard_response
      ; request_settled
      ; shutdown
      }
  ;;
end

type 'request request_envelope =
  { request_id : ID.Worker.request_id
  ; payload : 'request
  ; enqueued_at_ns : int64
  ; control_barrier : (int * int) option
  }

type control_message = Cancel of ID.Worker.request_id

type 'request control_payload =
  | Ticket_reply of control_ticket * 'request
  | Latest_update of
      { payload : 'request
      ; invalidates : int option
      }

type 'request control_slot =
  { mutable ticket : control_ticket option
  ; mutable answered : bool
  ; mutable claimed : bool
  ; mutable reply_topic : bool
  ; mutable latest_key : string option
  ; mutable version : int
  ; mutable applied_version : int
  ; mutable invalidation_target : int option option
  ; mutable blocked_by : int64
  ; mutable pending : 'request control_payload option
  }

exception Request_cancelled
exception Request_shutdown

type ('request, 'response, 'push) client =
  { runtime_epoch : ID.Runtime.epoch
  ; worker_generation : ID.Worker.generation
  ; requests : 'request request_envelope Journal_bounded_mailbox.Fifo.t
  ; wake : Eio.Condition.t
  ; control_mutex : Mutex.t
  ; control_slots : 'request control_slot array
  ; control_pending : bool Atomic.t
  ; classify_control : ('request -> control_admission option) option
  ; mutable next_control_topic : int
  ; responses : ('response, 'push) event Journal_bounded_mailbox.Reserved.t
  ; pushes : ('response, 'push) event Journal_bounded_mailbox.Coalesced.t
  ; injected : ('response, 'push) event Journal_bounded_mailbox.Fifo.t
  ; lifecycle : Lifecycle.t Atomic.t
  ; cancellation_mutex : Mutex.t
  ; cancellations : (ID.Worker.request_id, unit) Hashtbl.t
  ; controls : control_message Queue.t
  ; cancellation_started_ns : (ID.Worker.request_id, int64) Hashtbl.t
  ; request_switches : (ID.Worker.request_id, Eio.Switch.t) Hashtbl.t
  ; terminal_requests : (ID.Worker.request_id, unit) Hashtbl.t
  ; output_mutex : Mutex.t
  ; output_condition : Condition.t
  ; output_wakeup : (unit -> unit) Atomic.t
  ; pending_output_count : int Atomic.t
  ; stopped_mutex : Mutex.t
  ; stopped_condition : Condition.t
  ; mutable stopped : bool
  ; mutable next_request_id : ID.Worker.request_id
  ; pending_requests : (ID.Worker.request_id, unit) Hashtbl.t
  ; mutable subscribers : (('response, 'push) event -> unit) list
  ; mutable last_push_sequence : ID.Worker.push_sequence
  ; mutable terminal_event : ('response, 'push) event option
  ; configured_concurrency_limit : int
  ; active_request_fibers : int Atomic.t
  ; waiting_request_fibers : int Atomic.t
  ; active_handlers : int Atomic.t
  ; peak_active_handlers : int Atomic.t
  ; active_background_fibers : int Atomic.t
  ; peak_active_background_fibers : int Atomic.t
  ; request_queue_wait_count : int Atomic.t
  ; max_request_queue_wait_ns : int64 Atomic.t
  ; handler_wall_count : int Atomic.t
  ; max_handler_wall_ns : int64 Atomic.t
  ; cancellation_unwind_count : int Atomic.t
  ; max_cancellation_unwind_ns : int64 Atomic.t
  ; stop_started_ns : int64 Atomic.t
  ; session_cancellation_duration_ns : int64 Atomic.t
  ; shutdown_duration_ns : int64 Atomic.t
  }

type packed_startup =
  | Packed_startup :
      { service : ('config, 'request, 'response, 'push) Service.t
      ; config : 'config
      ; client : ('request, 'response, 'push) client
      }
      -> packed_startup

type packed_client =
  | Packed_client : ('request, 'response, 'push) client -> packed_client

let client_phase client = (Atomic.get client.lifecycle).phase
let stop_requested client = (Atomic.get client.lifecycle).stop_requested

(* Every admitted request reserves a response slot until its reply is drained. *)
let request_capacity = 128
let injected_capacity = 1024
let no_duration = -1L
let now_ns () = Mtime_clock.elapsed_ns ()

let elapsed_ns started =
  let elapsed = Int64.sub (now_ns ()) started in
  if Int64.compare elapsed 0L < 0 then 0L else elapsed
;;

let concurrency_limit = function
  | Service.Serial -> 1
  | Concurrent { max_in_flight } -> max_in_flight
;;

let update_peak peak value =
  let rec loop observed =
    if value <= observed
    then ()
    else if not (Atomic.compare_and_set peak observed value)
    then loop (Atomic.get peak)
  in
  loop (Atomic.get peak)
;;

let update_max_int64 maximum value =
  let rec loop observed =
    if Int64.compare value observed <= 0
    then ()
    else if not (Atomic.compare_and_set maximum observed value)
    then loop (Atomic.get maximum)
  in
  loop (Atomic.get maximum)
;;

let record_duration count maximum started =
  let duration = elapsed_ns started in
  Atomic.incr count;
  update_max_int64 maximum duration
;;

let duration_option value = if Int64.equal value no_duration then None else Some value

let prepare ~runtime_epoch ~worker_generation service config =
  let ( push_topic_count
      , configured_concurrency_limit
      , control_topic_count
      , classify_control )
    =
    match service with
    | Service.Direct
        { push_topic_count; concurrency; control_topic_count; classify_control; _ } ->
      ( push_topic_count
      , concurrency_limit concurrency
      , control_topic_count
      , classify_control )
  in
  let lifecycle = match Lifecycle.initial () with Ok state -> state | Error _ -> . in
  let client =
    { runtime_epoch
    ; worker_generation
    ; requests = Journal_bounded_mailbox.Fifo.create ~capacity:request_capacity
    ; wake = Eio.Condition.create ()
    ; control_mutex = Mutex.create ()
    ; control_slots =
        Array.init control_topic_count (fun _ ->
          { ticket = None
          ; answered = false
          ; claimed = false
          ; reply_topic = false
          ; latest_key = None
          ; version = 0
          ; applied_version = 0
          ; invalidation_target = None
          ; blocked_by = 0L
          ; pending = None
          })
    ; control_pending = Atomic.make false
    ; classify_control
    ; next_control_topic = 0
    ; responses = Journal_bounded_mailbox.Reserved.create ~capacity:request_capacity
    ; pushes = Journal_bounded_mailbox.Coalesced.create ~capacity:push_topic_count
    ; injected = Journal_bounded_mailbox.Fifo.create ~capacity:injected_capacity
    ; lifecycle = Atomic.make lifecycle
    ; cancellation_mutex = Mutex.create ()
    ; cancellations = Hashtbl.create request_capacity
    ; controls = Queue.create ()
    ; cancellation_started_ns = Hashtbl.create request_capacity
    ; request_switches = Hashtbl.create request_capacity
    ; terminal_requests = Hashtbl.create request_capacity
    ; output_mutex = Mutex.create ()
    ; output_condition = Condition.create ()
    ; output_wakeup = Atomic.make (fun () -> ())
    ; pending_output_count = Atomic.make 0
    ; stopped_mutex = Mutex.create ()
    ; stopped_condition = Condition.create ()
    ; stopped = false
    ; next_request_id = ID.Worker.Request_id.one
    ; pending_requests = Hashtbl.create request_capacity
    ; subscribers = []
    ; last_push_sequence = ID.Worker.Push_sequence.zero
    ; terminal_event = None
    ; configured_concurrency_limit
    ; active_request_fibers = Atomic.make 0
    ; waiting_request_fibers = Atomic.make 0
    ; active_handlers = Atomic.make 0
    ; peak_active_handlers = Atomic.make 0
    ; active_background_fibers = Atomic.make 0
    ; peak_active_background_fibers = Atomic.make 0
    ; request_queue_wait_count = Atomic.make 0
    ; max_request_queue_wait_ns = Atomic.make 0L
    ; handler_wall_count = Atomic.make 0
    ; max_handler_wall_ns = Atomic.make 0L
    ; cancellation_unwind_count = Atomic.make 0
    ; max_cancellation_unwind_ns = Atomic.make 0L
    ; stop_started_ns = Atomic.make no_duration
    ; session_cancellation_duration_ns = Atomic.make no_duration
    ; shutdown_duration_ns = Atomic.make no_duration
    }
  in
  client, Packed_startup { service; config; client }
;;

let runtime_epoch client = client.runtime_epoch
let worker_generation client = client.worker_generation

let with_output_lock client f =
  Mutex.lock client.output_mutex;
  Fun.protect ~finally:(fun () -> Mutex.unlock client.output_mutex) f
;;

let increment_pending_output_locked client =
  ignore (Atomic.fetch_and_add client.pending_output_count 1 : int);
  Condition.broadcast client.output_condition
;;

let decrement_pending_output_locked client count =
  if count > 0
  then ignore (Atomic.fetch_and_add client.pending_output_count (-count) : int)
;;

let next_request_id client =
  let request_id = client.next_request_id in
  if ID.Worker.Request_id.equal request_id ID.Worker.Request_id.max_value
  then failwith "Worker request ID counter exhausted"
  else client.next_request_id <- ID.Worker.Request_id.succ request_id;
  request_id
;;

let with_control_lock client f =
  Mutex.lock client.control_mutex;
  Fun.protect ~finally:(fun () -> Mutex.unlock client.control_mutex) f
;;

let control_slot client topic =
  if topic < 0 || topic >= Array.length client.control_slots
  then invalid_arg "Worker control topic is outside the configured bound";
  client.control_slots.(topic)
;;

let clear_service_controls client =
  with_control_lock client (fun () ->
    Array.iter
      (fun slot ->
         slot.ticket <- None;
         slot.pending <- None;
         slot.latest_key <- None;
         slot.blocked_by <- 0L;
         slot.claimed <- false;
         slot.answered <- false)
      client.control_slots;
    Atomic.set client.control_pending false)
;;

let issue_control_ticket client ~topic =
  with_control_lock client (fun () ->
    let slot = control_slot client topic in
    if Option.is_some slot.invalidation_target
    then invalid_arg "Latest state topics cannot issue reply tickets";
    if
      slot.blocked_by <> 0L
      ||
      match client_phase client with
      | Starting | Ready -> false
      | Stopping | Stopped | Terminal -> true
    then None
    else (
      let ticket = { topic; identity = ref () } in
      slot.reply_topic <- true;
      slot.ticket <- Some ticket;
      slot.pending <- None;
      slot.answered <- false;
      slot.claimed <- false;
      slot.version <- slot.version + 1;
      Some ticket))
;;

let stage_control client admission payload =
  let result =
    with_control_lock client (fun () ->
      match client_phase client with
      | Starting -> Control_not_ready
      | Stopping | Stopped | Terminal -> Control_stopping
      | Ready ->
        (match admission with
         | Reply ticket ->
           if ticket.topic < 0 || ticket.topic >= Array.length client.control_slots
           then Control_stale
           else (
             let slot = control_slot client ticket.topic in
             match slot.ticket with
             | Some current
               when current.identity == ticket.identity && slot.blocked_by = 0L ->
               if slot.answered
               then Control_duplicate
               else (
                 slot.answered <- true;
                 slot.pending <- Some (Ticket_reply (ticket, payload));
                 Atomic.set client.control_pending true;
                 Control_accepted)
             | _ -> Control_stale)
         | Latest { topic; key; invalidates } ->
           let slot = control_slot client topic in
           if slot.reply_topic
           then invalid_arg "Reply topics cannot receive latest state updates";
           (match slot.invalidation_target with
            | Some target when target <> invalidates ->
              invalid_arg "A latest control topic must keep its invalidation target"
            | None -> slot.invalidation_target <- Some invalidates
            | Some _ -> ());
           if slot.latest_key = Some key
           then Control_duplicate
           else (
             Option.iter
               (fun target ->
                  if target = topic
                  then invalid_arg "A control topic cannot invalidate itself";
                  let other = control_slot client target in
                  other.ticket <- None;
                  other.pending <- None;
                  other.answered <- false;
                  other.claimed <- false;
                  other.blocked_by
                  <- Int64.logor other.blocked_by (Int64.shift_left 1L topic);
                  other.version <- other.version + 1)
               invalidates;
             slot.latest_key <- Some key;
             slot.version <- slot.version + 1;
             slot.pending <- Some (Latest_update { payload; invalidates });
             Atomic.set client.control_pending true;
             Control_accepted)))
  in
  if result = Control_accepted then Eio.Condition.broadcast client.wake;
  result
;;

let send_control client payload =
  match client.classify_control with
  | None -> Control_unsupported
  | Some classify ->
    (match classify payload with
     | None -> Control_unsupported
     | Some admission -> stage_control client admission payload)
;;

let take_service_control client =
  (* The hint may be conservatively true after ticket revocation, but never
     false while a pending payload exists. Slot mutations and hint resets share
     the mutex; staging sets the hint before broadcasting the coordinator wake. *)
  if not (Atomic.get client.control_pending)
  then None
  else
    with_control_lock client (fun () ->
      let count = Array.length client.control_slots in
      let rec scan offset =
        if offset = count
        then None
        else (
          let topic = (client.next_control_topic + offset) mod count in
          let slot = client.control_slots.(topic) in
          match slot.pending with
          | None -> scan (offset + 1)
          | Some payload ->
            slot.pending <- None;
            client.next_control_topic <- (topic + 1) mod count;
            Some (topic, slot.version, payload))
      in
      let result = scan 0 in
      Atomic.set
        client.control_pending
        (Array.exists (fun slot -> Option.is_some slot.pending) client.control_slots);
      result)
;;

(* Claim is the linearization point for control execution. Invalidation can
   revoke extracted but unclaimed work; callbacks that already claimed execute
   outside this mutex and may safely yield or reenter control admission. *)
let claim_service_control client (topic, version, control) =
  with_control_lock client (fun () ->
    let slot = control_slot client topic in
    if client_phase client <> Ready || slot.version <> version
    then false
    else (
      match control with
      | Latest_update _ -> true
      | Ticket_reply (ticket, _) ->
        (match slot.ticket with
         | Some current
           when current.identity == ticket.identity
                && slot.blocked_by = 0L
                && not slot.claimed ->
           slot.claimed <- true;
           true
         | _ -> false)))
;;

let finish_service_control client topic version = function
  | Ticket_reply _ -> ()
  | Latest_update { invalidates; _ } ->
    with_control_lock client (fun () ->
      let slot = control_slot client topic in
      slot.applied_version <- max slot.applied_version version;
      if slot.version = version
      then
        Option.iter
          (fun target ->
             let other = control_slot client target in
             other.blocked_by
             <- Int64.logand other.blocked_by (Int64.lognot (Int64.shift_left 1L topic)))
          invalidates)
;;

let pending_control_count client =
  with_control_lock client (fun () ->
    Array.fold_left
      (fun count slot -> if Option.is_some slot.pending then count + 1 else count)
      0
      client.control_slots)
;;

let send client payload =
  match client_phase client with
  | Starting -> Not_ready
  | Stopping | Stopped | Terminal -> Stopping
  | Ready ->
    (* Latest control state is mirrored independently of admission of its data
       work. Replies use [send_control] and never reserve a data response. *)
    let control_barrier =
      match client.classify_control with
      | Some classify ->
        (match classify payload with
         | Some (Latest { topic; _ } as admission) ->
           ignore (stage_control client admission payload);
           with_control_lock client (fun () ->
             Some (topic, (control_slot client topic).version))
         | Some (Reply _) | None -> None)
      | None -> None
    in
    if not (Journal_bounded_mailbox.Reserved.reserve client.responses)
    then Full
    else (
      let request_id = next_request_id client in
      let request =
        { request_id; payload; enqueued_at_ns = now_ns (); control_barrier }
      in
      match Journal_bounded_mailbox.Fifo.try_push client.requests request with
      | `Ok ->
        Hashtbl.add client.pending_requests request_id ();
        Eio.Condition.broadcast client.wake;
        Accepted request_id
      | `Full ->
        Journal_bounded_mailbox.Reserved.cancel client.responses;
        Full
      | `Closed ->
        Journal_bounded_mailbox.Reserved.cancel client.responses;
        Stopping)
;;

let with_cancellations client f =
  Mutex.lock client.cancellation_mutex;
  Fun.protect ~finally:(fun () -> Mutex.unlock client.cancellation_mutex) f
;;

let cancel client ~request_id =
  if Hashtbl.mem client.pending_requests request_id
  then (
    let published =
      with_cancellations client (fun () ->
        if
          Hashtbl.mem client.cancellations request_id
          || Hashtbl.mem client.terminal_requests request_id
        then false
        else (
          Hashtbl.add client.cancellations request_id ();
          Hashtbl.replace client.cancellation_started_ns request_id (now_ns ());
          Queue.add (Cancel request_id) client.controls;
          true))
    in
    if published then Eio.Condition.broadcast client.wake)
;;

let is_cancelled client request_id =
  stop_requested client
  || with_cancellations client (fun () -> Hashtbl.mem client.cancellations request_id)
;;

let clear_cancelled client request_id =
  with_cancellations client (fun () -> Hashtbl.remove client.cancellations request_id)
;;

let take_cancel_control client =
  with_cancellations client (fun () ->
    if Queue.is_empty client.controls then None else Some (Queue.take client.controls))
;;

let attach_request_switch client request_id switch =
  with_cancellations client (fun () ->
    if Hashtbl.mem client.terminal_requests request_id
    then `Finished
    else if stop_requested client
    then `Shutdown
    else if Hashtbl.mem client.cancellations request_id
    then `Cancelled
    else (
      Hashtbl.replace client.request_switches request_id switch;
      `Attached))
;;

let fail_request_switch client request_id =
  let switch =
    with_cancellations client (fun () ->
      Hashtbl.find_opt client.request_switches request_id)
  in
  Option.iter (fun switch -> Eio.Switch.fail switch Request_cancelled) switch
;;

let fail_all_request_switches client =
  let switches =
    with_cancellations client (fun () ->
      Hashtbl.fold
        (fun _request_id switch switches -> switch :: switches)
        client.request_switches
        [])
  in
  List.iter (fun switch -> Eio.Switch.fail switch Request_shutdown) switches
;;

let remove_cancel_control_locked client request_id =
  let retained = Queue.create () in
  while not (Queue.is_empty client.controls) do
    match Queue.take client.controls with
    | Cancel queued when ID.Worker.Request_id.equal queued request_id -> ()
    | control -> Queue.add control retained
  done;
  Queue.transfer retained client.controls
;;

let claim_direct_outcome client request_id outcome =
  with_cancellations client (fun () ->
    if Hashtbl.mem client.terminal_requests request_id
    then None
    else (
      Hashtbl.add client.terminal_requests request_id ();
      Hashtbl.remove client.request_switches request_id;
      let outcome, cancellation_started =
        if stop_requested client
        then Shutdown, duration_option (Atomic.get client.stop_started_ns)
        else if Hashtbl.mem client.cancellations request_id
        then Cancelled, Hashtbl.find_opt client.cancellation_started_ns request_id
        else outcome, None
      in
      Hashtbl.remove client.cancellations request_id;
      Hashtbl.remove client.cancellation_started_ns request_id;
      remove_cancel_control_locked client request_id;
      Option.iter
        (record_duration
           client.cancellation_unwind_count
           client.max_cancellation_unwind_ns)
        cancellation_started;
      Some outcome))
;;

let forget_direct_terminal client request_id =
  with_cancellations client (fun () -> Hashtbl.remove client.terminal_requests request_id)
;;

let on_event client handler = client.subscribers <- client.subscribers @ [ handler ]

(* [output_wakeup] runs outside the output lock on whichever domain produced
   the event. Cross-thread delivery must not rely on an OCaml [Condition]
   waited on by a systhread of a different domain: on wake the waiter re-takes
   the shared mutex and then blocks re-acquiring its own domain lock, which a
   native thread (the UI thread parked in its runloop) may hold indefinitely —
   a three-way deadlock observed on iOS. The wakeup hook hops straight to the
   host thread instead. *)
let notify_output client = (Atomic.get client.output_wakeup) ()
let set_output_wakeup client wakeup = Atomic.set client.output_wakeup wakeup

let publish_response client request_id outcome =
  with_output_lock client (fun () ->
    Journal_bounded_mailbox.Reserved.publish
      client.responses
      (Response
         { runtime_epoch = client.runtime_epoch
         ; worker_generation = client.worker_generation
         ; request_id
         ; outcome
         });
    increment_pending_output_locked client);
  notify_output client
;;

let set_terminal_event client error =
  with_output_lock client (fun () ->
    if Option.is_none client.terminal_event
    then (
      client.terminal_event
      <- Some
           (Terminal
              { runtime_epoch = client.runtime_epoch
              ; worker_generation = client.worker_generation
              ; error
              });
      increment_pending_output_locked client));
  notify_output client
;;

let acknowledge_stopped client =
  Mutex.lock client.stopped_mutex;
  client.stopped <- true;
  Condition.broadcast client.stopped_condition;
  Mutex.unlock client.stopped_mutex
;;

let advance_lifecycle
      ?(on_startup = fun _ -> failwith "Unexpected Worker startup reply")
      client
      event
  =
  (* Competing startup and stop calls commit one transition at a time. Effects
     run only after the successful commit, outside the atomic retry loop. *)
  let rec commit () =
    let before = Atomic.get client.lifecycle in
    let transition = Lifecycle.step before event in
    if Atomic.compare_and_set client.lifecycle before transition.next
    then transition.effects
    else commit ()
  in
  List.iter
    (function
      | Lifecycle.Report_startup result -> on_startup result
      | Clear_service_controls -> clear_service_controls client
      | Close_request_mailbox -> Journal_bounded_mailbox.Fifo.close client.requests
      | Wake_coordinator -> Eio.Condition.broadcast client.wake
      | Acknowledge_stopped -> acknowledge_stopped client
      | Wake_output_waiters ->
        with_output_lock client (fun () -> Condition.broadcast client.output_condition))
    (commit ())
;;

let request_stop client =
  let started = now_ns () in
  ignore (Atomic.compare_and_set client.stop_started_ns no_duration started : bool);
  advance_lifecycle client Stop_requested
;;

let await_stopped client =
  Mutex.lock client.stopped_mutex;
  while not client.stopped do
    Condition.wait client.stopped_condition client.stopped_mutex
  done;
  Mutex.unlock client.stopped_mutex
;;

let request_stop_packed (Packed_client client) = request_stop client
let await_stopped_packed (Packed_client client) = await_stopped client
let pack_client client = Packed_client client

type metrics =
  { configured_concurrency_limit : int
  ; queued_requests : int
  ; active_request_fibers : int
  ; waiting_request_fibers : int
  ; active_handlers : int
  ; peak_active_handlers : int
  ; active_background_fibers : int
  ; peak_active_background_fibers : int
  ; request_queue_wait_count : int
  ; max_request_queue_wait_ns : int64
  ; handler_wall_count : int
  ; max_handler_wall_ns : int64
  ; cancellation_unwind_count : int
  ; max_cancellation_unwind_ns : int64
  ; session_cancellation_duration_ns : int64 option
  ; shutdown_duration_ns : int64 option
  }

let metrics (Packed_client client) =
  { configured_concurrency_limit = client.configured_concurrency_limit
  ; queued_requests = Journal_bounded_mailbox.Fifo.length client.requests
  ; active_request_fibers = Atomic.get client.active_request_fibers
  ; waiting_request_fibers = Atomic.get client.waiting_request_fibers
  ; active_handlers = Atomic.get client.active_handlers
  ; peak_active_handlers = Atomic.get client.peak_active_handlers
  ; active_background_fibers = Atomic.get client.active_background_fibers
  ; peak_active_background_fibers = Atomic.get client.peak_active_background_fibers
  ; request_queue_wait_count = Atomic.get client.request_queue_wait_count
  ; max_request_queue_wait_ns = Atomic.get client.max_request_queue_wait_ns
  ; handler_wall_count = Atomic.get client.handler_wall_count
  ; max_handler_wall_ns = Atomic.get client.max_handler_wall_ns
  ; cancellation_unwind_count = Atomic.get client.cancellation_unwind_count
  ; max_cancellation_unwind_ns = Atomic.get client.max_cancellation_unwind_ns
  ; session_cancellation_duration_ns =
      duration_option (Atomic.get client.session_cancellation_duration_ns)
  ; shutdown_duration_ns = duration_option (Atomic.get client.shutdown_duration_ns)
  }
;;

let fail_unrecoverable (Packed_client client) error =
  request_stop client;
  set_terminal_event client error;
  advance_lifecycle client Terminal_published
;;

let exception_message exception_ =
  let module D = Logseq_db_types.Failure_diagnostic in
  let source = match exception_ with
    | Failure message | Invalid_argument message -> message
    | _ -> Printexc.to_string exception_ in
  let detail = D.of_source ~operation:"workerOperation" ~reason:"resourceFailed" source in
  let detail = if Option.is_some (D.decode source) || D.source_class detail <> "unknown"
    then detail else
    D.of_source ~operation:"workerOperation" ~reason:"resourceFailed" (Printexc.to_string exception_) in
  D.message detail
;;

type run_result =
  | Session_stopped
  | Session_startup_failed of string
  | Session_callback_failed of string

let run_direct_session
      (type config request response push state)
      (callbacks : (config, request, response, push, state) Service.direct_callbacks)
      (client : (request, response, push) client)
      (config : config)
      ~(environment : Journal_worker_eio_backend.environment)
      ~session_switch
      ~on_startup
      ~on_idle_wait
      ~on_yield
      ~on_control_taken
  =
  let next_push_sequence = ref ID.Worker.Push_sequence.one in
  let emit_push ~topic payload =
    let topic_index = ID.Worker.Push_topic.to_int topic in
    if topic_index < 0 || topic_index >= callbacks.push_topic_count
    then failwith "Worker push topic invariant failed";
    let push_sequence = !next_push_sequence in
    if ID.Worker.Push_sequence.equal push_sequence ID.Worker.Push_sequence.max_value
    then failwith "Worker push sequence exhausted"
    else next_push_sequence := ID.Worker.Push_sequence.succ push_sequence;
    let event =
      Push
        { runtime_epoch = client.runtime_epoch
        ; worker_generation = client.worker_generation
        ; push_sequence
        ; topic
        ; payload
        }
    in
    with_output_lock client (fun () ->
      match
        Journal_bounded_mailbox.Coalesced.push
          ~merge:(fun previous next ->
            match previous, next with
            | Push old, Push fresh ->
              Push
                { fresh with
                  payload = callbacks.merge_push ~topic old.payload fresh.payload
                }
            | _ -> next)
          client.pushes
          ~topic:topic_index
          event
      with
      | `Added -> increment_pending_output_locked client
      | `Replaced -> Condition.broadcast client.output_condition
      | `Full -> failwith "Worker push mailbox invariant failed");
    notify_output client
  in
  let mono_clock = Journal_worker_eio_backend.mono_clock environment in
  let network = Journal_worker_eio_backend.net environment in
  let stdenv = Journal_worker_eio_backend.stdenv environment in
  let directory_capability =
    match callbacks.data_directory with
    | None -> Ok None
    | Some resolve ->
      (match resolve config with
       | Error _ as error -> error
       | Ok path when Filename.is_relative path ->
         Error "Worker data directory must be an absolute path"
       | Ok path ->
         (try
            let directory =
              Eio.Path.open_dir
                ~sw:session_switch
                Eio.Path.(Journal_worker_eio_backend.fs environment / path)
            in
            Ok (Some (directory :> data_dir))
          with
          | exception_ -> Error (exception_message exception_)))
  in
  match directory_capability with
  | Error error ->
    on_startup (Error error);
    advance_lifecycle client Startup_failed;
    Session_startup_failed error
  | Ok directory_capability ->
    let fatal_error = ref None in
    let daemon_switches = ref [] in
    let daemons_stopping = ref false in
    let daemon_finished () =
      Atomic.decr client.active_background_fibers;
      Eio.Condition.broadcast client.wake
    in
    let report_daemon_failure name exception_ =
      let error =
        Printf.sprintf "Worker daemon %S failed: %s" name (exception_message exception_)
      in
      if Option.is_none !fatal_error then fatal_error := Some error;
      Eio.Condition.broadcast client.wake
    in
    let start_daemon ~name run =
      if !daemons_stopping
      then invalid_arg "Worker.Session_context.fork_daemon: session is stopping";
      Atomic.incr client.active_background_fibers;
      update_peak
        client.peak_active_background_fibers
        (Atomic.get client.active_background_fibers);
      try
        Eio.Fiber.fork ~sw:session_switch (fun () ->
          Fun.protect ~finally:daemon_finished (fun () ->
            try
              Eio.Switch.run (fun daemon_switch ->
                daemon_switches := daemon_switch :: !daemon_switches;
                if !daemons_stopping then Eio.Switch.fail daemon_switch Request_shutdown;
                Fun.protect
                  ~finally:(fun () ->
                    daemon_switches
                    := List.filter
                         (fun registered -> registered != daemon_switch)
                         !daemon_switches)
                  run)
            with
            | Request_shutdown | Eio.Cancel.Cancelled Request_shutdown -> ()
            | exception_ -> report_daemon_failure name exception_))
      with
      | exception_ ->
        daemon_finished ();
        raise exception_
    in
    let rec await_background_fibers () =
      if Atomic.get client.active_background_fibers = 0
      then ()
      else (
        on_idle_wait ();
        Eio.Condition.loop_no_mutex client.wake (fun () ->
          if Atomic.get client.active_background_fibers = 0 then Some () else None);
        await_background_fibers ())
    in
    let stop_daemons () =
      daemons_stopping := true;
      List.iter
        (fun daemon_switch -> Eio.Switch.fail daemon_switch Request_shutdown)
        !daemon_switches;
      await_background_fibers ()
    in
    let session_context =
      Session_context.
        { switch = session_switch
        ; environment = stdenv
        ; clock = mono_clock
        ; net = network
        ; data_dir = directory_capability
        ; emit = emit_push
        ; fork_daemon = start_daemon
        ; issue_control = issue_control_ticket client
        ; latest_control_version = (fun ~topic -> with_control_lock client (fun () ->
            let slot = control_slot client topic in
            Option.map (fun _ -> slot.version) slot.invalidation_target))
        }
    in
    let init_result, resolve_init = Eio.Promise.create () in
    let init_switch = ref None in
    Eio.Fiber.fork ~sw:session_switch (fun () ->
      let result =
        try
          Eio.Switch.run (fun switch ->
            init_switch := Some switch;
            callbacks.init session_context config)
        with
        | Request_shutdown | Eio.Cancel.Cancelled Request_shutdown ->
          Error stopped_during_initialization
        | exception_ -> Error (exception_message exception_)
      in
      ignore (Eio.Promise.try_resolve resolve_init result : bool);
      Eio.Condition.broadcast client.wake);
    let rec cancel_initialization () =
      if not (Eio.Promise.is_resolved init_result)
      then (
        match !init_switch with
        | Some switch -> Eio.Switch.fail switch Request_shutdown
        | None ->
          Eio.Fiber.yield ();
          cancel_initialization ())
    in
    let rec await_initialization () =
      if Option.is_some !fatal_error
      then (
        cancel_initialization ();
        Error (Option.get !fatal_error))
      else
        match Eio.Promise.peek init_result with
        (* A completed service belongs to the shutdown path even when stop won
           the race to publish readiness. *)
        | Some (Ok _ as result) -> result
        | _ when stop_requested client ->
          cancel_initialization ();
          (match Eio.Promise.peek init_result with
           | Some (Ok _ as result) -> result
           | None | Some (Error _) -> Error stopped_during_initialization)
        | Some result -> result
        | None ->
          on_idle_wait ();
          Eio.Condition.loop_no_mutex client.wake (fun () ->
            if
              stop_requested client
              || Option.is_some !fatal_error
              || Eio.Promise.is_resolved init_result
            then Some ()
            else None);
          await_initialization ()
    in
    (match await_initialization () with
     | Error error ->
       stop_daemons ();
       on_startup (Error error);
       advance_lifecycle client Startup_failed;
       Session_startup_failed error
     | Ok state ->
       advance_lifecycle ~on_startup client Startup_completed;
       let handler_slots =
         match callbacks.concurrency with
         | Service.Serial -> Eio.Semaphore.make 1
         | Concurrent { max_in_flight } -> Eio.Semaphore.make max_in_flight
       in
       let publish_direct ?discard (request : _ request_envelope) outcome =
         let request_id=request.request_id in
         let claimed=claim_direct_outcome client request_id outcome in
         let discarded=ref false in
         let callback_failed error=
           let message=exception_message error in
           if Option.is_none !fatal_error then fatal_error:=Some message;
           Eio.Condition.broadcast client.wake;
           message in
         let discard_produced ()=match discard with
           |Some(payload,response) when not !discarded->
             discarded:=true;
             (try Eio.Cancel.protect(fun()->callbacks.discard_response state ~request_id payload response)
              with error->ignore(callback_failed error))
           |_->() in
         (match claimed with
          |None|Some(Cancelled|Shutdown|Failed _)->discard_produced()
          |Some(Completed _)->());
         let claimed=Option.map(fun outcome->
           try
             Eio.Cancel.protect(fun()->callbacks.request_settled state ~request_id request.payload);
             outcome
           with error->
             (* A failed ownership fact cannot publish a successful result.
                The same discarded-result owner settles its unpublished resource. *)
             discard_produced();Failed(callback_failed error))claimed in
         Option.iter (publish_response client request_id) claimed
       in
       let request_finished () =
         Atomic.decr client.active_request_fibers;
         Eio.Condition.broadcast client.wake
       in
       let run_handler request produced request_switch =
         match attach_request_switch client request.request_id request_switch with
         | `Finished -> `No_outcome
         | `Cancelled -> `Outcome Cancelled
         | `Shutdown -> `Outcome Shutdown
         | `Attached ->
           let acquired = ref false in
           let handler_started = ref None in
           let response =
             try
               Atomic.incr client.waiting_request_fibers;
               (try Eio.Semaphore.acquire handler_slots with
                | exception_ ->
                  Atomic.decr client.waiting_request_fibers;
                  raise exception_);
               Atomic.decr client.waiting_request_fibers;
               acquired := true;
               handler_started := Some (now_ns ());
               let active_handlers = Atomic.fetch_and_add client.active_handlers 1 + 1 in
               update_peak client.peak_active_handlers active_handlers;
               Option.iter
                 (fun (topic, version) ->
                    Eio.Condition.loop_no_mutex client.wake (fun () ->
                      with_control_lock client (fun () ->
                        if (control_slot client topic).applied_version >= version
                        then Some ()
                        else None)))
                 request.control_barrier;
               Eio.Fiber.check ();
               let context =
                 Request_context.
                   { request_id = request.request_id
                   ; runtime_epoch = client.runtime_epoch
                   ; worker_generation = client.worker_generation
                   ; switch = request_switch
                   ; environment = stdenv
                   ; clock = mono_clock
                   ; net = network
                   ; data_dir = directory_capability
                   ; emit = emit_push
                   }
               in
               let result = callbacks.handle context state request.payload in
               match result with
               | Ok response -> produced:=Some response; `Outcome (Completed response)
               | Error error -> `Outcome (Failed error)
             with
             | Request_cancelled | Eio.Cancel.Cancelled Request_cancelled ->
               `Outcome Cancelled
             | Request_shutdown | Eio.Cancel.Cancelled Request_shutdown ->
               `Outcome Shutdown
             | exception_ -> `Fatal (exception_message exception_)
           in
           if !acquired
           then (
             Atomic.decr client.active_handlers;
             Option.iter
               (record_duration client.handler_wall_count client.max_handler_wall_ns)
               !handler_started;
             Eio.Semaphore.release handler_slots);
           response
       in
       let dispatch request =
         record_duration
           client.request_queue_wait_count
           client.max_request_queue_wait_ns
           request.enqueued_at_ns;
         if is_cancelled client request.request_id
         then
           publish_direct
             request
             (if stop_requested client then Shutdown else Cancelled)
         else (
           Atomic.incr client.active_request_fibers;
           Eio.Fiber.fork ~sw:session_switch (fun () ->
             Fun.protect ~finally:request_finished (fun () ->
               let produced=ref None in
               let completion =
                 try Eio.Switch.run (run_handler request produced) with
                 | Request_cancelled -> `Outcome Cancelled
                 | Request_shutdown -> `Outcome Shutdown
                 | error-> `Fatal(exception_message error)
               in
               let discard=Option.map(fun response->request.payload,response) !produced in
               match completion with
               | `No_outcome -> ()
               | `Outcome outcome -> publish_direct ?discard request outcome
               | `Fatal error ->
                 publish_direct ?discard request (Failed error);
                 if Option.is_none !fatal_error then fatal_error := Some error;
                 Eio.Condition.broadcast client.wake)))
       in
       let drain_shutdown_requests () =
         Journal_bounded_mailbox.Fifo.drain client.requests ~max_items:max_int
         |> List.iter (fun request ->
           record_duration
             client.request_queue_wait_count
             client.max_request_queue_wait_ns
             request.enqueued_at_ns;
           publish_direct request Shutdown)
       in
       let shutdown_state () =
         let started = now_ns () in
         let result =
           try
             callbacks.shutdown state;
             Ok ()
           with
           | exception_ -> Error (exception_message exception_)
         in
         Atomic.set client.shutdown_duration_ns (elapsed_ns started);
         result
       in
       let rec await_active_requests () =
         if Atomic.get client.active_request_fibers = 0
         then ()
         else (
           on_idle_wait ();
           Eio.Condition.loop_no_mutex client.wake (fun () ->
             if Atomic.get client.active_request_fibers = 0 then Some () else None);
           await_active_requests ())
       in
       let stop_session terminal_error =
         request_stop client;
         fail_all_request_switches client;
         drain_shutdown_requests ();
         await_active_requests ();
         stop_daemons ();
         let shutdown_error = shutdown_state () in
         Option.iter
           (fun started ->
              Atomic.set client.session_cancellation_duration_ns (elapsed_ns started))
           (duration_option (Atomic.get client.stop_started_ns));
         let terminal_error =
           match terminal_error, shutdown_error with
           | None, Ok () -> None
           | Some error, Ok () -> Some error
           | None, Error error -> Some error
           | Some error, Error shutdown_error -> Some (error ^ "\n" ^ shutdown_error)
         in
         match terminal_error with
         | None ->
           advance_lifecycle client Shutdown_completed;
           Session_stopped
         | Some error ->
           set_terminal_event client error;
           advance_lifecycle client Terminal_published;
           Session_callback_failed error
       in
       let run_service_control ((topic, version, control) as work) =
         if claim_service_control client work
         then (
           let payload =
             match control with
             | Ticket_reply (_, payload) | Latest_update { payload; _ } -> payload
           in
           try
             (Option.get callbacks.handle_control) state payload;
             finish_service_control client topic version control;
             Eio.Condition.broadcast client.wake
           with
           | exception_ ->
             if Option.is_none !fatal_error
             then fatal_error := Some (exception_message exception_))
       in
       let take_action () =
         match take_cancel_control client with
         | Some (Cancel request_id) -> Some (`Cancel request_id)
         | None ->
           (match take_service_control client with
            | Some control -> Some (`Control control)
            | None ->
              Option.map
                (fun request -> `Request request)
                (Journal_bounded_mailbox.Fifo.pop client.requests))
       in
       let rec coordinate consecutive_controls consecutive_actions =
         match !fatal_error with
         | Some error -> stop_session (Some error)
         | None when stop_requested client -> stop_session None
         | None when consecutive_actions >= 8 ->
           on_yield ();
           Eio.Fiber.yield ();
           coordinate consecutive_controls 0
         | None when consecutive_controls >= 4 ->
           (match Journal_bounded_mailbox.Fifo.pop client.requests with
            | Some request ->
              dispatch request;
              on_yield ();
              Eio.Fiber.yield ();
              coordinate 0 0
            | None ->
              on_yield ();
              Eio.Fiber.yield ();
              coordinate 0 0)
         | None ->
           let action =
             match take_action () with
             | Some action -> Some action
             | None ->
               on_idle_wait ();
               Eio.Condition.loop_no_mutex client.wake (fun () ->
                 if Option.is_some !fatal_error || stop_requested client
                 then Some None
                 else Option.map Option.some (take_action ()))
           in
           (match action with
            | None -> coordinate 0 0
            | Some (`Cancel request_id) ->
              fail_request_switch client request_id;
              coordinate (consecutive_controls + 1) (consecutive_actions + 1)
            | Some (`Control control) ->
              on_control_taken ();
              run_service_control control;
              coordinate (consecutive_controls + 1) (consecutive_actions + 1)
            | Some (`Request request) ->
              dispatch request;
              coordinate 0 (consecutive_actions + 1))
       in
       coordinate 0 0)
;;

let run_session
      ?(on_control_taken = fun () -> ())
      (Packed_startup { service; config; client })
      ~(environment : Journal_worker_eio_backend.environment)
      ~session_switch
      ~on_startup
      ~on_idle_wait
      ~on_yield
  =
  match service with
  | Service.Direct callbacks ->
    run_direct_session
      callbacks
      client
      config
      ~environment
      ~session_switch
      ~on_startup
      ~on_idle_wait
      ~on_yield
      ~on_control_taken
;;

let take_terminal_locked client =
  let terminal = client.terminal_event in
  client.terminal_event <- None;
  terminal
;;

let raw_events client ~max_events =
  if max_events < 0 then invalid_arg "Worker drain max_events must be nonnegative";
  with_output_lock client (fun () ->
    let responses =
      Journal_bounded_mailbox.Reserved.drain client.responses ~max_items:max_events
    in
    let remaining = max_events - List.length responses in
    let terminal =
      if remaining = 0
      then []
      else (
        match take_terminal_locked client with
        | None -> []
        | Some terminal -> [ terminal ])
    in
    let remaining = remaining - List.length terminal in
    let injected =
      Journal_bounded_mailbox.Fifo.drain client.injected ~max_items:remaining
    in
    let remaining = remaining - List.length injected in
    let pushes =
      (* The sequence check in [accepted_event] spans drain batches. *)
      Journal_bounded_mailbox.Coalesced.drain client.pushes ~max_items:remaining
        ~compare:(fun (_, left) (_, right) ->
          match left, right with
          | Push left, Push right ->
            ID.Worker.Push_sequence.compare left.push_sequence right.push_sequence
          | _ -> 0)
      |> List.map snd
    in
    let events = responses @ terminal @ injected @ pushes in
    decrement_pending_output_locked client (List.length events);
    events)
;;

let accepted_event client = function
  | Response response as event ->
    if
      ID.Runtime.Epoch.equal response.runtime_epoch client.runtime_epoch
      && ID.Worker.Generation.equal response.worker_generation client.worker_generation
      && Hashtbl.mem client.pending_requests response.request_id
    then (
      Hashtbl.remove client.pending_requests response.request_id;
      clear_cancelled client response.request_id;
      forget_direct_terminal client response.request_id;
      Some event)
    else None
  | Push push as event ->
    if
      ID.Runtime.Epoch.equal push.runtime_epoch client.runtime_epoch
      && ID.Worker.Generation.equal push.worker_generation client.worker_generation
      && ID.Worker.Push_sequence.compare push.push_sequence client.last_push_sequence > 0
    then (
      client.last_push_sequence <- push.push_sequence;
      Some event)
    else None
  | Terminal terminal as event ->
    if
      ID.Runtime.Epoch.equal terminal.runtime_epoch client.runtime_epoch
      && ID.Worker.Generation.equal terminal.worker_generation client.worker_generation
    then Some event
    else None
;;

let drain_events client ~max_events =
  raw_events client ~max_events |> List.filter_map (accepted_event client)
;;

let deliver client ~max_events =
  let events = drain_events client ~max_events in
  List.iter
    (fun event -> List.iter (fun subscriber -> subscriber event) client.subscribers)
    events
;;

let await_output client =
  Mutex.lock client.output_mutex;
  while
    Atomic.get client.pending_output_count = 0
    &&
    match client_phase client with
    | Starting | Ready | Stopping -> true
    | Stopped | Terminal -> false
  do
    Condition.wait client.output_condition client.output_mutex
  done;
  Mutex.unlock client.output_mutex
;;

let pending_output_count client = Atomic.get client.pending_output_count

let is_stopping client =
  match client_phase client with
  | Starting | Ready -> false
  | Stopping | Stopped | Terminal -> true
;;

let inject_push client ~runtime_epoch ~worker_generation ~push_sequence ~topic payload =
  let event = Push { runtime_epoch; worker_generation; push_sequence; topic; payload } in
  with_output_lock client (fun () ->
    match Journal_bounded_mailbox.Fifo.try_push client.injected event with
    | `Ok -> increment_pending_output_locked client
    | `Full | `Closed -> failwith "Worker test injection mailbox is unavailable");
  notify_output client
;;

module Private = struct
  type nonrec packed_startup = packed_startup
  type nonrec packed_client = packed_client

  type nonrec metrics = metrics =
    { configured_concurrency_limit : int
    ; queued_requests : int
    ; active_request_fibers : int
    ; waiting_request_fibers : int
    ; active_handlers : int
    ; peak_active_handlers : int
    ; active_background_fibers : int
    ; peak_active_background_fibers : int
    ; request_queue_wait_count : int
    ; max_request_queue_wait_ns : int64
    ; handler_wall_count : int
    ; max_handler_wall_ns : int64
    ; cancellation_unwind_count : int
    ; max_cancellation_unwind_ns : int64
    ; session_cancellation_duration_ns : int64 option
    ; shutdown_duration_ns : int64 option
    }

  type nonrec run_result = run_result =
    | Session_stopped
    | Session_startup_failed of string
    | Session_callback_failed of string

  let prepare = prepare
  let run_session = run_session
  let pack_client = pack_client
  let metrics = metrics
  let request_stop = request_stop
  let request_stop_packed = request_stop_packed
  let is_stopping = is_stopping
  let await_stopped = await_stopped
  let await_stopped_packed = await_stopped_packed
  let fail_unrecoverable = fail_unrecoverable
  let deliver = deliver
  let set_output_wakeup = set_output_wakeup
end

module For_testing = struct
  let drain_events = drain_events
  let await_output = await_output
  let pending_output_count = pending_output_count
  let is_stopping = is_stopping
  let pending_control_count = pending_control_count
  let inject_push = inject_push
end
