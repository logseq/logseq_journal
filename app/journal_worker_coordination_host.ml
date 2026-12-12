module Worker = Journal_worker_coordination.Worker_api
module Core = Journal_worker_coordination.Worker_pure_coordinator
module Runner = Journal_worker_coordination.Worker_effect_runner

let error_message = function
  | Worker.Db_error error -> Logseq_db_worker.Error.message error
  | Invalid_input message | Service_failed message | Unsupported_operation message
  | Protocol_mismatch message | Stale_read message | Resync_required message -> message
  | Revoked_session -> "The graph session changed."
  | Host_change_in_progress -> "The graph is closing. The outcome is retained."
  | Response_budget_exceeded -> "The result exceeded its response budget."
;;

let diagnostic_error error =
  let module E=Logseq_db_worker.Error in
  match error with
  | Worker.Db_error error -> error
  | _ ->
    let code,category=match error with
      | Worker.Revoked_session->E.Closed_session,"revokedSession"
      | Host_change_in_progress->E.Closed_session,"hostChangeInProgress"
      | Response_budget_exceeded->E.Response_too_large,"responseBudgetExceeded"
      | Invalid_input _->E.Invalid_request,"invalidInput"
      | Protocol_mismatch _->E.Invalid_request,"protocolMismatch"
      | Unsupported_operation _->E.Unsupported_semantics,"unsupportedOperation"
      | Stale_read _->E.Stale_read_cursor,"staleRead"
      | Resync_required _->E.Stale_read_cursor,"resyncRequired"
      | Service_failed _->E.Closed_session,"serviceFailed"
      | Db_error _->assert false in
    let origin=E.create_cause_or_fallback ~component:E.Worker_service
      ~operation:"coordination" ~code:(Some category) ~message:(error_message error)
      ~fallback_message:"The Worker reported an unsafe or oversized failure description." in
    E.create_with_origin ~code ~message:origin.message ~origin ~details:[] |> Result.get_ok
;;

let admission_error = function
  | Worker.Full -> Worker.Service_failed "Worker request queue is full"
  | Not_ready -> Worker.Service_failed "Worker is not ready"
  | Stopping -> Worker.Service_failed "Worker is stopping"
  | Unsupported_request message -> Worker.Unsupported_operation message
;;

let admission_diagnostic reason =
  let module E=Logseq_db_worker.Error in
  let error=diagnostic_error(admission_error reason) in
  let code,category=match reason with
    |Worker.Full->E.Storage_busy,"queueFull"
    |Not_ready->E.Invalid_request,"notReady"
    |Stopping->E.Closed_session,"stopping"
    |Unsupported_request _->E.Unsupported_semantics,"unsupportedRequest" in
  let origin=E.create_cause ~component:E.Worker_service ~operation:"requestAdmission"
    ~code:(Some category) ~message:(E.message error) |> Result.get_ok in
  E.create_with_origin ~code ~message:(E.message error) ~origin ~details:[] |> Result.get_ok
;;

let interruption_error = function
  | Worker.Transport_lost error -> error
  | Cancelled -> Worker.Service_failed "Worker request was cancelled."
  | Worker_stopped -> Worker.Service_failed "Worker stopped before the request completed."
;;

let interruption_diagnostic reason =
  let module E=Logseq_db_worker.Error in
  let error=diagnostic_error(interruption_error reason) in
  let category,message=match reason with
    | Worker.Transport_lost _->"transportLost","Worker transport was lost; execution outcome may be unknown."
    | Cancelled->"cancelled","Worker request was cancelled."
    | Worker_stopped->"workerStopped","Worker stopped before the request completed." in
  let context=E.create_cause ~component:E.Worker_service ~operation:"requestCompletion"
    ~code:(Some category) ~message |> Result.get_ok in
  E.wrap ~code:(E.code error) ~message:(E.message error) ~details:(E.details error)
    ~context error |> Result.get_ok
;;

let reply_error = function
  | Worker.Answered(Error error)->Some error
  | Not_admitted reason->Some(Worker.Db_error(admission_diagnostic reason))
  | Interrupted reason->Some(Worker.Db_error(interruption_diagnostic reason))
  | Answered(Ok _)->None
;;
let reply_error_message ~fallback reply =
  Option.fold ~none:fallback ~some:error_message (reply_error reply)
;;

type watch =
  | Watch :
      'a Core.ticket
      * ((Worker.session * Worker.read_budget) option -> 'a Worker.reply -> unit)
      -> watch

module Pure_source_recovery = struct
  let compare_source_key (left, wire) (right, other) =
    let order = Worker.compare_session left right in
    if order = 0 then String.compare wire other else order

  module Source_keys = Map.Make (struct
    type t = Worker.session * string

    let compare = compare_source_key
  end)

  type config =
    { coordinator : Core.t
    ; sample_inputs : (Core.t * Worker.asset_import_intent Rrbvec.t) list
    }

  type attempt_id = int64
  type source_phase = Reading of { id : attempt_id; attempt : int } | Finished

  type t =
    { sources : source_phase Source_keys.t
    ; next_attempt_id : attempt_id
    ; config : config
    }

  type read =
    { session : Worker.session
    ; intent : Worker.asset_import_intent
    ; attempt : int
    ; id : attempt_id
    }

  type input_event =
    | Reconcile of { coordinator : Core.t; pending : Worker.asset_import_intent Rrbvec.t }
    | Read_completed of { coordinator : Core.t; read : read; error : Worker.error option }

  type output_instruction =
    | Request_read of read
    | Report_failure of Worker.session * Worker.error

  type transition =
    { next : t
    ; effects : output_instruction list
    }

  type init_error = |

  let initial config = Ok { sources = Source_keys.empty; next_attempt_id = 0L; config }

  let source_key session intent =
    session, Bytes.to_string (Worker.encode_asset_import_intent intent)

  let candidates coordinator pending =
    match Core.projection (Core.view coordinator) with
    | None -> Source_keys.empty
    | Some projection ->
      List.fold_left
        (fun all (resident : Worker.resident) ->
          if resident.phase <> Worker.Open
             || Result.is_error (Core.validate_session coordinator resident.session)
          then all
          else
            Rrbvec.fold_left
              (fun all intent ->
                match Worker.restore_asset_import_intent resident.session
                        (Worker.encode_asset_import_intent intent) with
                | Error _ -> all
                | Ok intent -> Source_keys.add (source_key resident.session intent) intent all)
              all pending)
        Source_keys.empty (Worker.residents projection)

  let issue state ((session, _) as key) intent attempt =
    let id = state.next_attempt_id in
    let next =
      { state with
        sources = Source_keys.add key (Reading { id; attempt }) state.sources
      ; next_attempt_id = Int64.succ id
      }
    in
    next, Request_read { session; intent; attempt; id }

  let reconcile state coordinator pending =
    let candidates = candidates coordinator pending in
    let sources = Source_keys.filter (fun key _ -> Source_keys.mem key candidates) state.sources in
    let next, reversed =
      Source_keys.fold
        (fun key intent (state, effects) ->
          if Source_keys.mem key state.sources then state, effects
          else
            let next, instruction = issue state key intent 0 in
            next, instruction :: effects)
        candidates ({ state with sources }, [])
    in
    { next; effects = List.rev reversed }

  let complete state coordinator read error =
    let key = source_key read.session read.intent in
    match Source_keys.find_opt key state.sources with
    | Some (Reading { id; _ }) when id = read.id ->
      let current = Result.is_ok (Core.validate_session coordinator read.session) in
      (match error with
       | Some (Worker.Service_failed _) when current && read.attempt = 0 ->
         let next, instruction = issue state key read.intent 1 in
         { next; effects = [ instruction ] }
       | _ ->
         let next = { state with sources = Source_keys.add key Finished state.sources } in
         let effects =
           match error with
           | None | Some (Worker.Revoked_session | Worker.Host_change_in_progress) -> []
           | Some error -> if current then [ Report_failure (read.session, error) ] else []
         in
         { next; effects })
    | _ -> { next = state; effects = [] }

  let step state = function
    | Reconcile { coordinator; pending } -> reconcile state coordinator pending
    | Read_completed { coordinator; read; error } -> complete state coordinator read error

  let show_input_event = function
    | Reconcile { pending; _ } -> Printf.sprintf "Reconcile (%d pending)" (Rrbvec.length pending)
    | Read_completed { read; error; _ } ->
      let outcome =
        match error with
        | None -> "success"
        | Some (Worker.Service_failed _) -> "service failure"
        | Some (Worker.Revoked_session | Worker.Host_change_in_progress) -> "scope failure"
        | Some _ -> "failure"
      in
      Printf.sprintf "Read_completed (id=%Ld, attempt=%d, %s)" read.id read.attempt outcome

  let show state =
    let reading =
      Source_keys.fold
        (fun _ phase count -> match phase with Reading _ -> count + 1 | Finished -> count)
        state.sources 0
    in
    Printf.sprintf "Source recovery (%d reading, %d finished, next id=%Ld)"
      reading (Source_keys.cardinal state.sources - reading) state.next_attempt_id

  module Test = struct
    type nonrec t = t
    type nonrec input_event = input_event
    type nonrec output_instruction = output_instruction
    type nonrec config = config
    type nonrec init_error = init_error
    type nonrec transition = transition =
      { next : t
      ; effects : output_instruction list
      }

    let initial = initial
    let step = step
    let show = show
    let show_input_event = show_input_event

    (* Late and duplicate completions are valid inputs and are ignored. *)
    let precond _ _ = true

    let next_matches next ~sources ~id =
      next.next_attempt_id = id && Source_keys.equal ( = ) next.sources sources

    let matches_read (read : read) key ~id ~attempt =
      read.id = id
      && read.attempt = attempt
      && compare_source_key (source_key read.session read.intent) key = 0

    let check_reconcile (state : t) coordinator pending transition =
      let eligible = candidates coordinator pending in
      let retained = Source_keys.filter (fun key _ -> Source_keys.mem key eligible) state.sources in
      let added = Source_keys.filter (fun key _ -> not (Source_keys.mem key retained)) eligible in
      let rec check sources id entries instructions =
        match entries, instructions with
        | [], [] -> next_matches transition.next ~sources ~id
        | (key, _) :: entries, Request_read read :: instructions
          when matches_read read key ~id ~attempt:0 ->
          let sources = Source_keys.add key (Reading { id; attempt = 0 }) sources in
          check sources (Int64.succ id) entries instructions
        | _ -> false
      in
      check retained state.next_attempt_id (Source_keys.bindings added) transition.effects

    let check_completion (state : t) coordinator (read : read) error transition =
      let key = source_key read.session read.intent in
      match Source_keys.find_opt key state.sources with
      | Some (Reading { id; attempt }) when id = read.id ->
        let current = Result.is_ok (Core.validate_session coordinator read.session) in
        (match error with
         | Some (Worker.Service_failed _) when current && attempt = 0 ->
           let id = state.next_attempt_id in
           let sources = Source_keys.add key (Reading { id; attempt = 1 }) state.sources in
           next_matches transition.next ~sources ~id:(Int64.succ id)
           && (match transition.effects with
               | [ Request_read retry ] -> matches_read retry key ~id ~attempt:1
               | _ -> false)
         | _ ->
           let sources = Source_keys.add key Finished state.sources in
           next_matches transition.next ~sources ~id:state.next_attempt_id
           && (match error, current, transition.effects with
               | (None | Some (Worker.Revoked_session | Worker.Host_change_in_progress)), _, []
               | _, false, [] -> true
               | Some (Worker.Revoked_session | Worker.Host_change_in_progress), _, _ -> false
               | Some expected, true, [ Report_failure (session, reported) ] ->
                 Worker.compare_session read.session session = 0 && expected = reported
               | _ -> false))
      | _ ->
        transition.effects = []
        && next_matches transition.next ~sources:state.sources ~id:state.next_attempt_id

    let postcond state event transition =
      state.config == transition.next.config
      && (match event with
          | Reconcile { coordinator; pending } -> check_reconcile state coordinator pending transition
          | Read_completed { coordinator; read; error } ->
            check_completion state coordinator read error transition)

    let arb_input_event state =
      let open QCheck.Gen in
      let samples = (state.config.coordinator, Rrbvec.empty) :: state.config.sample_inputs in
      let sample = oneof_list samples in
      let reconcile = map (fun (coordinator, pending) -> Reconcile { coordinator; pending }) sample in
      let reads =
        Source_keys.fold
          (fun (session, wire) phase reads ->
            match phase with
            | Finished -> reads
            | Reading { id; attempt } ->
              (match Worker.restore_asset_import_intent session (Bytes.of_string wire) with
               | Ok intent -> { session; intent; attempt; id } :: reads
               | Error _ -> reads))
          state.sources []
      in
      let event =
        match reads with
        | [] -> reconcile
        | _ ->
          let errors =
            oneof_list
              [ None
              ; Some (Worker.Service_failed "source read failed")
              ; Some (Worker.Invalid_input "invalid source evidence")
              ; Some Worker.Revoked_session
              ; Some Worker.Host_change_in_progress
              ]
          in
          let complete =
            map3 (fun (coordinator, _) read error -> Read_completed { coordinator; read; error })
              sample (oneof_list reads) errors
          in
          oneof [ reconcile; complete ]
      in
      QCheck.make ~print:show_input_event event
  end
end

type t =
  { state : Core.t ref
  ; runner : Runner.t
  ; enqueue : (unit -> unit) -> unit
  ; watches : watch Rrbvec.t ref
  ; host_watches : (Worker.handoff_id * (Worker.handoff_state -> unit))Rrbvec.t ref
  ; source_reads : Pure_source_recovery.t ref
  ; changed : (Core.view -> unit) option ref
  }

let apply_effects state runner next effects =
  state := next;
  List.iter (Runner.submit runner) effects
;;

let apply state runner (plan : Core.transition) =
  apply_effects state runner plan.next plan.instructions
;;

let apply_event state runner event =
  let transition = Core.Machine.step !state event in
  apply_effects state runner transition.next transition.effects
;;

let flush host =
  let view = Core.view !(host.state) in
  let callbacks = ref [] and reads = ref Rrbvec.empty in
  host.watches
  := Rrbvec.fold_left
       (fun retained (Watch (ticket, callback) as watch) ->
          match Core.reply view ticket with
          | None -> Rrbvec.push_back retained watch
          | Some result ->
            let origin=Core.query_origin view ticket in
            reads := Rrbvec.push_back !reads (fun () ->
              apply_event host.state host.runner (Core.Forget ticket);
              callback origin (Core.revalidate_reply (Core.view !(host.state)) ticket result));
            retained)
       Rrbvec.empty
       !(host.watches);
  host.host_watches:=Rrbvec.fold_left(fun retained(id,callback as watch)->
    match Core.handoff view id with
    |Some(Worker.Safe_to_proceed _|Host_change_applied _|Handoff_failed _ as outcome)->
      callbacks:=(fun()->callback outcome)::!callbacks;retained
    |_->Rrbvec.push_back retained watch)Rrbvec.empty !(host.host_watches);
  (* Publish already runs on the shared serial pump. Deliver after committing
     the watch lists, without an extra queue gap in which its logical result
     could be retired/replanned before a captured callback is applied. *)
  Rrbvec.iter (fun deliver -> deliver ()) !reads;
  List.iter (fun callback ->
    host.enqueue (fun () -> if Option.is_some !(host.changed) then callback ()))
    (List.rev !callbacks)
;;

let create ~client ~client_id ~managed_origin ~user_id ~enqueue ~changed =
  let initial =
    match Core.Machine.initial client_id with
    | Ok state -> state
    | Error _ -> .
  in
  let state = ref initial
  and runner = ref None
  and host = ref None
  and changed = ref (Some changed) in
  let post event =
    enqueue (fun () ->
      Option.iter (fun runner -> apply_event state runner event) !runner)
  in
  Runner.create ~client ~managed_origin ~user_id ~post ~publish:(fun view ->
    enqueue (fun () ->
      Option.iter (fun changed ->
        changed view;
        Option.iter flush !host) !changed))
  |> Result.map (fun value ->
    runner := Some value;
    let source_reads =
      ref (Result.get_ok (Pure_source_recovery.initial { coordinator = !state; sample_inputs = [] }))
    in
    let value = { state; runner = value; enqueue; watches = ref Rrbvec.empty; host_watches = ref Rrbvec.empty; source_reads; changed } in
    host := Some value;
    value)
;;

let view host = Core.view !(host.state)

let request host session operation =
  Core.request !(host.state) session operation
  |> Result.map (fun (ticket, transition) ->
    apply host.state host.runner transition;
    ticket)
;;

let reconcile_mutation host ~presentation intent =
  Core.reconcile_mutation !(host.state) ~presentation intent
  |> Result.map (fun (ticket, transition) ->
    apply host.state host.runner transition;
    ticket)
;;

let settle_applied_mutation host ~presentation ~applied_presentation intent =
  Core.settle_applied_mutation !(host.state) ~presentation ~applied_presentation intent
  |> Result.map(fun(ticket,transition)->apply host.state host.runner transition;ticket)
;;

let begin_change_application host batch ~root =
  Core.begin_change_application !(host.state) batch ~root
  |> Result.map (fun (token, transition) ->
    apply host.state host.runner transition;
    token)
;;

let post host event =
  host.enqueue (fun () -> apply_event host.state host.runner event)
;;

let on_event host event = Runner.on_event host.runner event
let shutdown host = Runner.shutdown host.runner

let detach_ui host =
  host.changed := None;
  host.watches := Rrbvec.empty;
  host.host_watches := Rrbvec.empty
;;

let plan_query host ~owner ~maximum_items ~maximum_bytes query =
  Core.plan_query !(host.state) ~owner ~maximum_items ~maximum_bytes query
  |> Result.map (fun (ticket, transition) ->
    apply host.state host.runner transition;
    ticket)
;;

let plan_query_when_available host ~owner ~maximum_items ~maximum_bytes query =
  Core.plan_query_when_available !(host.state) ~owner ~maximum_items ~maximum_bytes query
  |> Result.map (fun (ticket, transition) ->
    apply host.state host.runner transition;
    ticket)
;;

let validate_session ?owner host session =
  Core.validate_session ?owner !(host.state) session
;;

let watch_read host ticket ~f =
  host.watches := Rrbvec.push_back !(host.watches) (Watch (ticket, f));
  host.enqueue (fun () -> flush host)
;;

let watch host ticket ~f = watch_read host ticket ~f:(fun _ result -> f result)

let prepare_host_change ?(legacy_pending=false) host change =
  Core.prepare_host_change ~legacy_pending !(host.state) change
  |> Result.map(fun(id,transition)->apply host.state host.runner transition;id)
;;
let authorize_host_change host receipt =
  Core.authorize_host_change !(host.state) receipt
  |> Result.map(fun transition->apply host.state host.runner transition)
;;
let watch_handoff host id ~f =
  host.host_watches:=Rrbvec.push_back !(host.host_watches)(id,f);
  host.enqueue(fun()->flush host)
;;

let host_change_blocks host ~owner=Core.host_change_blocks !(host.state) ~owner

let recover_import_sources host intents ~failed =
  let module Recovery = Pure_source_recovery in
  let rec dispatch event =
    let transition = Recovery.step !(host.source_reads) event in
    host.source_reads := transition.next;
    List.iter interpret transition.effects
  and interpret = function
    | Recovery.Request_read read -> issue read
    | Report_failure (session, error) -> failed session error
  and issue (read : Recovery.read) =
    let finish error =
      dispatch (Recovery.Read_completed { coordinator = !(host.state); read; error })
    in
    match request host read.session (Worker.Confirm_import_source read.intent) with
    | Error error -> finish (Some error)
    | Ok ticket -> watch host ticket ~f:(fun reply -> finish (reply_error reply))
  in
  dispatch (Recovery.Reconcile { coordinator = !(host.state); pending = intents })
