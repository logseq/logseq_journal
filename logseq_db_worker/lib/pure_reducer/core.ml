module Read = Worker_pure_read

type graph_phase =
  | Graph_closed
  | Graph_opening
  | Graph_open
  | Graph_closing
  | Graph_failed

type graph_state =
  { generation : int
  ; graph_id : Logseq_db_types.Graph_types.Uuid.t option
  ; phase : graph_phase
  ; error : Logseq_db_worker_contract.Error.t option
  }

type request_id = int64

let request_id_of_int64 value = value
let request_id_to_int64 value = value
let equal_request_id = Int64.equal

type database_handle = string

type database_opened =
  { database : database_handle
  ; graph_id : Logseq_db_types.Graph_types.Uuid.t
  }

let database_opened ~database_id ~graph_id = { database = database_id; graph_id }
let database_handle_id handle = handle
let opened_database_handle opened = opened.database
let opened_graph_id opened = opened.graph_id

type effect_id = int64

type ticket =
  { id : effect_id
  ; generation : int
  }

let effect_id_to_string = Int64.to_string

type lifecycle_result =
  | Lifecycle_unchanged
  | Lifecycle_opened of database_opened * int
  | Lifecycle_closed of int
  | Lifecycle_failed of int * Logseq_db_worker_contract.Error.t

type sync_worker_result =
  { event : Logseq_sync_pure_reducer.Core.event option
  ; lifecycle : lifecycle_result
  }

type _ runner_request =
  | Execute_request :
      { database : database_handle
      ; read : Worker_pure_read.packed_query
      }
      -> Worker_pure_read.answer runner_request
  | Close_database : database_handle -> unit runner_request
  | Handle_sync_worker_effect :
      Logseq_sync_pure_reducer.Core.worker_effect
      -> sync_worker_result runner_request

type runner_effect = Request : ticket * 'a runner_request -> runner_effect
type effect_error = Logseq_db_worker_contract.Error.t

type runner_completion =
  | Execute_request_completed of
      ticket * (Worker_pure_read.answer, effect_error) result
  | Close_database_completed of ticket * (unit, effect_error) result
  | Sync_worker_effect_completed of ticket * (sync_worker_result, effect_error) result

type asset_notice =
  | Asset_availability of
      { consumer : string
      ; asset : Logseq_db_types.Graph_types.Uuid.t
      ; descriptor : Logseq_db_types.Asset_descriptor.t
      ; availability : Logseq_sync_pure_reducer.Asset_transfer.availability
      }
  | Asset_demand_accepted of string
  | Asset_backpressure of string
  | Asset_capacity_available
  | Upload_status of
      { operation : Logseq_db_types.Graph_types.Uuid.t
      ; asset : Logseq_db_types.Graph_types.Uuid.t
      ; target : Logseq_db_types.Graph_types.Uuid.t
      ; title : string
      ; status : Asset_upload.status
      }

type output =
  | Asset_notice of Logseq_sync_pure_reducer.Core.graph_scope * asset_notice
  | Reply of request_id * Worker_pure_read.answer
  | Graph_push of Worker_pure_data.changefeed_signal
  | Sync_output of Logseq_sync_pure_reducer.Core.output
  | Graph_state_changed of graph_state
  | Scoped_graph_state_changed of Logseq_sync_pure_reducer.Core.graph_scope * graph_state
  | Scoped_graph_push of Logseq_sync_pure_reducer.Core.graph_scope * Worker_pure_data.changefeed_signal
  | Diagnostic of string

type upload_recovery_ticket =
  { scope : Logseq_sync_pure_reducer.Core.graph_scope
  ; after : Logseq_db_types.Graph_types.Uuid.t option
  ; limit : int
  ; serial : int
  }

type instruction =
  | Sync_io_fence_reached of int64 * Logseq_sync_pure_reducer.Core.effect_scope * (unit,string) result
  | Asset_cleanup_barrier_reached of int64
  | Deliver_protected_result of Logseq_sync_pure_reducer.Core.protected_output
  | Deliver_asset_result of Logseq_sync_pure_reducer.Core.asset_output
  | Read_uploads of upload_recovery_ticket
  | Run_upload of Logseq_sync_pure_reducer.Core.asset_context * Asset_upload.instruction
  | Run_asset of
      Logseq_sync_pure_reducer.Core.asset_context
      * Logseq_sync_pure_reducer.Asset_transfer.instruction
  | Close_asset_scope of Logseq_sync_pure_reducer.Core.graph_scope
  | Run_worker of runner_effect
  | Run_sync of Logseq_sync_pure_reducer.Core.runner_effect
  | Publish of output

module Sync = Logseq_sync_pure_reducer.Core

let instruction_diagnostic = function
  | Sync_io_fence_reached _->"sync-io-fence"
  | Asset_cleanup_barrier_reached _ -> "asset-cleanup-barrier"
  | Deliver_protected_result _ -> "deliver-protected-result"
  | Deliver_asset_result _ -> "deliver-asset-result"
  | Read_uploads _ -> "read-uploads"
  | Run_upload _ -> "run-upload"
  | Run_asset _ -> "run-asset"
  | Close_asset_scope _ -> "close-asset-scope"
  | Publish (Asset_notice _) -> "publish:asset-notice"
  | Run_worker (Request (_, Execute_request _)) -> "run-worker:Execute_request"
  | Run_worker (Request (_, Close_database _)) -> "run-worker:Close_database"
  | Run_worker (Request (_, Handle_sync_worker_effect _)) ->
    "run-worker:Handle_sync_worker_effect"
  | Run_sync sync_effect -> "run-sync:" ^ Sync.runner_effect_diagnostic sync_effect
  | Publish (Reply _) -> "publish:reply"
  | Publish (Graph_push _ | Scoped_graph_push _) -> "publish:graph-push"
  | Publish (Sync_output _) -> "publish:sync-output"
  | Publish (Graph_state_changed _ | Scoped_graph_state_changed _) -> "publish:graph-state"
  | Publish (Diagnostic _) -> "publish:diagnostic"
;;

let equal_instruction left right =
  match left, right with
  | Sync_io_fence_reached(li,ls,lr),Sync_io_fence_reached(ri,rs,rr)->li=ri && ls=rs && lr=rr
  | Asset_cleanup_barrier_reached l,Asset_cleanup_barrier_reached r->l=r
  | Deliver_protected_result l, Deliver_protected_result r -> l = r
  | Deliver_asset_result l, Deliver_asset_result r -> l = r
  | Read_uploads l, Read_uploads r -> l = r
  | Run_upload (lc, li), Run_upload (rc, ri) -> lc = rc && li = ri
  | Run_asset (lc, li), Run_asset (rc, ri) -> lc = rc && li = ri
  | Close_asset_scope left, Close_asset_scope right -> left = right
  | Run_sync left, Run_sync right -> Sync.equal_runner_effect left right
  | Run_worker left, Run_worker right -> left = right
  | Publish left, Publish right -> left = right
  | ( ( Sync_io_fence_reached _
      | Asset_cleanup_barrier_reached _
      | Run_worker _
      | Run_sync _
      | Run_asset _
      | Run_upload _
      | Read_uploads _
      | Deliver_protected_result _
      | Deliver_asset_result _
      | Close_asset_scope _
      | Publish _ )
    , _ ) -> false
;;

let equal_instructions left right =
  List.length left = List.length right && List.for_all2 equal_instruction left right
;;

type config = Sync.config

let config ~worker:_ ~sync = sync

type view =
  { graph : graph_state
  ; sync : Sync.state
  ; pending_requests : int
  ; pending_effects : int
  ; shutdown : bool
  }

type pending =
  | Pending_execute of request_id * Read.packed_query * ticket
  | Pending_sync_worker of ticket * Sync.worker_effect

type graph_session =
  { owner : Sync.graph_scope
  ; saved_graph : graph_state
  ; saved_assets : (Sync.asset_context * Logseq_sync_pure_reducer.Asset_transfer.t) option
  ; saved_recovery : (Sync.graph_scope * Logseq_db_types.Graph_types.Uuid.t option * bool) option
  ; saved_recovery_pending : upload_recovery_ticket option
  ; saved_recovery_serial : int
  ; saved_uploads : (Sync.asset_context * Logseq_db_types.Graph_types.Uuid.t * Asset_upload.t) list
  ; saved_database : database_handle option
  ; saved_deferred_detach : Sync.graph_scope option
  ; saved_pending : pending list
  }

type state =
  { account_reset : Sync.account_scope option
  ; resident_mode : bool
  ; active_scope : Sync.graph_scope option
  ; graph_sessions : graph_session list
  ; graph : graph_state
  ; sync_core : Sync.t
  ; assets : (Sync.asset_context * Logseq_sync_pure_reducer.Asset_transfer.t) option
  ; recovery :
      (Sync.graph_scope * Logseq_db_types.Graph_types.Uuid.t option * bool) option
  ; recovery_pending : upload_recovery_ticket option
  ; recovery_serial : int
  ; uploads :
      (Sync.asset_context * Logseq_db_types.Graph_types.Uuid.t * Asset_upload.t) list
  ; foreground : bool
  ; database : database_handle option
  ; deferred_detach : Sync.graph_scope option
  ; pending : pending list
  ; next_effect_id : int64
  ; lifecycle_generation : int64
  ; shutdown : bool
  }

type create_error = Invalid_create of string

let initial_state config =
  Sync.initial config
  |> Result.map_error (fun (Sync.Invalid_create message) -> Invalid_create message)
  |> Result.map (fun sync_core ->
    { account_reset = None
    ; resident_mode = false
    ; active_scope = None
    ; graph_sessions = []
    ; graph = { generation = 0; graph_id = None; phase = Graph_closed; error = None }
    ; sync_core
    ; assets = None
    ; recovery = None
    ; recovery_pending = None
    ; recovery_serial = 0
    ; uploads = []
    ; foreground = true
    ; database = None
    ; deferred_detach = None
    ; pending = []
    ; next_effect_id = 0L
    ; lifecycle_generation = 0L
    ; shutdown = false
    })
;;

let view state =
  { graph = state.graph
  ; sync = Sync.state state.sync_core
  ; pending_requests =
      List.fold_left
        (fun count -> function
           | Pending_execute _ -> count + 1
           | Pending_sync_worker _ -> count)
        0
        state.pending
  ; pending_effects = List.length state.pending
  ; shutdown = state.shutdown
  }
;;

let equal_view left right = left = right

type event =
  | Asset_cleanup_barrier of int64
  | Upload_requested of
      { graph_generation : int
      ; operation : Logseq_db_types.Graph_types.Uuid.t
      ; event : Asset_upload.event
      }
  | Uploads_loaded of
      upload_recovery_ticket * (Logseq_db_types.Asset_upload_intent.t list, string) result
  | Upload_completed of Asset_upload.ticket * Asset_upload.completion
  | Asset_requested of
      { graph_generation : int
      ; event : Logseq_sync_pure_reducer.Asset_transfer.event
      }
  | Asset_completed of
      Logseq_sync_pure_reducer.Core.graph_scope
      * Logseq_sync_pure_reducer.Asset_transfer.event
  | Graph_request_for_scope of
      { scope : Logseq_sync_pure_reducer.Core.graph_scope
      ; id : request_id
      ; read : Worker_pure_read.packed_query
      }
  | Projection_push_for_scope of Logseq_sync_pure_reducer.Core.graph_scope * Worker_pure_data.changefeed_signal
  | Asset_requested_for_scope of Logseq_sync_pure_reducer.Core.graph_scope * Logseq_sync_pure_reducer.Asset_transfer.event
  | Upload_requested_for_scope of Logseq_sync_pure_reducer.Core.graph_scope * Logseq_db_types.Graph_types.Uuid.t * Asset_upload.event
  | Start
  | Graph_request of
      { id : request_id
      ; read : Worker_pure_read.packed_query
      }
  | Sync_event of Sync.event
  | Projection_push of Worker_pure_data.changefeed_signal
  | Set_foreground of bool
  | Runner_completed of runner_completion
  | Shutdown

type transition =
  { next : state
  ; effects : instruction list
  }

let no_effects next = { next; effects = [] }

let fresh_ticket state =
  let ticket = { id = state.next_effect_id; generation = state.graph.generation } in
  ticket, { state with next_effect_id = Int64.succ state.next_effect_id }
;;

let pending_id = function
  | Pending_execute (_, _, ticket) | Pending_sync_worker (ticket, _) -> ticket.id
;;

let remove_pending id values =
  List.filter (fun pending -> not (Int64.equal id (pending_id pending))) values
;;

let has_pending id values =
  List.exists (fun pending -> Int64.equal id (pending_id pending)) values
;;

let failed_read (Read.Read_query(budget,query)) error =
  Read.For_worker.answer budget query (Error error)
;;
let unavailable_response read message = failed_read read (Read.Service_failed message)
;;


let graph_pending = function
  | Pending_sync_worker (_,(Sync.Reset_managed_account _ | Sync.Delete_mirror _)) -> false
  | _ -> true
let freeze_graph owner state =
  {owner
  ; saved_graph = state.graph
  ; saved_assets = state.assets
  ; saved_recovery = state.recovery
  ; saved_recovery_pending = state.recovery_pending
  ; saved_recovery_serial = state.recovery_serial
  ; saved_uploads = state.uploads
  ; saved_database = state.database
  ; saved_deferred_detach = state.deferred_detach
  ; saved_pending = List.filter graph_pending state.pending
  }
let remember_graph state =
  let owner=match state.active_scope,state.graph.graph_id with
    | Some scope,_ -> Some scope
    | None,Some id -> (match Sync.scope_for_graph state.sync_core ~graph_id:id with
        | Some scope when scope.graph_generation=state.graph.generation -> Some scope | _ -> None)
    | None,None -> None in
  match owner with
  | None -> state
  | Some owner -> {state with active_scope=Some owner;
      graph_sessions=freeze_graph owner state :: List.filter (fun s->s.owner<>owner) state.graph_sessions}
let load_graph state (owner:Sync.graph_scope) =
  let state=remember_graph state in
  match List.find_opt (fun s->s.owner=owner) state.graph_sessions with
  | Some saved -> {state with active_scope=Some owner
    ; graph = saved.saved_graph
    ; assets = saved.saved_assets
    ; recovery = saved.saved_recovery
    ; recovery_pending = saved.saved_recovery_pending
    ; recovery_serial = saved.saved_recovery_serial
    ; uploads = saved.saved_uploads
    ; database = saved.saved_database
    ; deferred_detach = saved.saved_deferred_detach
    ; pending = List.filter (fun p->not(graph_pending p)) state.pending @ saved.saved_pending
    }
  | None -> {state with active_scope=Some owner;
      graph={generation=owner.graph_generation;graph_id=Some owner.graph_id;phase=Graph_opening;error=None};
      assets=None;recovery=None;recovery_pending=None;recovery_serial=0;uploads=[];
      database=None;deferred_detach=None;pending=[]}
let restore_visible_graph state =
  match Sync.admitted_graph_scope state.sync_core with
  | Some scope -> load_graph state scope
  | None -> state
let graph_publication state graph =
  match state.active_scope with
  | Some scope when state.resident_mode ->
    Publish (Scoped_graph_state_changed (scope,graph))
  | _ -> Publish (Graph_state_changed graph)
let worker_effect_scope = function
  | Sync.Inspect_mirror {scope;_} | Attach_graph {scope;_} | Detach_graph scope
  | Inspect_sync scope | Apply_outbox_transition {scope;_} -> Some scope
  | Activate_snapshot activation -> Some (Sync.snapshot_activation_scope activation)
  | Apply_authoritative_batch {scope;_} -> Some scope.graph
  | Reset_managed_account _ | Delete_mirror _ -> None
;;

let translate_sync transition state =
  let resident_mode=state.resident_mode || (Sync.state transition.Sync.next).snapshot.resident_graphs<>[] in
  let state = { (remember_graph state) with sync_core = transition.Sync.next;resident_mode } in
  let rec loop state reversed = function
    | [] -> { next = remember_graph state; effects = List.rev reversed }
    | Sync.Run sync_effect :: rest -> loop state (Run_sync sync_effect :: reversed) rest
    | Sync.Publish (Sync.Protected_finished output) :: rest ->
      loop state (Deliver_protected_result output :: reversed) rest
    | Sync.Publish (Sync.Asset_finished output) :: rest ->
      loop state (Deliver_asset_result output :: reversed) rest
    | Sync.Publish output :: rest ->
      loop state (Publish (Sync_output output) :: reversed) rest
    | Sync.Delegate (Sync.Detach_graph scope) :: rest ->
      let state = if not state.resident_mode then state else load_graph state scope in
      let graph = { state.graph with phase = Graph_closing } in
      loop
        { state with graph; deferred_detach = Some scope }
        (graph_publication state graph :: reversed)
        rest
    | Sync.Delegate (Sync.Reset_managed_account account) :: rest ->
      let state=remember_graph state in
      let sessions=List.map (fun session ->
        if session.saved_database=None then session else
          {session with saved_graph={session.saved_graph with phase=Graph_closing};
            saved_deferred_detach=Some session.owner}) state.graph_sessions in
      let state={state with account_reset=Some account;graph_sessions=sessions} in
      let state=match state.active_scope with
        | None->state | Some scope ->
          (match List.find_opt (fun s->s.owner=scope) sessions with
           | None->state | Some session->{state with graph=session.saved_graph;deferred_detach=session.saved_deferred_detach}) in
      loop state reversed rest
    | Sync.Delegate worker_effect :: rest ->
      let state = if not state.resident_mode then state
        else Option.fold ~none:state ~some:(load_graph state) (worker_effect_scope worker_effect) in
      let ticket, state = fresh_ticket state in
      let state =
        { state with
          pending = Pending_sync_worker (ticket, worker_effect) :: state.pending
        }
      in
      loop
        state
        (Run_worker (Request (ticket, Handle_sync_worker_effect worker_effect))
         :: reversed)
        rest
  in
  loop state [] transition.effects
;;

let apply_lifecycle state = function
  | Lifecycle_unchanged -> state, []
  | Lifecycle_opened (opened, generation) ->
    let graph =
      { generation; graph_id = Some opened.graph_id; phase = Graph_open; error = None }
    in
    ( { state with graph; database = Some opened.database }
    , [ graph_publication state graph ] )
  | Lifecycle_closed generation ->
    let graph = { generation; graph_id = None; phase = Graph_closed; error = None } in
    { state with graph; database = None }, [ graph_publication state graph ]
  | Lifecycle_failed (generation, error) ->
    let graph =
      { state.graph with generation; phase = Graph_failed; error = Some error }
    in
    { state with graph; database = None }, [ graph_publication state graph ]
;;

let execute_completion state ticket result =
  match List.find_map (function
    | Pending_execute(id,read,candidate) when candidate.id=ticket.id -> Some(id,read)
    | _ -> None) state.pending with
  | None -> no_effects state
  | Some(id,read) ->
    let response=match result with Ok answer->answer|Error error->failed_read read (Read.Db_error error) in
    {next={state with pending=remove_pending ticket.id state.pending};effects=[Publish(Reply(id,response))]}
;;

let failure_diagnostic error =
  let module D = Logseq_db_types.Failure_diagnostic in
  List.find_map
    (fun (detail : Logseq_db_worker_contract.Error.detail) ->
       match detail.name, detail.value with
       | name, Detail_string source when name = D.detail_name -> D.decode source
       | _ -> None)
    (Logseq_db_worker_contract.Error.details error)
;;

let failure_signal fallback error =
  let module D = Logseq_db_types.Failure_diagnostic in
  Option.fold
    ~none:fallback
    ~some:(fun value -> D.signal_prefix ^ D.encode value)
    (failure_diagnostic error)
;;

let report_sync_failure state transition signal =
  (* Sync owns scope acceptance. An ignored completion must not be re-labelled
     as an error belonging to whichever graph is now on screen. *)
  if Sync.state transition.next.sync_core = Sync.state state.sync_core
  then transition
  else { transition with effects = Publish (Diagnostic signal) :: transition.effects }
;;

let step_worker state event =
  if state.shutdown
  then (
    match event with
    | Sync_event
        (( Sync.Asset_requested _ | Sync.Protected_requested _ | Sync.Shutdown
         | Sync.Runner_completed (Sync.Asset_completion _ | Sync.Asset_cleanup_completion _ | Sync.Protected_completion _)
           ) as event) -> translate_sync (Sync.step state.sync_core event) state
    | _ -> no_effects state)
  else (
    match event with
    | Asset_cleanup_barrier _
    | Uploads_loaded _
    | Upload_requested _
    | Upload_completed _
    | Asset_requested _
    | Asset_completed _ -> no_effects state
    | Graph_request_for_scope _ | Projection_push_for_scope _
    | Asset_requested_for_scope _ | Upload_requested_for_scope _ -> no_effects state
    | Start -> no_effects state
    | Projection_push push ->
      if
        state.graph.phase = Graph_open
        && Sync.admitted_graph_scope state.sync_core <> None
      then { next = state; effects = [ Publish (Graph_push push) ] }
      else no_effects state
    | Graph_request { id; read } ->
      let Read.Read_query(budget,query)=read in
      let owner=Read.For_worker.read_budget_owner budget in
      (match Read.validate_query owner budget query with
       | Error error -> {next=state;effects=[Publish(Reply(id,failed_read read error))]}
       | Ok () -> match state.graph.phase,state.database with
         | Graph_open,Some database ->
           let ticket,state=fresh_ticket state in
           {next={state with pending=Pending_execute(id,read,ticket)::state.pending};
            effects=[Run_worker(Request(ticket,Execute_request{database;read}))]}
         | _ -> {next=state;effects=[Publish(Reply(id,unavailable_response read "The graph is not open."))]})
    | Sync_event event -> translate_sync (Sync.step state.sync_core event) state
    | Set_foreground foreground ->
      let lifecycle_generation = Int64.succ state.lifecycle_generation in
      let state = { state with lifecycle_generation; foreground } in
      translate_sync
        (Sync.step
           state.sync_core
           (Sync.Foreground_changed { foreground; lifecycle_generation }))
        state
    | Runner_completed (Execute_request_completed (ticket, result)) ->
      if
        ticket.generation <> state.graph.generation
        || not (has_pending ticket.id state.pending)
      then no_effects state
      else execute_completion state ticket result
    | Runner_completed (Close_database_completed _) -> no_effects state
    | Runner_completed (Sync_worker_effect_completed (ticket, result)) ->
      if
        not (has_pending ticket.id state.pending)
        || (ticket.generation <> state.graph.generation && not (List.exists (function
          | Pending_sync_worker (candidate,(Sync.Reset_managed_account _ | Sync.Delete_mirror _))->candidate.id=ticket.id
          | _->false) state.pending))
      then no_effects state
      else (
        let worker_effect =
          List.find_map
            (function
              | Pending_sync_worker (candidate, worker_effect)
                when Int64.equal candidate.id ticket.id -> Some worker_effect
              | Pending_sync_worker _ | Pending_execute _ -> None)
            state.pending
        in
        let state = { state with pending = remove_pending ticket.id state.pending } in
        match result with
        | Error error ->
          let message = Logseq_db_worker_contract.Error.message error in
          (match worker_effect with
           | Some (Sync.Inspect_mirror request) ->
             let changed=translate_sync
               (Sync.step state.sync_core (Sync.Graph_attachment_failed
                  {scope=Sync.effect_scope_of_graph request.scope;message})) state in
             report_sync_failure state changed (failure_signal "worker.inspectMirror" error)
           | Some (Sync.Attach_graph request) ->
             let changed=translate_sync
               (Sync.step state.sync_core (Sync.Graph_attachment_failed
                  {scope=Sync.effect_scope_of_graph request.scope;message})) state in
             report_sync_failure state changed (failure_signal "worker.attachGraph" error)
           | Some (Sync.Inspect_sync scope) ->
             let changed=translate_sync
               (Sync.step state.sync_core (Sync.Graph_attachment_failed
                  {scope=Sync.effect_scope_of_graph scope;message})) state in
             report_sync_failure state changed (failure_signal "worker.inspectSync" error)
           | Some (Sync.Activate_snapshot request) ->
             let changed=translate_sync
               (Sync.step state.sync_core
                  (Sync.Snapshot_activation_failed (Sync.snapshot_activation_failed request ~message))) state in
             report_sync_failure state changed (failure_signal "worker.activateSnapshot" error)
           | Some (Sync.Apply_authoritative_batch request) ->
             let transitioned =
               translate_sync
                 (Sync.step
                    state.sync_core
                    (Sync.Authoritative_batch_failed
                       { request; message }))
                 state
             in
             let origin = (Logseq_db_worker_contract.Error.trace error).origin in
             let signal =
               match origin.component, origin.operation, origin.code with
               | Managed_sync, "applyAuthoritative", Some ("authoritativeDecodeFailed" | "authoritativeIntegrityFailure" as category) ->
                 let module Diagnostic = Logseq_db_types.Authoritative_diagnostic in
                 let detail = List.find_map (fun (detail:Logseq_db_worker_contract.Error.detail) ->
                   match detail.name,detail.value with
                   | name,Detail_string source when name=Diagnostic.detail_name -> Diagnostic.decode source
                   | _ -> None) (Logseq_db_worker_contract.Error.details error) in
                 Option.fold ~none:("worker.applyAuthoritative." ^ category)
                   ~some:(fun value -> (if category="authoritativeIntegrityFailure" then Diagnostic.integrity_signal_prefix else Diagnostic.signal_prefix) ^ Diagnostic.encode value) detail
               | Managed_sync, "applyAuthoritative", Some category ->
                 "worker.applyAuthoritative." ^ category
               | _ -> "worker.applyAuthoritative"
             in
             report_sync_failure state transitioned (failure_signal signal error)
           | Some (Sync.Apply_outbox_transition request) ->
             let transitioned =
               translate_sync
                 (Sync.step
                    state.sync_core
                    (Sync.Outbox_transition_failed { request; message }))
                 state
             in
             report_sync_failure state transitioned (failure_signal "worker.applyOutbox" error)
           | Some (Sync.Detach_graph scope) ->
             let changed=translate_sync
               (Sync.step state.sync_core (Sync.Graph_detached (scope, Error message))) state in
             report_sync_failure state changed (failure_signal "worker.closeDatabase" error)
           | Some (Sync.Delete_mirror request) ->
             let changed=translate_sync
               (Sync.step state.sync_core (Sync.Mirror_deleted (request, Error message))) state in
             report_sync_failure state changed (failure_signal "worker.deleteMirror" error)
           | Some _ | None ->
             let code = match worker_effect with
               | Some (Sync.Inspect_mirror _) -> "worker.inspectMirror"
               | Some (Sync.Attach_graph _) -> "worker.attachGraph"
               | Some (Sync.Inspect_sync _) -> "worker.inspectSync"
               | Some (Sync.Reset_managed_account _) -> "worker.resetAccount"
               | Some _ | None -> "worker.operation"
             in
             { next = state; effects = [ Publish (Diagnostic (failure_signal code error)) ] })
        | Ok result ->
          let state, lifecycle_effects =
            match state.graph.phase, worker_effect with
            | Graph_closing, Some (Sync.Detach_graph _) ->
              apply_lifecycle state result.lifecycle
            | Graph_closing, _ -> state, []
            | _ -> apply_lifecycle state result.lifecycle
          in
          let transitioned =
            match result.event with
            | None -> no_effects state
            | Some event -> translate_sync (Sync.step state.sync_core event) state
          in
          { next = transitioned.next; effects = lifecycle_effects @ transitioned.effects })
    | Shutdown ->
      let stopped_sync = translate_sync (Sync.step state.sync_core Sync.Shutdown) state in
      let state = stopped_sync.next in
      let close_effects, state =
        match state.database with
        | None -> [], state
        | Some database ->
          let ticket, state = fresh_ticket state in
          [ Run_worker (Request (ticket, Close_database database)) ], state
      in
      { next =
          { state with
            shutdown = true
          ; database = None
          ; pending = []
          ; graph = { state.graph with phase = Graph_closed; graph_id = None }
          }
      ; effects = stopped_sync.effects @ close_effects
      })
;;

(* Drain all already-issued database operations before executing the existing close.
   Their replies still finish; Sync rejects their superseded graph events. *)
let step_with_detach state event =
  let transition = step_worker state event in
  match transition.next.deferred_detach, List.filter graph_pending transition.next.pending with
  | Some scope, [] when not transition.next.shutdown ->
    let ticket, next = fresh_ticket transition.next in
    let worker_effect = Sync.Detach_graph scope in
    { next =
        { next with
          deferred_detach = None
        ; pending = Pending_sync_worker (ticket, worker_effect) :: List.filter (fun p->not(graph_pending p)) next.pending
        }
    ; effects =
        transition.effects
        @ [ Run_worker (Request (ticket, Handle_sync_worker_effect worker_effect)) ]
    }
  | _ -> transition
;;

let complete_execute runner_effect result =
  match runner_effect with
  | Request (ticket, Execute_request _) ->
    Some (Runner_completed (Execute_request_completed (ticket, result)))
  | Request (_, Close_database _) | Request (_, Handle_sync_worker_effect _) -> None
;;

module Transfer = Logseq_sync_pure_reducer.Asset_transfer

let asset_scope state =
  if state.shutdown || state.graph.phase <> Graph_open
  then None
  else match state.active_scope with
    | Some scope when state.resident_mode -> Sync.asset_context_for_scope state.sync_core scope
    | _ -> Sync.asset_context state.sync_core
;;

let asset_online state =
  let sync=Option.value (Option.bind state.active_scope (Sync.state_for_scope state.sync_core))
    ~default:(Sync.state state.sync_core) in
  state.foreground
  && (let f=sync.snapshot.startup in
      f.authenticated && f.network_phase<>Sync.Local_only)
  &&
  match sync.snapshot.sync_phase with
  | Offline | Paused | Failed -> false
  | Connecting | Pulling | Submitting | Current -> true
;;

let asset_unlocked (context : Sync.asset_context) =
  (not context.encrypted) || Option.is_some context.key
;;

let asset_instructions (context : Sync.asset_context) instructions =
  List.map
    (function
      | Transfer.Notify { consumer; asset; descriptor; availability } ->
        Publish
          (Asset_notice
             (context.scope, Asset_availability { consumer; asset; descriptor; availability }))
      | Backpressure consumer ->
        Publish (Asset_notice (context.scope, Asset_backpressure consumer))
      | Capacity_available ->
        Publish (Asset_notice (context.scope, Asset_capacity_available))
      | instruction -> Run_asset (context, instruction))
    instructions
;;

let reconcile_assets state =
  match state.assets, asset_scope state with
  | None, _ -> state, []
  | Some (old, transfer), Some context when old.scope = context.scope ->
    let { Transfer.next = transfer; effects = network } =
      Transfer.step transfer (Network_changed (asset_online state))
    in
    let { Transfer.next = transfer; effects = unlock } =
      Transfer.step transfer (Unlock_changed (asset_unlocked context))
    in
    ( { state with assets = Some (context, transfer) }
    , asset_instructions context (network @ unlock) )
  | Some (context, transfer), _ ->
    let { Transfer.effects = instructions; _ } = Transfer.step transfer Shutdown in
    ( { state with assets = None }
    , asset_instructions context instructions @ [ Close_asset_scope context.scope ] )
;;

let asset_ticket_current state ticket =
  match state.assets, asset_scope state with
  | Some (context, transfer), Some current when context.scope = current.scope ->
    Transfer.ticket_current transfer ticket
  | _ -> false
;;

let asset_scope_current state scope =
  match state.assets, asset_scope state with
  | Some (context, _), Some current -> context.scope = scope && current.scope = scope
  | _ -> false
;;

let apply_asset state (context : Sync.asset_context) transfer event =
  let { Transfer.next = transfer; effects = instructions } = Transfer.step transfer event in
  let accepted =
    match event with
    | Transfer.Replace { consumer; _ }
      when not
             (List.exists
                (function
                  | Transfer.Backpressure _ -> true
                  | _ -> false)
                instructions) ->
      [ Publish (Asset_notice (context.Sync.scope, Asset_demand_accepted consumer)) ]
    | _ -> []
  in
  { next = { state with assets = Some (context, transfer) }
  ; effects = asset_instructions context instructions @ accepted
  }
;;

let step_with_assets state event =
  let transition = step_with_detach state event in
  let state, effects = reconcile_assets transition.next in
  let asset_transition =
    match event, asset_scope state with
    | Asset_requested { graph_generation; event }, Some context
      when graph_generation = context.scope.graph_generation ->
      let transfer =
        match state.assets with
        | Some (_, transfer) -> transfer
        | None ->
          Transfer.initial
            { active = 3
            ; foreground_reserved = 1
            ; pending = 128
            ; retries = 0
            ; scope = context.scope
            ; online = asset_online state
            ; unlocked = asset_unlocked context
            }
          |> Result.get_ok
      in
      apply_asset state context transfer event
    | Asset_completed (scope, event), Some context when context.scope = scope ->
      (match state.assets with
       | Some (_, transfer) -> apply_asset state context transfer event
       | None -> no_effects state)
    | _ -> no_effects state
  in
  { asset_transition with
    effects = transition.effects @ effects @ asset_transition.effects
  }
;;

let upload_ticket_current state (ticket : Asset_upload.ticket) =
  match asset_scope state with
  | Some context when context.scope = ticket.scope ->
    List.exists
      (fun (_, operation, upload) ->
         operation = ticket.operation && Asset_upload.ticket_current upload ticket)
      state.uploads
  | _ -> false
;;

let upload_presentation upload =
  Option.bind (Asset_upload.checkpoint upload) (fun intent ->
    Option.map
      (fun status ->
         ( intent.Logseq_db_types.Asset_upload_intent.operation_id
         , intent.asset
         , intent.target
         , intent.title
         , status ))
      (Asset_upload.status upload))
;;

let upload_notices (context : Sync.asset_context) before after =
  let previous = upload_presentation before
  and next = upload_presentation after in
  match next with
  | Some (operation, asset, target, title, status) when previous <> next ->
    [ Publish
        (Asset_notice
           (context.scope, Upload_status { operation; asset; target; title; status }))
    ]
  | _ -> []
;;

let step_with_uploads state event =
  let transition = step_with_assets state event in
  let current = asset_scope transition.next in
  let retained, retired =
    List.partition
      (fun ((context : Sync.asset_context), _, _) ->
         match current with
         | Some active -> context.Sync.scope = active.scope
         | None -> false)
      transition.next.uploads
  in
  let cancellations =
    List.concat_map
      (fun ((context : Sync.asset_context), _, upload) ->
         let { Asset_upload.effects = instructions; _ } =
           Asset_upload.step upload Shutdown
         in
         List.map (fun instruction -> Run_upload (context, instruction)) instructions)
      retired
  in
  let cache_closes =
    retired
    |> List.map (fun ((context : Sync.asset_context), _, _) -> context.Sync.scope)
    |> List.sort_uniq compare
    |> List.map (fun scope -> Close_asset_scope scope)
  in
  let retained, availability_effects =
    match current with
    | None -> retained, []
    | Some context ->
      let available = asset_online transition.next && asset_unlocked context in
      let uploads, instructions =
        List.fold_left
          (fun (uploads, effects) (_, operation, upload) ->
             let previous = upload in
             let { Asset_upload.next = upload; effects = instructions } =
               Asset_upload.step upload (Availability_changed available)
             in
             ( (context, operation, upload) :: uploads
             , effects
               @ upload_notices context previous upload
               @ List.map
                   (fun instruction -> Run_upload (context, instruction))
                   instructions ))
          ([], [])
          retained
      in
      List.rev uploads, instructions
  in
  let state = { transition.next with uploads = retained } in
  let apply (context : Sync.asset_context) operation upload upload_event =
    let previous = upload in
    let { Asset_upload.next = upload; effects = instructions } =
      Asset_upload.step upload upload_event
    in
    let remaining = List.filter (fun (_, id, _) -> id <> operation) state.uploads in
    let terminal =
      match Asset_upload.checkpoint upload with
      | Some { phase = Complete | Cancelled; _ } -> true
      | _ -> false
    in
    let uploads =
      if terminal then remaining else (context, operation, upload) :: remaining
    in
    { next = { state with uploads }
    ; effects =
        upload_notices context previous upload
        @ List.map (fun instruction -> Run_upload (context, instruction)) instructions
    }
  in
  let changed =
    match event, current with
    | Upload_requested { graph_generation; operation; event }, Some context
      when graph_generation = context.scope.graph_generation ->
      (match List.find_opt (fun (_, id, _) -> id = operation) state.uploads with
       | Some (_, _, upload) -> apply context operation upload event
       | None ->
         (match event with
          | (Asset_upload.Start intent | Restore intent)
            when intent.operation_id = operation
                 && intent.graph = context.scope.graph_id
                 && intent.account = context.scope.account.user_id
                 && intent.origin
                    = Uri.to_string context.scope.account.managed_sync_origin ->
            if
              (List.length state.uploads
               +
               match state.recovery_pending with
               | Some ticket -> ticket.limit
               | None -> 0)
              >= 32
            then
              { next = state
              ; effects = [ Publish (Diagnostic "Upload queue capacity reached") ]
              }
            else
              let (Ok upload) =
                Asset_upload.initial
                  { scope = context.scope
                  ; available = asset_online state && asset_unlocked context
                  }
              in
              apply context operation upload event
          | _ -> no_effects state))
    | Upload_completed (ticket, completion), Some context
      when context.scope = ticket.scope ->
      (match List.find_opt (fun (_, id, _) -> id = ticket.operation) state.uploads with
       | Some (_, _, upload) ->
         apply
           context
           ticket.operation
           upload
           (Asset_upload.Completed (ticket, completion))
       | None -> no_effects state)
    | _ -> no_effects state
  in
  { changed with
    effects =
      transition.effects
      @ cancellations
      @ cache_closes
      @ availability_effects
      @ changed.effects
  }
;;

let upload_recovery_current state ticket =
  state.recovery_pending = Some ticket
  &&
  match asset_scope state with
  | Some context -> context.scope = ticket.scope
  | None -> false
;;

let step_session state event =
  let transition = step_with_uploads state event in
  let state = transition.next in
  let state =
    match asset_scope state, state.recovery with
    | None, _ -> { state with recovery = None; recovery_pending = None }
    | Some context, Some (scope, _, _) when scope = context.scope -> state
    | Some context, _ ->
      { state with recovery = Some (context.scope, None, false); recovery_pending = None }
  in
  let state, recovered =
    match event with
    | Uploads_loaded (ticket, result) when upload_recovery_current state ticket ->
      let state = { state with recovery_pending = None } in
      let valid intents =
        let rec ordered previous = function
          | [] -> true
          | (i : Logseq_db_types.Asset_upload_intent.t) :: rest ->
            i.origin = Uri.to_string ticket.scope.account.managed_sync_origin
            && i.account = ticket.scope.account.user_id
            && i.graph = ticket.scope.graph_id
            && (match previous with
                | None -> true
                | Some previous ->
                  String.compare
                    (Logseq_db_types.Graph_types.Uuid.to_string previous)
                    (Logseq_db_types.Graph_types.Uuid.to_string i.operation_id)
                  < 0)
            && ordered (Some i.operation_id) rest
        in
        List.length intents <= ticket.limit && ordered ticket.after intents
      in
      (match result with
       | Ok intents when valid intents ->
         let after =
           List.fold_left
             (fun _ i -> Some i.Logseq_db_types.Asset_upload_intent.operation_id)
             ticket.after
             intents
         in
         let state =
           { state with
             recovery = Some (ticket.scope, after, List.length intents < ticket.limit)
           }
         in
         List.fold_left
           (fun (state, effects) i ->
              let restored =
                step_with_uploads
                  state
                  (Upload_requested
                     { graph_generation = ticket.scope.graph_generation
                     ; operation = i.Logseq_db_types.Asset_upload_intent.operation_id
                     ; event = Asset_upload.Restore i
                     })
              in
              restored.next, effects @ restored.effects)
           (state, [])
           intents
       | (Ok _ | Error _) as failure ->
         let module D=Logseq_db_types.Failure_diagnostic in
         let diagnostic=match failure with
           | Ok _ -> D.create ~operation:"restoreUploads" ~reason:"invalidContent" ()
           | Error source -> D.of_source ~operation:"restoreUploads" ~reason:"persistenceFailed" source in
         ( { state with recovery = Some (ticket.scope, ticket.after, true) }
         , [ Publish (Diagnostic (D.signal_prefix ^ D.encode diagnostic)) ] ))
    | Sync_event (Sync.Online_recovery_requested _) ->
      (match asset_scope state with
       | None -> state, []
       | Some context ->
         let state =
           if state.recovery_pending = None
           then { state with recovery = Some (context.scope, None, false) }
           else state
         in
         List.fold_left
           (fun (state, effects) (_, operation, _) ->
              let retried =
                step_with_uploads
                  state
                  (Upload_requested
                     { graph_generation = context.scope.graph_generation
                     ; operation
                     ; event = Asset_upload.Retry
                     })
              in
              retried.next, effects @ retried.effects)
           (state, [])
           state.uploads)
    | _ -> state, []
  in
  let state, reads =
    match state.recovery, state.recovery_pending with
    | Some (scope, after, false), None when List.length state.uploads < 32 ->
      let ticket =
        { scope
        ; after
        ; limit = min 16 (32 - List.length state.uploads)
        ; serial = state.recovery_serial + 1
        }
      in
      ( { state with recovery_pending = Some ticket; recovery_serial = ticket.serial }
      , [ Read_uploads ticket ] )
    | _ -> state, []
  in
  { next = state; effects = transition.effects @ recovered @ reads }
;;

let import_context state ~graph_generation =
  let reserved =
    match state.recovery_pending with
    | Some ticket -> ticket.limit
    | None -> 0
  in
  match asset_scope state with
  | Some context
    when context.scope.graph_generation = graph_generation
         && List.length state.uploads + reserved < 32 -> Some context
  | _ -> None
;;


let graph_scopes state =
  List.filter_map (fun id -> Sync.scope_for_graph state.sync_core ~graph_id:id)
    (Sync.resident_graphs state.sync_core)
let graph_state_for_scope state (scope:Sync.graph_scope) =
  if Sync.scope_for_graph state.sync_core ~graph_id:scope.graph_id <> Some scope then None
  else Some (load_graph state scope).graph
type coordination_state =
  { sync : Sync.coordination_state
  ; residents : (Sync.graph_scope * graph_state) list
  }
let coordination_state state =
  let sync=Sync.coordination_state state.sync_core in
  {sync;residents=List.map (fun (scope,_) -> scope,(load_graph state scope).graph) sync.residents}
let session_for_ticket state ticket =
  List.find_opt (fun s -> has_pending ticket.id s.saved_pending) (remember_graph state).graph_sessions
let scope_of_event state = function
  | Graph_request_for_scope {scope;_} | Projection_push_for_scope (scope,_)
  | Asset_requested_for_scope (scope,_) | Upload_requested_for_scope (scope,_,_)
  | Asset_completed (scope,_) -> Some scope
  | Upload_completed (ticket,_) -> Some ticket.Asset_upload.scope
  | Uploads_loaded (ticket,_) -> Some ticket.scope
  | Sync_event event -> Sync.event_graph_scope state.sync_core event
  | Runner_completed (Execute_request_completed (ticket,_) | Close_database_completed (ticket,_)
      | Sync_worker_effect_completed (ticket,_)) ->
    Option.map (fun s->s.owner) (session_for_ticket state ticket)
  | _ -> None
let step_resident state event =
  let state=match event with Sync_event (Sync.Resident_graphs_changed _) -> {state with resident_mode=true} | _->state in
  let known=state.resident_mode in
  let admitted (scope:Sync.graph_scope)=Sync.scope_for_graph state.sync_core ~graph_id:scope.Sync.graph_id=Some scope in
  let owner=match event with
    | Graph_request_for_scope {scope;_} | Projection_push_for_scope (scope,_)
    | Asset_requested_for_scope (scope,_) | Upload_requested_for_scope (scope,_,_)
        when not(admitted scope) -> None
    | _ -> scope_of_event state event in
  let owner=Option.bind owner (fun scope->if admitted scope || state.active_scope=Some scope
    || List.exists(fun session->session.owner=scope) state.graph_sessions then Some scope else None) in
  let state=match owner with Some scope when known->load_graph state scope | _->state in
  let event=match event with
    | Graph_request_for_scope {scope;id;read} ->
      if Sync.scope_for_graph state.sync_core ~graph_id:scope.graph_id = Some scope
      then Graph_request {id;read}
      else Graph_request_for_scope {scope;id;read}
    | Asset_requested_for_scope (scope,event) when admitted scope -> Asset_requested {graph_generation=scope.graph_generation;event}
    | Upload_requested_for_scope (scope,operation,event) when admitted scope -> Upload_requested {graph_generation=scope.graph_generation;operation;event}
    | Projection_push_for_scope (scope,push) when Sync.scope_for_graph state.sync_core ~graph_id:scope.graph_id=Some scope -> Projection_push push
    | event -> event in
  let transition=match event with
    | Graph_request_for_scope {id;read;_} ->
      {next=state;effects=[Publish (Reply (id,unavailable_response read "The graph scope is no longer open."))]}
    | _ -> step_session state event in
  let transition=match event with
    | Set_foreground _ | Shutdown when known ->
      let sessions=(remember_graph state).graph_sessions in
      List.fold_left (fun result session ->
        if state.active_scope=Some session.owner then result else
        let loaded=load_graph result.next session.owner in
        let loaded=if event=Shutdown then {loaded with shutdown=false} else loaded in
        let part=step_session loaded (if event=Shutdown then Shutdown else Start) in
        {next=remember_graph part.next;effects=result.effects @ part.effects}) transition sessions
    | _->transition in
  let next=remember_graph transition.next in
  let next,drains=List.fold_left (fun (next,effects) session ->
    if session.saved_deferred_detach<>None && session.saved_pending=[] then
      let drained=step_session (load_graph next session.owner) Start in
      remember_graph drained.next,effects @ drained.effects
    else next,effects) (next,[]) next.graph_sessions in
  let next,account_effects=match next.account_reset with
    | Some account when List.for_all (fun session->session.saved_database=None
        && session.saved_deferred_detach=None && session.saved_pending=[]) next.graph_sessions ->
      let ticket,next=fresh_ticket next in
      let request=Sync.Reset_managed_account account in
      {next with account_reset=None;pending=Pending_sync_worker(ticket,request)::next.pending},
        [Run_worker(Request(ticket,Handle_sync_worker_effect request))]
    | _->next,[] in
  let effects=List.map (function
    | Publish (Graph_push push) ->
      (match owner with Some scope->Publish (Scoped_graph_push (scope,push)) | None->Publish (Graph_push push))
    | instruction -> instruction) (transition.effects @ drains @ account_effects) in
  let next={next with graph_sessions=List.filter (fun session ->
    session.saved_database<>None || session.saved_graph.phase<>Graph_closed
    || session.saved_pending<>[] || session.saved_deferred_detach<>None) next.graph_sessions} in
  let next=if next.graph.phase=Graph_closed && next.database=None && List.filter graph_pending next.pending=[]
    then {next with active_scope=None} else next in
  {next=(if known || (Sync.state next.sync_core).snapshot.resident_graphs<>[] then restore_visible_graph next else next);effects}

let reduce_event state = function
  | Sync_event (Sync.IO_fence_completed (id, scope, result)) ->
    { next = state; effects = [ Sync_io_fence_reached (id, scope, result) ] }
  | Sync_event (Sync.IO_fence_requested _ as event) ->
    translate_sync (Sync.step state.sync_core event) state
  | Asset_cleanup_barrier token ->
    { next = state; effects = [ Asset_cleanup_barrier_reached token ] }
  | event -> step_resident state event
;;

module Machine = struct
  type t = state
  type input_event = event
  type output_instruction = instruction
  type nonrec config = config
  type init_error = create_error
  type nonrec transition = transition =
    { next : t
    ; effects : output_instruction list
    }

  let initial = initial_state
  let step = reduce_event

  let show_input_event = function
    | Asset_cleanup_barrier _ -> "Asset_cleanup_barrier"
    | Upload_requested _ -> "Upload_requested"
    | Uploads_loaded _ -> "Uploads_loaded"
    | Upload_completed _ -> "Upload_completed"
    | Asset_requested _ -> "Asset_requested"
    | Asset_completed _ -> "Asset_completed"
    | Graph_request_for_scope _ -> "Graph_request_for_scope"
    | Projection_push_for_scope _ -> "Projection_push_for_scope"
    | Asset_requested_for_scope _ -> "Asset_requested_for_scope"
    | Upload_requested_for_scope _ -> "Upload_requested_for_scope"
    | Start -> "Start"
    | Graph_request _ -> "Graph_request"
    | Sync_event _ -> "Sync_event"
    | Projection_push _ -> "Projection_push"
    | Set_foreground _ -> "Set_foreground"
    | Runner_completed (Execute_request_completed _) -> "Execute_request_completed"
    | Runner_completed (Close_database_completed _) -> "Close_database_completed"
    | Runner_completed (Sync_worker_effect_completed _) -> "Sync_worker_effect_completed"
    | Shutdown -> "Shutdown"
  ;;

  let show state =
    let status = view state in
    let phase =
      match status.graph.phase with
      | Graph_closed -> "closed"
      | Graph_opening -> "opening"
      | Graph_open -> "open"
      | Graph_closing -> "closing"
      | Graph_failed -> "failed"
    in
    Printf.sprintf
      "DB Worker Core (%s, pending reads=%d, pending effects=%d, resident sessions=%d, shutdown=%b)"
      phase
      status.pending_requests
      status.pending_effects
      (List.length state.graph_sessions)
      status.shutdown
  ;;
end

include (Machine : Stm_spec.S
  with type t = state
   and type input_event = event
   and type output_instruction = instruction
   and type config := config
   and type init_error = create_error
   and type transition := transition)

let asset_ticket_current_single = asset_ticket_current
let asset_ticket_current state ticket =
  let scope=match ticket with Transfer.Lookup t->t.scope | Download t->t.scope in
  asset_ticket_current_single (load_graph state scope) ticket
let asset_scope_current_single = asset_scope_current
let asset_scope_current state scope = asset_scope_current_single (load_graph state scope) scope
let upload_ticket_current_single = upload_ticket_current
let upload_ticket_current state (ticket:Asset_upload.ticket) = upload_ticket_current_single (load_graph state ticket.scope) ticket
let upload_recovery_current_single = upload_recovery_current
let upload_recovery_current state ticket = upload_recovery_current_single (load_graph state ticket.scope) ticket
let import_context_single = import_context
let import_context state ~graph_generation =
  match List.find_opt (fun (scope:Sync.graph_scope)->scope.graph_generation=graph_generation) (graph_scopes state) with
  | Some scope -> import_context_single (load_graph state scope) ~graph_generation
  | None -> import_context_single state ~graph_generation
let import_context_for_scope state (scope:Sync.graph_scope) =
  if Sync.scope_for_graph state.sync_core ~graph_id:scope.graph_id<>Some scope then None
  else import_context_single (load_graph state scope) ~graph_generation:scope.graph_generation
;;

module Test :
  Stm_spec.TEST
    with type t = state
     and type input_event = event
     and type output_instruction = instruction
     and type config = config
     and type init_error = create_error
     and type transition = transition = struct
  include Machine

  let other_sessions state =
    if state.resident_mode
    then List.filter (fun session -> Some session.owner <> state.active_scope) state.graph_sessions
    else []
  ;;

  let reads state =
    let reads_at (graph : graph_state) pending =
      List.filter_map
        (function
          | Pending_execute (id, read, ticket) when ticket.generation = graph.generation ->
            Some (ticket, (id, read))
          | Pending_execute _ | Pending_sync_worker _ -> None)
        pending
    in
    reads_at state.graph state.pending
    @ List.concat_map
        (fun session -> reads_at session.saved_graph session.saved_pending)
        (other_sessions state)
  ;;

  let open_databases state =
    List.filter_map Fun.id
      (state.database :: List.map (fun session -> session.saved_database) (other_sessions state))
  ;;

  let precond state = function
    | Asset_cleanup_barrier _ | Runner_completed (Execute_request_completed _) -> true
    | Shutdown -> not state.shutdown
    | _ -> false
  ;;

  let answer_matches read result answer =
    match result, read, answer with
    | Ok expected, _, _ -> expected = answer
    | ( Error expected
      , Read.Read_query (requested_budget, requested_query)
      , Read.Query_answer (budget, query, Error (Read.Db_error actual)) ) ->
      requested_budget = budget
      && expected = actual
      && (match Read.query_result_equality requested_query query with
          | Some Read.Refl -> requested_query = query
          | None -> false)
    | Error _, _, _ -> false
  ;;

  let postcond state event { next; effects } =
    match event with
    | Asset_cleanup_barrier token ->
      effects = [ Asset_cleanup_barrier_reached token ]
      && equal_view (view state) (view next)
      && open_databases state = open_databases next
      && reads state = reads next
    | Runner_completed (Execute_request_completed (ticket, result)) ->
      let before = reads state in
      let after = reads next in
      let tickets reads = List.sort compare (List.map fst reads) in
      let replies =
        List.filter_map (function Publish (Reply (id, answer)) -> Some (id, answer) | _ -> None) effects
      in
      (match List.assoc_opt ticket before, replies with
       | Some (id, read), [ actual_id, answer ] when not state.shutdown ->
         id = actual_id
         && answer_matches read result answer
         && tickets after = tickets (List.remove_assoc ticket before)
       | None, [] -> tickets after = tickets before
       | Some _, [] when state.shutdown -> tickets after = tickets before
       | _ -> false)
    | Shutdown ->
      let closed =
        List.filter_map
          (function Run_worker (Request (_, Close_database database)) -> Some database | _ -> None)
          effects
      in
      not state.shutdown
      && next.shutdown
      && reads next = []
      && open_databases next = []
      && List.sort String.compare closed = List.sort String.compare (open_databases state)
    | _ -> false
  ;;

  let runner_error =
    Logseq_db_worker_contract.Error.create
      ~code:Closed_session
      ~message:"Synthetic read runner failure."
      ~details:[]
    |> Result.get_ok
  ;;

  let arb_input_event state =
    let open QCheck.Gen in
    let barrier = map (fun token -> Asset_cleanup_barrier (Int64.of_int token)) nat_small in
    let controls = if state.shutdown then [ 1, barrier ] else [ 2, barrier; 1, return Shutdown ] in
    let weighted =
      match reads state with
      | [] -> controls
      | pending ->
        let complete =
          map
            (fun ((ticket, (_, read)), runner_failed) ->
               let result =
                 if runner_failed then Error runner_error
                 else Ok (failed_read read (Read.Service_failed "Synthetic read reply."))
               in
               Runner_completed (Execute_request_completed (ticket, result)))
            (pair (oneof_list pending) bool)
        in
        (8, complete) :: controls
    in
    QCheck.make ~print:show_input_event (oneof_weighted weighted)
  ;;
end

module Observation_registry = struct
  module G = Logseq_db_types.Graph_types
  module S = Logseq_sync_pure_reducer.Core

  type key = int64 * G.Uuid.t

  module Entries = Map.Make (struct
      type t = key

      let compare (registration, id) (other_registration, other_id) =
        let order = Int64.compare registration other_registration in
        if order = 0 then G.Uuid.compare id other_id else order
      ;;
    end)

  type live =
    { scope : S.graph_scope
    ; read : Worker_pure_read.packed_query
    ; epoch : int64
    }

  type entry =
    | Live of live
    | Closing of S.graph_scope
    | Gone of S.graph_scope
    | Gone_unallocated of S.timeline_scope

  type t =
    { entries : entry Entries.t
    ; finished : unit Entries.t
    ; closed : int64
    ; active : int
    ; retained : int
    }

  type decision =
    | Start
    | Existing
    | Retired
    | Full
    | Mismatch
    | Invalid

  type release =
    | Release
    | Already_released
    | Unknown
    | Release_full
    | Wrong_owner

  type input_event =
    | Reserve_requested of key * S.graph_scope * Worker_pure_read.packed_query
    | Release_requested of key * S.graph_scope
    | Unallocated_release_requested of key * S.timeline_scope
    | Physical_release_completed of key * S.graph_scope
    | Advance_requested of key
    | Creator_completed of key
    | Finalize_requested of key * S.timeline_scope
    | Registration_retired of int64

  type output_instruction =
    | Reserved of decision
    | Release_decided of release
    | Epoch_advanced of int64 option
    | Finalized of (unit, string) result

  type transition =
    { next : t
    ; effects : output_instruction list
    }

  type config = unit
  type init_error = |

  let empty =
    { entries = Entries.empty
    ; finished = Entries.empty
    ; closed = 0L
    ; active = 0
    ; retained = 0
    }
  ;;

  let initial () = Ok empty

  let show state =
    Printf.sprintf
      "observations(active=%d, retained=%d, retired_through=%Ld)"
      state.active
      state.retained
      state.closed
  ;;

  let show_input_event =
    let keyed event (registration, id) =
      Printf.sprintf "%s(%Ld, %s)" event registration (G.Uuid.to_string id)
    in
    let scoped event key graph_id graph_generation =
      Printf.sprintf
        "%s graph=%s/%d"
        (keyed event key)
        (G.Uuid.to_string graph_id)
        graph_generation
    in
    function
    | Reserve_requested (key, scope, _) ->
      scoped "reserve" key scope.graph_id scope.graph_generation
    | Release_requested (key, scope) ->
      scoped "release" key scope.graph_id scope.graph_generation
    | Unallocated_release_requested (key, owner) ->
      scoped "release unallocated" key owner.graph_id owner.graph_generation
    | Physical_release_completed (key, scope) ->
      scoped "physical release ACK" key scope.graph_id scope.graph_generation
    | Advance_requested key -> keyed "advance" key
    | Creator_completed key -> keyed "creator done" key
    | Finalize_requested (key, owner) ->
      scoped "finalize" key owner.graph_id owner.graph_generation
    | Registration_retired registration -> Printf.sprintf "retire(%Ld)" registration
  ;;

  let same_scope (a : S.graph_scope) (b : S.graph_scope) =
    G.Uuid.equal a.graph_id b.graph_id
    && a.graph_generation = b.graph_generation
    && a.account.user_id = b.account.user_id
    && Uri.equal a.account.managed_sync_origin b.account.managed_sync_origin
    && a.account.account_generation = b.account.account_generation
    && a.account.lifecycle_generation = b.account.lifecycle_generation
  ;;

  let same_owner (scope : S.graph_scope) (owner : S.timeline_scope) =
    G.Uuid.equal scope.graph_id owner.graph_id
    && scope.graph_generation = owner.graph_generation
    && scope.account.account_generation = owner.startup.account_generation
  ;;

  let equal_owner (a : S.timeline_scope) (b : S.timeline_scope) =
    G.Uuid.equal a.graph_id b.graph_id
    && a.graph_generation = b.graph_generation
    && a.startup.account_generation = b.startup.account_generation
  ;;

  let valid_read registration scope read =
    let (Worker_pure_read.Read_query (budget, query)) = read in
    let owner = Worker_pure_read.For_worker.read_budget_owner budget in
    let maximum_bytes = Worker_pure_read.For_worker.read_budget_maximum_bytes budget in
    registration > 0L
    && maximum_bytes > 0
    && maximum_bytes <= Worker_pure_data.maximum_response_bytes
    && Worker_pure_read.observable query
    && Worker_pure_read.matches_asset_scope owner scope
    && Worker_pure_read.For_worker.binding_serial
         (Worker_pure_read.For_worker.session_binding owner)
       = registration
    && Result.is_ok (Worker_pure_read.validate_query owner budget query)
  ;;

  let reserve_read state ((registration, _) as key) scope read =
    if not (valid_read registration scope read)
    then state, Invalid
    else if registration <= state.closed
    then state, Retired
    else (
      match Entries.find_opt key state.entries with
      | Some (Gone old | Closing old) ->
        state, if same_scope scope old then Retired else Mismatch
      | Some (Gone_unallocated old) ->
        state, if same_owner scope old then Retired else Mismatch
      | Some (Live old) ->
        ( state
        , if
            same_scope scope old.scope
            && Worker_pure_read.equal_packed_query old.read read
          then Existing
          else Mismatch )
      | None when Entries.mem key state.finished -> state, Retired
      | None when state.active >= 256 || state.retained >= 8192 -> state, Full
      | None ->
        ( { state with
            entries = Entries.add key (Live { scope; read; epoch = 0L }) state.entries
          ; active = state.active + 1
          ; retained = state.retained + 1
          }
        , Start ))
  ;;

  let request_release state ((registration, _) as key) scope =
    match Entries.find_opt key state.entries with
    | Some (Live old) when same_scope scope old.scope ->
      { state with entries = Entries.add key (Closing old.scope) state.entries }, Release
    | Some (Closing old) when same_scope scope old -> state, Release
    | Some (Gone old) when same_scope scope old -> state, Already_released
    | Some (Gone_unallocated old) when same_owner scope old -> state, Already_released
    | Some _ -> state, Wrong_owner
    | None when registration > 0L && registration <= state.closed -> state, Unknown
    | None when registration <= 0L || state.retained >= 8192 -> state, Release_full
    | None ->
      ( { state with
          entries = Entries.add key (Gone scope) state.entries
        ; retained = (state.retained + if Entries.mem key state.finished then 0 else 1)
        }
      , Unknown )
  ;;

  let request_unallocated_release
        state
        ((registration, _) as key)
        (owner : S.timeline_scope)
    =
    match Entries.find_opt key state.entries with
    | Some (Gone_unallocated old) when equal_owner owner old -> state, Already_released
    | Some _ -> state, Wrong_owner
    | None when registration > 0L && registration <= state.closed -> state, Unknown
    | None
      when registration <= 0L
           || owner.startup.account_generation < 0
           || owner.graph_generation < 0
           || state.retained >= 8192 -> state, Release_full
    | None ->
      ( { state with
          entries = Entries.add key (Gone_unallocated owner) state.entries
        ; retained = (state.retained + if Entries.mem key state.finished then 0 else 1)
        }
      , Unknown )
  ;;

  let acknowledge_release state key scope =
    match Entries.find_opt key state.entries with
    | Some (Closing old) when same_scope old scope ->
      { state with
        entries = Entries.add key (Gone old) state.entries
      ; active = state.active - 1
      }
    | _ -> state
  ;;

  let advance_epoch state key =
    match Entries.find_opt key state.entries with
    | Some (Live old) when old.epoch < Int64.max_int ->
      let epoch = Int64.succ old.epoch in
      ( { state with entries = Entries.add key (Live { old with epoch }) state.entries }
      , Some epoch )
    | _ -> state, None
  ;;

  let current state ~registration ~id ~epoch =
    match Entries.find_opt (registration, id) state.entries with
    | Some (Live value) -> value.epoch = epoch
    | _ -> false
  ;;

  let scope state ~registration ~id =
    match Entries.find_opt (registration, id) state.entries with
    | Some (Live value) -> Some value.scope
    | Some (Gone scope | Closing scope) -> Some scope
    | Some (Gone_unallocated _) | None -> None
  ;;

  let epoch state ~registration ~id =
    match Entries.find_opt (registration, id) state.entries with
    | Some (Live value) -> Some value.epoch
    | _ -> None
  ;;

  let record_creator_completion state ((registration, _) as key) =
    if
      registration <= 0L
      || (registration <= state.closed && not (Entries.mem key state.entries))
    then state
    else (
      let known = Entries.mem key state.entries || Entries.mem key state.finished in
      { state with
        finished = Entries.add key () state.finished
      ; retained = (state.retained + if known then 0 else 1)
      })
  ;;

  let finalize_released state key owner =
    let remove () =
      let known = Entries.mem key state.entries || Entries.mem key state.finished in
      ( { state with
          entries = Entries.remove key state.entries
        ; finished = Entries.remove key state.finished
        ; retained = (state.retained - if known then 1 else 0)
        }
      , Ok () )
    in
    match Entries.find_opt key state.entries with
    | None -> remove ()
    | Some (Gone scope) when same_owner scope owner && Entries.mem key state.finished ->
      remove ()
    | Some (Gone_unallocated actual)
      when equal_owner actual owner && Entries.mem key state.finished -> remove ()
    | Some _ ->
      state, Error "Observation owner, creator or physical cleanup is not settled"
  ;;

  let active state = state.active
  let retained state = state.retained

  let retire_binding state registration =
    let entries =
      Entries.filter (fun (binding, _) _ -> binding <> registration) state.entries
    in
    let active, retained =
      Entries.fold
        (fun _ entry (active, retained) ->
           ( (active
              +
              match entry with
              | Live _ | Closing _ -> 1
              | Gone _ | Gone_unallocated _ -> 0)
           , retained + 1 ))
        entries
        (0, 0)
    in
    let finished =
      Entries.filter (fun (binding, _) _ -> binding <> registration) state.finished
    in
    let retained =
      Entries.fold
        (fun key () count -> count + if Entries.mem key entries then 0 else 1)
        finished
        retained
    in
    { entries; finished; closed = max state.closed registration; active; retained }
  ;;

  let step state = function
    | Reserve_requested (key, scope, read) ->
      let next, decision = reserve_read state key scope read in
      { next; effects = [ Reserved decision ] }
    | Release_requested (key, scope) ->
      let next, decision = request_release state key scope in
      { next; effects = [ Release_decided decision ] }
    | Unallocated_release_requested (key, owner) ->
      let next, decision = request_unallocated_release state key owner in
      { next; effects = [ Release_decided decision ] }
    | Physical_release_completed (key, scope) ->
      { next = acknowledge_release state key scope; effects = [] }
    | Advance_requested key ->
      let next, epoch = advance_epoch state key in
      { next; effects = [ Epoch_advanced epoch ] }
    | Creator_completed key ->
      { next = record_creator_completion state key; effects = [] }
    | Finalize_requested (key, owner) ->
      let next, result = finalize_released state key owner in
      { next; effects = [ Finalized result ] }
    | Registration_retired registration ->
      { next = retire_binding state registration; effects = [] }
  ;;

  let reserve state ~registration ~id ~scope ~read =
    match step state (Reserve_requested ((registration, id), scope, read)) with
    | { next; effects = [ Reserved decision ] } -> next, decision
    | _ -> assert false
  ;;

  let release_decision state event =
    match step state event with
    | { next; effects = [ Release_decided decision ] } -> next, decision
    | _ -> assert false
  ;;

  let release state ~registration ~id ~scope =
    release_decision state (Release_requested ((registration, id), scope))
  ;;

  let release_unallocated state ~registration ~id ~owner =
    release_decision state (Unallocated_release_requested ((registration, id), owner))
  ;;

  let released state ~registration ~id ~scope =
    (step state (Physical_release_completed ((registration, id), scope))).next
  ;;

  let advance state ~registration ~id =
    match step state (Advance_requested (registration, id)) with
    | { next; effects = [ Epoch_advanced epoch ] } -> next, epoch
    | _ -> assert false
  ;;

  let creator_finished state ~registration ~id =
    (step state (Creator_completed (registration, id))).next
  ;;

  let finalize state ~registration ~id ~owner =
    match step state (Finalize_requested ((registration, id), owner)) with
    | { next; effects = [ Finalized result ] } -> next, result
    | _ -> assert false
  ;;

  let retire_registration state ~registration =
    (step state (Registration_retired registration)).next
  ;;

  module Test :
    Stm_spec.TEST
    with type t = t
     and type input_event = input_event
     and type output_instruction = output_instruction
     and type transition = transition
     and type config = config
     and type init_error = init_error = struct
    type nonrec t = t
    type nonrec input_event = input_event
    type nonrec output_instruction = output_instruction

    type nonrec transition = transition =
      { next : t
      ; effects : output_instruction list
      }

    type nonrec config = config
    type nonrec init_error = init_error

    let initial = initial
    let step = step
    let show_input_event = show_input_event
    let show = show

    (* Stale and malformed inputs are meaningful reducer inputs. *)
    let precond _ _ = true

    let retained_scope_equal (left : S.graph_scope) (right : S.graph_scope) =
      same_scope left right
      && left.account.presentation_generation = right.account.presentation_generation
    ;;

    let entry_equal left right =
      match left, right with
      | Live a, Live b ->
        retained_scope_equal a.scope b.scope
        && a.epoch = b.epoch
        && Read.equal_packed_query a.read b.read
      | Closing a, Closing b | Gone a, Gone b -> retained_scope_equal a b
      | Gone_unallocated a, Gone_unallocated b ->
        equal_owner a b
        && a.startup.presentation_generation = b.startup.presentation_generation
      | _ -> false
    ;;

    let open_count = function
      | Some (Live _ | Closing _) -> 1
      | _ -> 0
    ;;

    let known_count entry finished = Bool.to_int (Option.is_some entry || finished)

    let check_key state next key check =
      let before = Entries.find_opt key state.entries in
      let after = Entries.find_opt key next.entries in
      let had_creator = Entries.mem key state.finished in
      let has_creator = Entries.mem key next.finished in
      check before after had_creator has_creator
      && next.closed = state.closed
      && next.active - state.active = open_count after - open_count before
      && next.retained - state.retained
         = known_count after has_creator - known_count before had_creator
      && Entries.equal
           entry_equal
           (Entries.remove key state.entries)
           (Entries.remove key next.entries)
      && Entries.equal
           ( = )
           (Entries.remove key state.finished)
           (Entries.remove key next.finished)
    ;;

    let check_entry state next key check =
      check_key state next key (fun before after had_creator has_creator ->
        had_creator = has_creator && check before after had_creator)
    ;;

    let unchanged = Option.equal entry_equal

    let matching_graph scope = function
      | Live { scope = stored; _ } | Closing stored | Gone stored ->
        same_scope scope stored
      | Gone_unallocated owner -> same_owner scope owner
    ;;

    let accounts_for_retirement state next registration =
      let preserved old current eq =
        Entries.for_all (fun (serial, _) _ -> serial <> registration) current
        && Entries.for_all
             (fun ((serial, _) as key) value ->
                serial = registration
                || Option.fold ~none:false ~some:(eq value) (Entries.find_opt key current))
             old
        && Entries.for_all (fun key _ -> Entries.mem key old) current
      in
      let old_active, old_retained =
        Entries.fold
          (fun binding entry (active, retained) ->
             if fst binding = registration
             then active + open_count (Some entry), retained + 1
             else active, retained)
          state.entries
          (0, 0)
      in
      let finished_only =
        Entries.fold
          (fun binding () count ->
             if fst binding = registration && not (Entries.mem binding state.entries)
             then count + 1
             else count)
          state.finished
          0
      in
      next.closed = max state.closed registration
      && next.active = state.active - old_active
      && next.retained = state.retained - old_retained - finished_only
      && preserved state.entries next.entries entry_equal
      && preserved state.finished next.finished ( = )
    ;;

    let postcond state input { next; effects } =
      match input, effects with
      | Reserve_requested (((registration, _) as key), scope, read), [ Reserved result ]
        ->
        check_entry state next key (fun before after creator_done ->
          let valid = valid_read registration scope read in
          let retired = registration <= state.closed in
          let has_capacity = state.active < 256 && state.retained < 8192 in
          match result with
          | Start ->
            valid
            && (not retired)
            && has_capacity
            && (not creator_done)
            && before = None
            && unchanged after (Some (Live { scope; read; epoch = 0L }))
          | Invalid -> (not valid) && unchanged before after
          | Existing | Retired | Mismatch | Full ->
            valid
            && unchanged before after
            &&
            if retired
            then result = Retired
            else (
              match before with
              | None when creator_done -> result = Retired
              | None -> (not has_capacity) && result = Full
              | Some (Live old) ->
                if same_scope scope old.scope && Read.equal_packed_query old.read read
                then result = Existing
                else result = Mismatch
              | Some entry ->
                if matching_graph scope entry then result = Retired else result = Mismatch))
      | Release_requested (((registration, _) as key), scope), [ Release_decided result ]
        ->
        check_entry state next key (fun before after _ ->
          match before with
          | Some entry when not (matching_graph scope entry) ->
            result = Wrong_owner && unchanged before after
          | Some (Live old) ->
            result = Release && unchanged after (Some (Closing old.scope))
          | Some (Closing _) -> result = Release && unchanged before after
          | Some (Gone _ | Gone_unallocated _) ->
            result = Already_released && unchanged before after
          | None ->
            if registration > 0L && registration <= state.closed
            then result = Unknown && after = None
            else if registration <= 0L || state.retained >= 8192
            then result = Release_full && after = None
            else result = Unknown && unchanged after (Some (Gone scope)))
      | ( Unallocated_release_requested (((registration, _) as key), owner)
        , [ Release_decided result ] ) ->
        check_entry state next key (fun before after _ ->
          match before with
          | Some (Gone_unallocated old) when equal_owner owner old ->
            result = Already_released && unchanged before after
          | Some _ -> result = Wrong_owner && unchanged before after
          | None ->
            if registration > 0L && registration <= state.closed
            then result = Unknown && after = None
            else if
              registration <= 0L
              || state.retained >= 8192
              || owner.startup.account_generation < 0
              || owner.graph_generation < 0
            then result = Release_full && after = None
            else result = Unknown && unchanged after (Some (Gone_unallocated owner)))
      | Physical_release_completed (key, scope), [] ->
        check_entry state next key (fun before after _ ->
          match before with
          | Some (Closing old) when same_scope old scope ->
            unchanged after (Some (Gone old))
          | _ -> unchanged before after)
      | Advance_requested key, [ Epoch_advanced epoch ] ->
        check_entry state next key (fun before after _ ->
          match before, after, epoch with
          | Some (Live old), Some (Live advanced), Some next_epoch ->
            old.epoch < Int64.max_int
            && next_epoch = Int64.succ old.epoch
            && entry_equal (Live advanced) (Live { old with epoch = next_epoch })
          | Some (Live old), _, None when old.epoch < Int64.max_int -> false
          | _, _, None -> unchanged before after
          | _ -> false)
      | Creator_completed ((registration, _) as key), [] ->
        check_key state next key (fun before after had_creator has_creator ->
          unchanged before after
          && has_creator
             = (had_creator
                || (registration > 0L && (registration > state.closed || before <> None))
               ))
      | Finalize_requested (key, owner), [ Finalized result ] ->
        check_key state next key (fun before after had_creator has_creator ->
          let may_forget =
            match before with
            | None -> true
            | Some (Gone scope) -> had_creator && same_owner scope owner
            | Some (Gone_unallocated old) -> had_creator && equal_owner old owner
            | Some (Live _ | Closing _) -> false
          in
          if may_forget
          then Result.is_ok result && after = None && not has_creator
          else
            Result.is_error result && unchanged before after && had_creator = has_creator)
      | Registration_retired registration, [] ->
        accounts_for_retirement state next registration
      | _ -> false
    ;;

    let timeline (scope : S.graph_scope) : S.timeline_scope =
      { graph_id = scope.graph_id
      ; graph_generation = scope.graph_generation
      ; startup =
          { account_generation = scope.account.account_generation
          ; presentation_generation = scope.account.presentation_generation
          }
      }
    ;;

    let arb_input_event state =
      let open QCheck.Gen in
      let fresh_id =
        G.Uuid.of_string "10000000-0000-4000-8000-000000007099" |> Result.get_ok
      in
      let first_open =
        if state.closed = Int64.max_int then state.closed else Int64.succ state.closed
      in
      let detached : S.timeline_scope =
        { startup = { account_generation = 0; presentation_generation = 0 }
        ; graph_id = fresh_id
        ; graph_generation = 0
        }
      in
      let for_owner ((serial, _) as key) (owner : S.timeline_scope) =
        let foreign = { owner with graph_generation = owner.graph_generation lxor 1 } in
        [ Advance_requested key
        ; Creator_completed key
        ; Finalize_requested (key, owner)
        ; Finalize_requested (key, foreign)
        ; Unallocated_release_requested (key, owner)
        ; Registration_retired serial
        ]
      in
      let for_scope key (scope : S.graph_scope) =
        let foreign = { scope with graph_generation = scope.graph_generation lxor 1 } in
        [ Release_requested (key, scope)
        ; Release_requested (key, foreign)
        ; Physical_release_completed (key, scope)
        ; Physical_release_completed (key, foreign)
        ]
        @ for_owner key (timeline scope)
      in
      let for_entry (((serial, id) as key), entry) =
        match entry with
        | Live { scope; read; _ } ->
          let different_id =
            if G.Uuid.equal id fresh_id then scope.graph_id else fresh_id
          in
          [ Reserve_requested (key, scope, read)
          ; Reserve_requested ((serial, different_id), scope, read)
          ; Reserve_requested ((Int64.logxor serial 1L, id), scope, read)
          ]
          @ for_scope key scope
        | Closing scope | Gone scope -> for_scope key scope
        | Gone_unallocated owner -> for_owner key owner
      in
      let choose_from bindings events =
        match bindings with
        | [] -> []
        | _ -> [ (5, oneof_list bindings >>= fun binding -> oneof_list (events binding)) ]
      in
      let idle =
        oneof_list [ 0L; state.closed; first_open ]
        >>= fun serial -> oneof_list (for_owner (serial, fresh_id) detached)
      in
      oneof_weighted
        ((2, idle)
         :: (choose_from (Entries.bindings state.entries) for_entry
             @ choose_from (Entries.bindings state.finished) (fun (key, ()) ->
               for_owner key detached)))
      |> QCheck.make ~print:show_input_event
    ;;
  end
end

module Changefeed_owner = struct
  module Machine = struct
    type ownership = Unclaimed | Registered of int64 | Retired of int64
    type retained = { read : Read.packed_query; batch : Read.change_batch }

    type t =
      { owner : ownership
      ; pending : retained option
      ; acknowledged : (string * string) option
      ; resync : bool
      ; windows : int
      ; bytes : int
      }

    type pull = Read | Cached of Read.change_batch | Refused
    type ack = { registration : int64; generation : string; through : string }

    type input_event =
      | Claim of int64
      | Pull of { registration : int64; read : Read.packed_query }
      | Remember of { registration : int64; read : Read.packed_query; batch : Read.change_batch }
      | Check_ack of ack
      | Acknowledged of ack
      | Retain_window of int
      | Release_windows of { count : int; encoded_bytes : int }
      | Invalidate
      | Retire of int64

    type output_instruction =
      | Claim_result of bool
      | Pull_result of pull
      | Remember_result of (unit, string) result
      | Ack_allowed of bool
      | Window_retained
      | Discard_history
      | Release_rejected

    type transition = { next : t; effects : output_instruction list }
    type config = unit
    type init_error = |

    let empty =
      { owner = Unclaimed; pending = None; acknowledged = None; resync = false
      ; windows = 0; bytes = 0
      }
    ;;

    let initial () = Ok empty
    let owns state registration = state.owner = Registered registration

    let decide_pull state ~registration ~read =
      let module F = Read.For_worker in
      let Read.Read_query (budget, query) = read in
      match query with
      | Read.Changes _ when owns state registration ->
        let owner = F.read_budget_owner budget in
        if F.binding_serial (F.session_binding owner) <> registration
        then Refused
        else
          (match Read.validate_query owner budget query, state.pending with
           | Ok (), None -> Read
           | Ok (), Some retained when Read.equal_packed_query read retained.read ->
             Cached retained.batch
           | _ -> Refused)
      | _ -> Refused
    ;;

    let pending_matches state ack =
      match state.pending with
      | Some { batch; _ } -> batch.generation = ack.generation && batch.through = ack.through
      | None -> false
    ;;

    let ack_allowed state ack ~matches_pending =
      owns state ack.registration
      && (matches_pending || state.acknowledged = Some (ack.generation, ack.through))
    ;;

    let reset_history state =
      { state with pending = None; acknowledged = None; resync = true; windows = 0; bytes = 0 }
    ;;

    let show state =
      let owner =
        match state.owner with
        | Unclaimed -> "unclaimed"
        | Registered id -> Printf.sprintf "registered(%Ld)" id
        | Retired id -> Printf.sprintf "retired(%Ld)" id
      in
      Printf.sprintf "%s pending=%b acknowledged=%b resync=%b windows=%d bytes=%d"
        owner (Option.is_some state.pending) (Option.is_some state.acknowledged)
        state.resync state.windows state.bytes
    ;;

    let show_input_event =
      let show_ack name ack =
        Printf.sprintf "%s(%Ld, %S, %S)" name ack.registration ack.generation ack.through
      in
      let show_read name registration (Read.Read_query (budget, query)) =
        let module F = Read.For_worker in
        let binding = F.session_binding (F.read_budget_owner budget) in
        let query =
          match query with
          | Read.Changes { generation; after } ->
            Printf.sprintf "changes generation=%S after=%s" generation
              (Option.fold ~none:"none" ~some:(Printf.sprintf "%S") after)
          | _ -> "non-change query"
        in
        Printf.sprintf "%s(%Ld, binding=%Ld, %s, budget=%d)" name registration
          (F.binding_serial binding) query (F.read_budget_maximum_bytes budget)
      in
      function
      | Claim registration -> Printf.sprintf "claim(%Ld)" registration
      | Pull { registration; read } -> show_read "pull" registration read
      | Remember { registration; read; batch } ->
        Printf.sprintf "%s through=%S" (show_read "remember" registration read) batch.through
      | Check_ack ack -> show_ack "check_ack" ack
      | Acknowledged ack -> show_ack "acknowledged" ack
      | Retain_window bytes -> Printf.sprintf "retain_window(%d)" bytes
      | Release_windows { count; encoded_bytes } ->
        Printf.sprintf "release_windows(%d, %d)" count encoded_bytes
      | Invalidate -> "invalidate"
      | Retire registration -> Printf.sprintf "retire(%Ld)" registration
    ;;

    let step state event =
      let reply next instruction = { next; effects = [ instruction ] } in
      let quiet next = { next; effects = [] } in
      match event with
      | Claim registration ->
        (match state.owner with
         | Unclaimed when registration > 0L ->
           reply { state with owner = Registered registration } (Claim_result true)
         | Registered actual -> reply state (Claim_result (actual = registration))
         | Retired previous when registration > previous ->
           let next =
             { state with owner = Registered registration; pending = None
             ; acknowledged = None; resync = false
             }
           in
           reply next (Claim_result true)
         | Unclaimed | Retired _ -> reply state (Claim_result false))
      | Pull { registration; read } ->
        reply state (Pull_result (decide_pull state ~registration ~read))
      | Remember { registration; read; batch } ->
        let Read.Read_query (budget, query) = read in
        (match decide_pull state ~registration ~read, query with
         | Read, Read.Changes _ ->
           (match Read.validate_value (Read.For_worker.read_budget_owner budget) budget query batch with
            | Ok () ->
              reply { state with pending = Some { read; batch }; resync = false }
                (Remember_result (Ok ()))
            | Error _ ->
              reply state (Remember_result (Error "Changefeed response does not match its retained pull")))
         | _ -> reply state (Remember_result (Error "Changefeed ownership or retained response mismatch")))
      | Check_ack ack ->
        reply state (Ack_allowed (ack_allowed state ack ~matches_pending:(pending_matches state ack)))
      | Acknowledged ack ->
        let matches_pending = pending_matches state ack in
        if ack_allowed state ack ~matches_pending
        then
          quiet
            { state with
              acknowledged = Some (ack.generation, ack.through)
            ; pending = (if matches_pending then None else state.pending)
            }
        else quiet state
      | Retain_window encoded_bytes ->
        if encoded_bytes <= 0
           || state.windows >= 256
           || encoded_bytes > Worker_pure_data.maximum_response_bytes - state.bytes
        then reply (reset_history state) Discard_history
        else
          reply { state with windows = state.windows + 1; bytes = state.bytes + encoded_bytes }
            Window_retained
      | Release_windows { count; encoded_bytes } ->
        if count < 0 || count > state.windows || encoded_bytes < 0 || encoded_bytes > state.bytes
        then reply state Release_rejected
        else quiet { state with windows = state.windows - count; bytes = state.bytes - encoded_bytes }
      | Invalidate -> quiet (reset_history state)
      | Retire registration ->
        if owns state registration
        then
          quiet
            { state with owner = Retired registration; pending = None
            ; acknowledged = None; resync = false
            }
        else quiet state
    ;;
  end

  include Machine

  let unclaimed state = state.owner = Unclaimed
  let needs_resync state = state.resync

  let claim state ~registration =
    match step state (Claim registration) with
    | { next; effects = [ Claim_result accepted ] } -> next, accepted
    | _ -> assert false
  ;;

  let pull state ~registration ~read =
    match (step state (Pull { registration; read })).effects with
    | [ Pull_result decision ] -> decision
    | _ -> assert false
  ;;

  let remember state ~registration ~read batch =
    match step state (Remember { registration; read; batch }) with
    | { next; effects = [ Remember_result (Ok ()) ] } -> Ok next
    | { effects = [ Remember_result (Error message) ]; _ } -> Error message
    | _ -> assert false
  ;;

  let may_ack state ~registration ~generation ~through =
    match (step state (Check_ack { registration; generation; through })).effects with
    | [ Ack_allowed allowed ] -> allowed
    | _ -> assert false
  ;;

  let acknowledged state ~registration ~generation ~through =
    (step state (Acknowledged { registration; generation; through })).next
  ;;

  let retain_window state ~encoded_bytes =
    match step state (Retain_window encoded_bytes) with
    | { next; effects = [ Window_retained ] } -> next, true
    | { next; effects = [ Discard_history ] } -> next, false
    | _ -> assert false
  ;;

  let release_windows state ~count ~encoded_bytes =
    match step state (Release_windows { count; encoded_bytes }) with
    | { next; effects = [] } -> next
    | { effects = [ Release_rejected ]; _ } ->
      invalid_arg "Changefeed retention accounting mismatch"
    | _ -> assert false
  ;;

  let invalidate state = (step state Invalidate).next
  let retire state ~registration = (step state (Retire registration)).next

  module Test = struct
    include Machine

    (* Stale events, foreign deliveries and invalid accounting are observable rejections. *)
    let precond _ _ = true

    let postcond state event { next; effects } =
      let exact expected instructions = next = expected && effects = instructions in
      let unchanged instructions = exact state instructions in
      let history_reset instructions =
        exact
          { state with pending = None; acknowledged = None; resync = true; windows = 0; bytes = 0 }
          instructions
      in
      let valid_change_query registration (Read.Read_query (budget, query)) =
        let module F = Read.For_worker in
        let owner = F.read_budget_owner budget in
        match query with
        | Read.Changes _ ->
          F.binding_serial (F.session_binding owner) = registration
          && Result.is_ok (Read.validate_query owner budget query)
        | _ -> false
      in
      let ack_evidence ack =
        let cursor = ack.generation, ack.through in
        let delivered =
          Option.map (fun { batch; _ } -> batch.generation, batch.through) state.pending
        in
        let matches_delivery = delivered = Some cursor in
        let admitted =
          state.owner = Registered ack.registration
          && (matches_delivery || state.acknowledged = Some cursor)
        in
        cursor, matches_delivery, admitted
      in
      let observations state =
        unclaimed state = (match state.owner with Unclaimed -> true | _ -> false)
        && needs_resync state = state.resync
      in
      observations state && observations next
      && match event with
      | Claim registration ->
        let admitted owner = exact owner [ Claim_result true ] in
        (match state.owner with
         | Unclaimed when registration > 0L ->
           admitted { state with owner = Registered registration }
         | Registered current when registration = current -> admitted state
         | Retired former when registration > former ->
           admitted
             { state with owner = Registered registration; pending = None
             ; acknowledged = None; resync = false
             }
         | _ -> unchanged [ Claim_result false ])
      | Pull { registration; read } ->
        let decision =
          if state.owner <> Registered registration || not (valid_change_query registration read)
          then Refused
          else
            match state.pending with
            | None -> Read
            | Some delivery ->
              if Read.equal_packed_query delivery.read read then Cached delivery.batch else Refused
        in
        unchanged [ Pull_result decision ]
      | Remember { registration; read; batch } ->
        let response_valid =
          let Read.Read_query (budget, query) = read in
          match query with
          | Read.Changes _ ->
            Result.is_ok (Read.validate_value (Read.For_worker.read_budget_owner budget) budget query batch)
          | _ -> false
        in
        let expected =
          state.owner = Registered registration && state.pending = None
          && valid_change_query registration read && response_valid
        in
        (match effects with
         | [ Remember_result (Ok ()) ] ->
           expected && next = { state with pending = Some { read; batch }; resync = false }
         | [ Remember_result (Error _) ] -> not expected && next = state
         | _ -> false)
      | Check_ack ack ->
        let _, _, admitted = ack_evidence ack in
        unchanged [ Ack_allowed admitted ]
      | Acknowledged ack ->
        let cursor, matches_delivery, admitted = ack_evidence ack in
        if admitted
        then
          exact
            { state with acknowledged = Some cursor
            ; pending = (if matches_delivery then None else state.pending)
            }
            []
        else unchanged []
      | Retain_window encoded_bytes ->
        let bytes = Int64.(add (of_int state.bytes) (of_int encoded_bytes)) in
        if encoded_bytes > 0 && state.windows + 1 <= 256
           && bytes <= Int64.of_int Worker_pure_data.maximum_response_bytes
        then exact { state with windows = state.windows + 1; bytes = Int64.to_int bytes }
               [ Window_retained ]
        else history_reset [ Discard_history ]
      | Release_windows { count; encoded_bytes } ->
        let windows = state.windows - count and bytes = state.bytes - encoded_bytes in
        if count >= 0 && encoded_bytes >= 0 && windows >= 0 && bytes >= 0
        then exact { state with windows; bytes } []
        else unchanged [ Release_rejected ]
      | Invalidate -> history_reset []
      | Retire registration ->
        if state.owner = Registered registration
        then
          exact
            { state with owner = Retired registration; pending = None
            ; acknowledged = None; resync = false
            }
            []
        else unchanged []
    ;;

    let fixture_budget registration =
      let module F = Read.For_worker in
      let graph_id =
        Logseq_db_types.Graph_types.Uuid.of_string "10000000-0000-4000-8000-000000000001"
        |> Result.get_ok
      in
      let account : Sync.account_scope =
        { managed_sync_origin = Uri.of_string "https://example.test"
        ; user_id = "changefeed-contract"
        ; account_generation = 1
        ; presentation_generation = 0
        ; lifecycle_generation = 1L
        }
      in
      let asset_scope : Sync.graph_scope = { account; graph_id; graph_generation = 1 } in
      let scope : Sync.timeline_scope =
        { startup = { account_generation = 1; presentation_generation = 0 }
        ; graph_id
        ; graph_generation = 1
        }
      in
      let limits : Worker_pure_data.capability_limits =
        { response_budget_bytes = Worker_pure_data.maximum_response_bytes
        ; outbox_max_records = 1
        ; outbox_max_bytes = 16384
        ; change_max_items = 256
        ; change_max_bytes = 16384
        ; dispatcher_capacity = 1
        ; wire_batch_max_bytes = 16384
        }
      in
      let incarnation =
        Read.worker_incarnation
          ~runtime_epoch:(Journal_worker_ids.Runtime.Epoch.of_int64 1L)
          ~worker_generation:(Journal_worker_ids.Worker.Generation.of_int64 1L)
      in
      let binding =
        F.binding ~serial:registration ~incarnation
          ~origin:(Uri.to_string account.managed_sync_origin) ~user:account.user_id
      in
      let owner =
        F.session ~binding ~graph:graph_id ~account:account.account_generation
          ~lifecycle:account.lifecycle_generation
          ~generation:asset_scope.graph_generation ~scope ~asset_scope ~limits
      in
      F.read_budget ~owner ~maximum_items:1 ~maximum_bytes:16384
    ;;

    let arb_input_event state =
      let registration, competitor =
        match state.owner with
        | Unclaimed -> 71L, 72L
        | Registered current | Retired current ->
          current, (if current = Int64.max_int then 71L else Int64.succ current)
      in
      let budget = fixture_budget registration in
      let foreign_budget = fixture_budget competitor in
      let generation = "g" in
      let after = Option.map snd state.acknowledged in
      let through = if after = Some "w1" then "w2" else "w1" in
      let query = Read.Changes { generation; after } in
      let read = Read.For_worker.pack_query budget query in
      let batch budget =
        let window : Worker_pure_data.change_window =
          { id = through; predecessor = "p0"; successor = "p1"; block_uuids = []
          ; page_uuids = []; structure_interests = []
          }
        in
        Read.For_worker.change_batch ~change_owner:(Read.For_worker.read_budget_owner budget)
          ~generation ~from_exclusive:after ~through ~windows:[ window ] ~next:None
      in
      let foreign_batch = batch foreign_budget in
      let wrong_ack = { registration; generation; through = "unknown" } in
      let ack_events (generation, through) =
        let ack = { registration; generation; through } in
        [ Check_ack ack; Acknowledged ack; Acknowledged { ack with registration = competitor }
        ; Check_ack { ack with generation = "wrong" }
        ]
      in
      let acknowledged_events = Option.fold ~none:[] ~some:ack_events state.acknowledged in
      let pending_events =
        match state.pending with
        | None -> []
        | Some { read; batch } ->
          Pull { registration; read } :: ack_events (batch.generation, batch.through)
      in
      let byte_room = Worker_pure_data.maximum_response_bytes - state.bytes in
      let events =
        [ Claim registration; Claim competitor; Claim (Int64.pred registration); Claim 0L
        ; Retire registration; Retire competitor
        ; Pull { registration; read }; Pull { registration = competitor; read }
        ; Pull { registration; read = Read.For_worker.pack_query budget Read.Graph_info }
        ; Remember { registration; read; batch = batch budget }
        ; Remember { registration; read; batch = foreign_batch }
        ; Remember
            { registration
            ; read = Read.For_worker.pack_query foreign_budget query
            ; batch = foreign_batch
            }
        ; Check_ack wrong_ack; Acknowledged wrong_ack
        ; Retain_window 1; Retain_window byte_room; Retain_window (byte_room + 1)
        ; Release_windows { count = state.windows; encoded_bytes = state.bytes }
        ; Release_windows { count = state.windows + 1; encoded_bytes = 0 }
        ; Release_windows { count = 0; encoded_bytes = state.bytes + 1 }
        ; Invalidate
        ]
      in
      QCheck.oneof_list ~print:show_input_event (pending_events @ acknowledged_events @ events)
    ;;
  end
end


module Orphan_cleanup = struct
  type resource = { scope : Logseq_sync_pure_reducer.Core.graph_scope; handle : string }

  let resource_key { scope; handle } =
    let account = scope.account in
    ( Uri.to_string account.managed_sync_origin
    , account.user_id
    , account.account_generation
    , account.presentation_generation
    , account.lifecycle_generation
    , scope.graph_id
    , scope.graph_generation
    , handle )
  ;;

  module Resources = Map.Make (struct
      type t = resource

      let compare a b = Stdlib.compare (resource_key a) (resource_key b)
    end)

  module Queue = Map.Make (Int64)

  type attempt = int64

  type release =
    { resource : resource
    ; attempt : attempt
    ; report_failure : bool
    ; retry_delay : float
    }

  module Machine = struct
    type entry = Queued of int | In_flight of attempt * int

    type t =
      { resources : entry Resources.t
      ; ready : resource Queue.t
      ; serial : attempt
      }

    type input_event =
      | Track of resource
      | Request_release
      | Release_completed of resource * attempt * (unit, string) result

    type output_instruction = Release of release
    type transition = { next : t; effects : output_instruction list }
    type config = unit
    type init_error = |

    let initial () = Ok { resources = Resources.empty; ready = Queue.empty; serial = 0L }
    let count t = Resources.cardinal t.resources
    let acquisition_open t = Resources.is_empty t.resources

    let show_input_event = function
      | Track resource -> Printf.sprintf "Track(graph generation %d)" resource.scope.graph_generation
      | Request_release -> "Request_release"
      | Release_completed (resource, attempt, result) ->
        Printf.sprintf
          "Release_completed(graph generation %d, attempt %Ld, %s)"
          resource.scope.graph_generation
          attempt
          (if Result.is_ok result then "ok" else "error")
    ;;

    let show t = Printf.sprintf "Orphan_cleanup(retained=%d, queued=%d)" (count t) (Queue.cardinal t.ready)

    let enqueue t resource failures =
      { resources = Resources.add resource (Queued failures) t.resources
      ; ready = Queue.add t.serial resource t.ready
      ; serial = Int64.succ t.serial
      }
    ;;

    let retry_delay failures =
      if failures = 0 then 0. else min 1. (0.05 *. (2. ** float_of_int (failures - 1)))
    ;;

    let step t event =
      let silent next = { next; effects = [] } in
      match event with
      | Track resource ->
        silent (if Resources.mem resource t.resources then t else enqueue t resource 0)
      | Request_release ->
        (match Queue.min_binding_opt t.ready with
         | None -> silent t
         | Some (attempt, resource) ->
           let failures =
             match Resources.find resource t.resources with
             | Queued failures -> failures
             | In_flight _ -> assert false
           in
           { next =
               { t with
                 ready = Queue.remove attempt t.ready
               ; resources = Resources.add resource (In_flight (attempt, failures)) t.resources
               }
           ; effects =
               [ Release { resource; attempt; report_failure = failures = 0; retry_delay = retry_delay failures } ]
           })
      | Release_completed (resource, attempt, result) ->
        (match Resources.find_opt resource t.resources with
         | Some (In_flight (current, failures)) when current = attempt ->
           (match result with
            | Ok () -> silent { t with resources = Resources.remove resource t.resources }
            | Error _ -> silent (enqueue t resource (min 6 (failures + 1))))
         | _ -> silent t)
    ;;
  end

  include Machine

  module Test = struct
    include Machine

    (* Duplicate and late inputs are part of the protocol. *)
    let precond _ _ = true

    let delays = [| 0.; 0.05; 0.1; 0.2; 0.4; 0.8; 1. |]

    let postcond t event { next; effects } =
      let queue = Queue.bindings t.ready in
      let next_queue = Queue.bindings next.ready in
      let same_queue =
        List.equal (fun (i, a) (j, b) -> i = j && resource_key a = resource_key b) next_queue
      in
      let same_entries = Resources.equal ( = ) in
      let unchanged () =
        effects = [] && same_entries next.resources t.resources && same_queue queue && next.serial = t.serial
      in
      let only_changed resource expected =
        Resources.find_opt resource next.resources = expected
        && same_entries (Resources.remove resource next.resources) (Resources.remove resource t.resources)
      in
      let enqueued resource failures =
        effects = []
        && only_changed resource (Some (Queued failures))
        && same_queue (queue @ [ t.serial, resource ])
        && next.serial = Int64.succ t.serial
      in
      match event with
      | Track resource ->
        if Resources.mem resource t.resources then unchanged () else enqueued resource 0
      | Request_release ->
        (match queue, effects with
         | [], _ -> unchanged ()
         | (attempt, resource) :: tail, [ Release release ] ->
           (match Resources.find_opt resource t.resources with
            | Some (Queued failures) ->
              only_changed resource (Some (In_flight (attempt, failures)))
              && same_queue tail
              && next.serial = t.serial
              && resource_key release.resource = resource_key resource
              && release.attempt = attempt
              && release.report_failure = (failures = 0)
              && Float.abs (release.retry_delay -. delays.(failures)) < 1e-9
            | _ -> false)
         | _ -> false)
      | Release_completed (resource, attempt, result) ->
        (match Resources.find_opt resource t.resources with
         | Some (In_flight (current, failures)) when attempt = current ->
           (match result with
            | Ok () ->
              effects = [] && only_changed resource None && same_queue queue && next.serial = t.serial
            | Error _ -> enqueued resource (if failures < 6 then failures + 1 else 6))
         | _ -> unchanged ())
    ;;

    let sample_graph_id =
      Logseq_db_types.Graph_types.Uuid.of_string "10000000-0000-4000-8000-000000000001"
      |> Result.get_ok
    ;;

    let sample_account : Logseq_sync_pure_reducer.Core.account_scope =
      { managed_sync_origin = Uri.of_string "https://example.test"
      ; user_id = "orphan-cleanup-test"
      ; account_generation = 1
      ; presentation_generation = 1
      ; lifecycle_generation = 1L
      }
    ;;

    let arb_input_event t =
      let open QCheck.Gen in
      let sample_track =
        map2
          (fun handle graph_generation ->
            let scope = { Logseq_sync_pure_reducer.Core.graph_id = sample_graph_id; graph_generation; account = sample_account } in
            Track { handle = string_of_int handle; scope })
          (int_range 0 4)
          (int_range 1 2)
      in
      let tracked = Resources.bindings t.resources in
      let tracked_events =
        match tracked with
        | [] -> []
        | _ ->
          let resource = map fst (oneof_list tracked) in
          [ 3, map (fun resource -> Track resource) resource
          ; 2, map (fun resource -> Release_completed (resource, t.serial, Ok ())) resource
          ]
      in
      let in_flight =
        List.filter_map
          (function resource, In_flight (attempt, _) -> Some (resource, attempt) | _, Queued _ -> None)
          tracked
      in
      let completion_events =
        match in_flight with
        | [] -> []
        | _ ->
          [ 6,
            map2
              (fun (resource, attempt) succeeded ->
                Release_completed (resource, attempt, if succeeded then Ok () else Error "release failed"))
              (oneof_list in_flight)
              bool
          ]
      in
      QCheck.make ~print:show_input_event
        (oneof_weighted ([ 3, sample_track; 4, return Request_release ] @ tracked_events @ completion_events))
    ;;
  end
end

module Demand_registry = struct
  type owner =
    { registration : int64
    ; scope : Sync.graph_scope
    ; consumer : string
    }

  type payload = Logseq_sync_pure_reducer.Asset_transfer.priority * Logseq_db_types.Asset_descriptor.t list
  type input_event =
    | Reserve of owner * payload
    | Retire of owner
    | Physical_settled of owner
    | Creator_finished of { registration : int64; consumer : string }
    | Finalize of owner
    | Forget_settled of int64

  type reservation = Start | Existing | Retired | Mismatch | Full | Invalid
  type retirement = Release of owner | Already_settled | Unknown | Mismatch | Full
  type output_instruction =
    | Reservation of reservation
    | Retirement of retirement
    | Finalized of (unit, string) result

  module Key = struct
    type t = int64 * string
    let compare = Stdlib.compare
  end

  module Entries = Map.Make (Key)
  module Finished = Set.Make (Key)

  type phase = Active of payload | Retiring | Settled
  type entry = { owner : owner; phase : phase }
  type t = { entries : entry Entries.t; finished : Finished.t; closed : int64 }
  type transition = { next : t; effects : output_instruction list }
  type config = unit
  type init_error = |

  let initial () = Ok { entries = Entries.empty; finished = Finished.empty; closed = 0L }
  let key (owner : owner) = owner.registration, owner.consumer
  let entry t owner = Entries.find_opt (key owner) t.entries
  let store t owner phase =
    { t with entries = Entries.add (key owner) { owner; phase } t.entries }

  let same_scope (a : Sync.graph_scope) (b : Sync.graph_scope) =
    a.graph_id = b.graph_id && a.graph_generation = b.graph_generation
    && a.account.user_id = b.account.user_id
    && Uri.equal a.account.managed_sync_origin b.account.managed_sync_origin
    && a.account.account_generation = b.account.account_generation
    && a.account.lifecycle_generation = b.account.lifecycle_generation

  let admitted t (owner : owner) =
    owner.registration > t.closed
    && match entry t owner with
       | Some { owner = original; phase = Active _ } -> same_scope original.scope owner.scope
       | _ -> false

  let pending t ~registration =
    Entries.fold
      (fun _ entry owners ->
        if entry.owner.registration = registration && entry.phase <> Settled
        then Rrbvec.push_back owners entry.owner
        else owners)
      t.entries Rrbvec.empty

  let valid_owner (owner : owner) =
    owner.registration > 0L && owner.consumer <> "" && String.length owner.consumer <= 512

  let valid_assets assets =
    let budget = Worker_pure_data.maximum_response_bytes in
    List.length assets <= Worker_pure_data.maximum_page_size
    && List.fold_left
         (fun bytes asset ->
           if bytes > budget then bytes
           else bytes + 1 + String.length (Yojson.Safe.to_string (Logseq_db_types.Asset_descriptor.to_yojson asset)))
         2 assets <= budget

  let history_full t = Entries.cardinal t.entries >= 8192
  let active_capacity_full t =
    Entries.fold (fun _ entry count -> if entry.phase = Settled then count else count + 1) t.entries 0
    >= 128

  let reserve t owner ((_, assets) as payload) =
    let decide next result = { next; effects = [Reservation result] } in
    if owner.registration <= t.closed then decide t Retired
    else if not (valid_owner owner && valid_assets assets) then decide t Invalid
    else
      match entry t owner with
      | Some existing when not (same_scope existing.owner.scope owner.scope) -> decide t Mismatch
      | Some { phase = Retiring | Settled; _ } -> decide t Retired
      | Some { phase = Active previous; _ } ->
        decide t (if previous = payload then Existing else Mismatch)
      | None when Finished.mem (key owner) t.finished -> decide t Retired
      | None when history_full t || active_capacity_full t -> decide t Full
      | None -> decide (store t owner (Active payload)) Start

  let retire t owner =
    let decide next result = { next; effects = [Retirement result] } in
    if not (valid_owner owner) then decide t Mismatch
    else
      match entry t owner with
      | Some existing when not (same_scope existing.owner.scope owner.scope) -> decide t Mismatch
      | Some { phase = Settled; _ } -> decide t Already_settled
      | Some existing -> decide (store t existing.owner Retiring) (Release existing.owner)
      | None when owner.registration <= t.closed -> decide t Unknown
      | None when history_full t -> decide t Full
      | None -> decide (store t owner Settled) Unknown

  let step t = function
    | Reserve (owner, payload) -> reserve t owner payload
    | Retire owner -> retire t owner
    | Physical_settled owner ->
      let next =
        match entry t owner with
        | Some { owner = original; phase = Retiring } when same_scope original.scope owner.scope ->
          store t original Settled
        | _ -> t
      in
      { next; effects = [] }
    | Creator_finished { registration; consumer } ->
      let key = registration, consumer in
      let next =
        if registration <= 0L || (registration <= t.closed && not (Entries.mem key t.entries))
        then t
        else { t with finished = Finished.add key t.finished }
      in
      { next; effects = [] }
    | Finalize owner ->
      let key = key owner in
      let remove () =
        { next = { t with entries = Entries.remove key t.entries; finished = Finished.remove key t.finished }
        ; effects = [Finalized (Ok ())]
        }
      in
      (match entry t owner with
       | None -> remove ()
       | Some { owner = original; phase = Settled }
         when same_scope original.scope owner.scope && Finished.mem key t.finished -> remove ()
       | Some _ ->
         { next = t; effects = [Finalized (Error "Demand owner, creator or physical cleanup is not settled")] })
    | Forget_settled registration ->
      let entries =
        Entries.filter (fun (binding, _) entry -> binding > registration || entry.phase <> Settled) t.entries
      in
      let finished = Finished.filter (fun ((binding, _) as key) -> binding > registration || Entries.mem key entries) t.finished in
      { next = { closed = max t.closed registration; entries; finished }; effects = [] }

  let show_key (registration, consumer) = Printf.sprintf "%Ld/%S" registration consumer
  let show_owner (owner : owner) =
    Printf.sprintf "%s graph=%s generation=%d account=%d lifecycle=%Ld"
      (show_key (key owner)) (Logseq_db_types.Graph_types.Uuid.to_string owner.scope.graph_id)
      owner.scope.graph_generation owner.scope.account.account_generation owner.scope.account.lifecycle_generation

  let show_input_event = function
    | Reserve (owner, (priority, assets)) ->
      Printf.sprintf "Reserve %s %s (%d assets)" (show_owner owner)
        (match priority with Foreground -> "foreground" | Background -> "background") (List.length assets)
    | Retire owner -> "Retire " ^ show_owner owner
    | Physical_settled owner -> "Physical_settled " ^ show_owner owner
    | Creator_finished { registration; consumer } -> "Creator_finished " ^ show_key (registration, consumer)
    | Finalize owner -> "Finalize " ^ show_owner owner
    | Forget_settled registration -> Printf.sprintf "Forget_settled %Ld" registration

  let show t =
    let entries =
      Entries.bindings t.entries
      |> List.map (fun (key, entry) ->
        let phase = match entry.phase with Active _ -> "active" | Retiring -> "retiring" | Settled -> "settled" in
        Printf.sprintf "%s: %s%s" (show_owner entry.owner) phase
          (if Finished.mem key t.finished then ", creator finished" else ""))
    in
    let finished_only = Finished.elements t.finished |> List.filter (fun key -> not (Entries.mem key t.entries)) in
    Printf.sprintf "closed through %Ld, entries [%s], finished creators without entries [%s]"
      t.closed (String.concat "; " entries) (String.concat "; " (List.map show_key finished_only))

  module Test = struct
    type nonrec t = t
    type nonrec input_event = input_event
    type nonrec output_instruction = output_instruction
    type nonrec transition = transition = { next : t; effects : output_instruction list }
    type nonrec config = config
    type nonrec init_error = init_error

    let initial = initial
    let step = step
    let show = show
    let show_input_event = show_input_event

    (* The runner may deliver stale, duplicate, or malformed inputs in any state. *)
    let precond _ _ = true

    let same_state a b =
      a.closed = b.closed && Entries.equal ( = ) a.entries b.entries && Finished.equal a.finished b.finished

    let postcond before event { next; effects } =
      let unchanged expected = effects = expected && same_state before next in
      let changes_entry owner replacement expected =
        let key = key owner in
        effects = expected && next.closed = before.closed
        && Finished.equal next.finished before.finished
        && Entries.find_opt key next.entries = Some replacement
        && Entries.equal ( = ) (Entries.remove key next.entries) (Entries.remove key before.entries)
      in
      let scope_matches requested entry = same_scope requested.scope entry.owner.scope in
      match event with
      | Reserve (owner, ((_, assets) as payload)) ->
        let refuses result = unchanged [Reservation result] in
        if owner.registration <= before.closed then refuses Retired
        else if not (valid_owner owner && valid_assets assets) then refuses Invalid
        else
          (match entry before owner with
           | Some existing when not (scope_matches owner existing) -> refuses Mismatch
           | Some { phase = Active previous; _ } -> refuses (if payload = previous then Existing else Mismatch)
           | Some { phase = Retiring | Settled; _ } -> refuses Retired
           | None when Finished.mem (key owner) before.finished -> refuses Retired
           | None when history_full before || active_capacity_full before -> refuses Full
           | None ->
             changes_entry owner { owner; phase = Active payload } [Reservation Start]
             && admitted next owner)
      | Retire owner ->
        let refuses result = unchanged [Retirement result] in
        if not (valid_owner owner) then refuses Mismatch
        else
          (match entry before owner with
           | Some existing when not (scope_matches owner existing) -> refuses Mismatch
           | Some { phase = Settled; _ } -> refuses Already_settled
           | Some existing ->
             changes_entry owner { existing with phase = Retiring } [Retirement (Release existing.owner)]
             && not (admitted next owner)
           | None when owner.registration <= before.closed -> refuses Unknown
           | None when history_full before -> refuses Full
           | None -> changes_entry owner { owner; phase = Settled } [Retirement Unknown])
      | Physical_settled owner ->
        (match entry before owner with
         | Some ({ phase = Retiring; _ } as existing) when scope_matches owner existing ->
           changes_entry owner { existing with phase = Settled } []
         | _ -> unchanged [])
      | Creator_finished { registration; consumer } ->
        let key = registration, consumer in
        if registration > 0L && (registration > before.closed || Entries.mem key before.entries)
        then
          effects = [] && next.closed = before.closed && Entries.equal ( = ) next.entries before.entries
          && Finished.mem key next.finished
          && Finished.equal (Finished.remove key next.finished) (Finished.remove key before.finished)
        else unchanged []
      | Finalize owner ->
        let key = key owner in
        let may_finalize =
          Option.fold (entry before owner) ~none:true ~some:(fun existing ->
            existing.phase = Settled && scope_matches owner existing && Finished.mem key before.finished)
        in
        if may_finalize then
          effects = [Finalized (Ok ())] && next.closed = before.closed
          && not (Entries.mem key next.entries) && not (Finished.mem key next.finished)
          && Entries.equal ( = ) next.entries (Entries.remove key before.entries)
          && Finished.equal next.finished (Finished.remove key before.finished)
        else
          (match effects with [Finalized (Error _)] -> same_state before next | _ -> false)
      | Forget_settled cutoff ->
        effects = [] && next.closed = max before.closed cutoff
        && Entries.for_all (fun key entry -> Entries.find_opt key before.entries = Some entry) next.entries
        && Entries.for_all
             (fun ((registration, _) as key) entry ->
               Entries.mem key next.entries = (registration > cutoff || entry.phase <> Settled))
             before.entries
        && Finished.subset next.finished before.finished
        && Finished.for_all
             (fun ((registration, _) as key) ->
               Finished.mem key next.finished = (registration > cutoff || Entries.mem key next.entries))
             before.finished

    let scope : Sync.graph_scope =
      { account =
          { managed_sync_origin = Uri.of_string "https://example.invalid"
          ; user_id = "demand-test"
          ; account_generation = 1
          ; presentation_generation = 1
          ; lifecycle_generation = 1L
          }
      ; graph_id = Logseq_db_types.Graph_types.Uuid.of_string "a7044921-e088-4fc1-909d-b0f10f10773c" |> Result.get_ok
      ; graph_generation = 1
      }

    let arb_input_event t =
      let open QCheck.Gen in
      let creator (owner : owner) =
        Creator_finished { registration = owner.registration; consumer = owner.consumer }
      in
      let fresh =
        let next_registration = if t.closed = Int64.max_int then t.closed else Int64.succ t.closed in
        let* registration = oneof_list [ t.closed; next_registration; Int64.max 1L (Int64.pred t.closed) ] in
        let* consumer = map (fun i -> "round-" ^ string_of_int i) (int_bound 7) in
        let owner = { registration; scope; consumer } in
        oneof_list [ Reserve (owner, (Foreground, [])); Retire owner; creator owner; Finalize owner; Forget_settled registration ]
      in
      let for_entry { owner; phase } =
        let foreign = { owner with scope = { owner.scope with graph_generation = owner.scope.graph_generation + 1 } } in
        let refocused =
          let account = owner.scope.account in
          { owner with scope = { owner.scope with account = { account with presentation_generation = account.presentation_generation + 1 } } }
        in
        let common = [ creator owner; Physical_settled foreign; Finalize foreign; Retire foreign ] in
        oneof_list
          (match phase with
           | Active payload ->
             let priority, assets = payload in
             let other_priority =
               match priority with
               | Foreground -> Logseq_sync_pure_reducer.Asset_transfer.Background
               | Background -> Foreground
             in
             Reserve (owner, payload) :: Reserve (owner, (other_priority, assets))
             :: Retire refocused :: Physical_settled owner :: Finalize owner :: common
           | Retiring ->
             Retire owner :: Physical_settled owner :: Physical_settled refocused :: Finalize owner :: common
           | Settled ->
             Reserve (owner, (Foreground, [])) :: Retire owner :: Finalize owner
             :: Forget_settled owner.registration :: common)
      in
      let gen =
        match Entries.bindings t.entries with
        | [] -> fresh
        | entries -> oneof_weighted [ 1, fresh; 3, (let* _, entry = oneof_list entries in for_entry entry) ]
      in
      QCheck.make ~print:show_input_event gen
  end
end

module Writer_fence = struct
  module Scope = struct
    type t = Sync.graph_scope

    let key (scope : t) =
      ( Uri.to_string scope.account.managed_sync_origin
      , scope.account.user_id
      , scope.account.account_generation
      , scope.graph_id
      , scope.graph_generation )

    let compare a b = Stdlib.compare (key a) (key b)
  end

  module Machine = struct
    module Scopes = Map.Make (Scope)
    module Operations = Map.Make (Int64)

    type operation = { serial : int64; scope : Scope.t }
    type fence = { scope : Scope.t; serial : int64 }
    type admission = Data | Cleanup
    type error = Fenced | Full

    type t =
      { serial : int64
      ; operations : operation Operations.t
      ; fences : fence Scopes.t
      }

    type config = unit
    type init_error = |

    type input_event =
      | Admit of admission * Scope.t
      | Finish of operation
      | Freeze of Scope.t

    type output_instruction =
      | Admission_result of (operation, error) result
      | Freeze_result of (fence, error) result

    type transition =
      { next : t
      ; effects : output_instruction list
      }

    let data_limit = 256
    let cleanup_limit = 512
    let fence_limit = 8192

    let initial () = Ok { serial = 0L; operations = Operations.empty; fences = Scopes.empty }
    let same_incarnation a b = Scope.compare a b = 0
    let operation_id (operation : operation) = operation.serial
    let fenced state scope = Scopes.mem scope state.fences

    let pending state scope =
      Operations.fold
        (fun _ (operation : operation) count ->
          if same_incarnation operation.scope scope then count + 1 else count)
        state.operations 0

    let drained state fence =
      Scopes.find_opt fence.scope state.fences = Some fence && pending state fence.scope = 0

    let step state = function
      | Admit (admission, scope) ->
        let limit = match admission with Data -> data_limit | Cleanup -> cleanup_limit in
        if admission = Data && fenced state scope then
          { next = state; effects = [ Admission_result (Error Fenced) ] }
        else if Operations.cardinal state.operations >= limit || state.serial = Int64.max_int then
          { next = state; effects = [ Admission_result (Error Full) ] }
        else
          let serial = Int64.succ state.serial in
          let operation : operation = { serial; scope } in
          let operations = Operations.add serial operation state.operations in
          { next = { state with serial; operations }; effects = [ Admission_result (Ok operation) ] }
      | Finish operation ->
        let next =
          if Operations.find_opt operation.serial state.operations = Some operation then
            { state with operations = Operations.remove operation.serial state.operations }
          else state
        in
        { next; effects = [] }
      | Freeze scope ->
        (match Scopes.find_opt scope state.fences with
         | Some fence -> { next = state; effects = [ Freeze_result (Ok fence) ] }
         | None when Scopes.cardinal state.fences >= fence_limit || state.serial = Int64.max_int ->
           { next = state; effects = [ Freeze_result (Error Full) ] }
         | None ->
           let serial = Int64.succ state.serial in
           let fence : fence = { scope; serial } in
           let fences = Scopes.add scope fence state.fences in
           { next = { state with serial; fences }; effects = [ Freeze_result (Ok fence) ] })

    let show_scope (scope : Scope.t) =
      Printf.sprintf "%s/%d (account %d, presentation %d, lifecycle %Ld)"
        (Logseq_db_types.Graph_types.Uuid.to_string scope.graph_id)
        scope.graph_generation scope.account.account_generation
        scope.account.presentation_generation scope.account.lifecycle_generation

    let show_input_event = function
      | Admit (Data, scope) -> "Admit data " ^ show_scope scope
      | Admit (Cleanup, scope) -> "Admit cleanup " ^ show_scope scope
      | Finish operation -> Printf.sprintf "Finish %Ld for %s" operation.serial (show_scope operation.scope)
      | Freeze scope -> "Freeze " ^ show_scope scope

    let show state =
      Printf.sprintf "Writer fence at %Ld (%d pending, %d frozen)" state.serial
        (Operations.cardinal state.operations) (Scopes.cardinal state.fences)
  end

  include Machine

  module Test = struct
    include Machine

    (* Any event may arrive. Rejected admissions and stale finishes are part of
       the contract, so the generator and the checker both allow them. *)
    let precond _ _ = true

    let same_operations = Operations.equal ( = )
    let same_fences = Scopes.equal ( = )

    let unchanged state next =
      next.serial = state.serial
      && same_operations next.operations state.operations
      && same_fences next.fences state.fences

    let admission_postcond state admission scope next outcome =
      let blocked = admission = Data && fenced state scope in
      let limit = match admission with Data -> data_limit | Cleanup -> cleanup_limit in
      let capacity = Operations.cardinal state.operations < limit && state.serial < Int64.max_int in
      match outcome with
      | Error Fenced -> blocked && unchanged state next
      | Error Full -> not blocked && not capacity && unchanged state next
      | Ok operation ->
        let serial = operation_id operation in
        not blocked && capacity
        && serial = Int64.succ state.serial
        && next.serial = serial
        && operation.scope = scope
        && Operations.find_opt serial next.operations = Some operation
        && same_operations (Operations.remove serial next.operations) state.operations
        && same_fences next.fences state.fences
        && pending next scope = pending state scope + 1

    let freeze_postcond state scope next outcome =
      match Scopes.find_opt scope state.fences, outcome with
      | Some previous, Ok fence ->
        fence = previous && unchanged state next
      | None, Error Full ->
        (Scopes.cardinal state.fences >= fence_limit || state.serial = Int64.max_int)
        && unchanged state next
      | None, Ok fence ->
        Scopes.cardinal state.fences < fence_limit
        && state.serial < Int64.max_int
        && fence.scope = scope
        && fence.serial = Int64.succ state.serial
        && next.serial = fence.serial
        && Scopes.find_opt scope next.fences = Some fence
        && same_fences (Scopes.remove scope next.fences) state.fences
        && same_operations next.operations state.operations
        && fenced next scope
        && drained next fence = (pending state scope = 0)
      | _ -> false

    let postcond state event { next; effects } =
      match event, effects with
      | Admit (admission, scope), [ Admission_result outcome ] ->
        admission_postcond state admission scope next outcome
      | Freeze scope, [ Freeze_result outcome ] ->
        freeze_postcond state scope next outcome
      | Finish operation, [] ->
        let serial = operation_id operation in
        if Operations.find_opt serial state.operations = Some operation then
          next.serial = state.serial
          && same_fences next.fences state.fences
          && not (Operations.mem serial next.operations)
          && same_operations (Operations.add serial operation next.operations) state.operations
          && pending next operation.scope = pending state operation.scope - 1
          && (match Scopes.find_opt operation.scope next.fences with
              | None -> true
              | Some fence -> drained next fence = (pending state operation.scope = 1))
        else unchanged state next
      | _ -> false

    let example_scope : Scope.t =
      { account =
          { managed_sync_origin = Uri.of_string "https://sync.example"
          ; user_id = "writer-fence-test"
          ; account_generation = 1
          ; presentation_generation = 0
          ; lifecycle_generation = 0L
          }
      ; graph_id =
          Result.get_ok
            (Logseq_db_types.Graph_types.Uuid.of_string "00000000-0000-4000-8000-000000000001")
      ; graph_generation = 1
      }

    let refocus (scope : Scope.t) =
      { scope with
        account =
          { scope.account with
            presentation_generation = scope.account.presentation_generation lxor 1
          ; lifecycle_generation = Int64.logxor scope.account.lifecycle_generation 1L
          }
      }

    let arb_input_event state =
      let open QCheck.Gen in
      let operations = List.of_seq (Operations.to_seq state.operations) |> List.map snd in
      let fresh_scope =
        map (fun generation -> { example_scope with graph_generation = generation }) (1 -- 4)
      in
      let known_scopes =
        List.map (fun (operation : operation) -> operation.scope) operations
        @ List.of_seq (Scopes.to_seq state.fences |> Seq.take 128 |> Seq.map fst)
      in
      let scope =
        match known_scopes with
        | [] -> fresh_scope
        | _ ->
          let known = oneof_list known_scopes in
          oneof_weighted [ 2, fresh_scope; 3, known; 2, map refocus known ]
      in
      let inputs =
        [ 3, map (fun scope -> Admit (Data, scope)) scope
        ; 3, map (fun scope -> Admit (Cleanup, scope)) scope
        ; 2, map (fun scope -> Freeze scope) scope
        ]
      in
      let inputs =
        match operations with
        | [] -> inputs
        | _ -> (4, map (fun operation -> Finish operation) (oneof_list operations)) :: inputs
      in
      QCheck.make ~print:show_input_event (oneof_weighted inputs)
  end
end

module Registration_retirement = struct
  module Machine = struct
    module Registrations = Map.Make (Int64)
    module Scopes = Set.Make (Writer_fence.Scope)

    type entry = Unowned | Owned of Sync.account_scope | Retiring of Sync.account_scope option
    type t = { released_through : int64; entries : entry Registrations.t }
    type config = unit
    type init_error = |
    type bind_error = Invalid_registration | Already_released | Full

    type release_request =
      { registration : int64
      ; active_account : Sync.account_scope option
      ; active_scopes : Sync.graph_scope Rrbvec.t
      ; physical_scopes : Sync.graph_scope Rrbvec.t
      }

    type input_event =
      | Bind of int64 * Sync.account_scope option
      | Observe of int64 option * Sync.account_scope option
      | Begin_release of release_request
      | Release_acknowledged of int64

    type plan =
      { owner : Sync.account_scope option
      ; scopes : Sync.graph_scope Rrbvec.t
      ; join_account : bool
      ; blocked : bool
      }

    type output_instruction =
      | Binding_result of (unit, bind_error) result
      | Retirement_planned of plan

    type transition = { next : t; effects : output_instruction list }

    let initial () = Ok { released_through = 0L; entries = Registrations.empty }
    let capacity = 8192

    let bind_error_message = function
      | Invalid_registration -> "Invalid coordination registration."
      | Already_released -> "Coordination retirement registration already released."
      | Full -> "Coordination retirement ownership is full."

    let set_entry state registration entry =
      { state with entries = Registrations.add registration entry state.entries }

    let owner_of_entry = function
      | Unowned -> None
      | Owned owner -> Some owner
      | Retiring owner -> owner

    let same_namespace (a : Sync.account_scope) (b : Sync.account_scope) =
      Uri.equal a.managed_sync_origin b.managed_sync_origin && a.user_id = b.user_id

    let plan_release owner { active_account; active_scopes; physical_scopes; _ } =
      let conflict, join_account =
        match owner, active_account with
        | None, _ -> false, false
        | Some owner, Some active when same_namespace owner active ->
          let generation_changed =
            owner.account_generation <> active.account_generation
            || owner.lifecycle_generation <> active.lifecycle_generation
          in
          generation_changed, generation_changed
        | Some _, _ -> false, true
      in
      let scopes =
        match owner with
        | Some owner when not conflict ->
          let active = Rrbvec.fold_left (fun set scope -> Scopes.add scope set) Scopes.empty active_scopes in
          Rrbvec.fold_left
            (fun set (scope : Sync.graph_scope) ->
              if same_namespace owner scope.account
                 && owner.account_generation = scope.account.account_generation
                 && not (Scopes.mem scope active)
              then Scopes.add scope set
              else set)
            Scopes.empty physical_scopes
          |> Scopes.to_seq |> Rrbvec.of_seq
        | _ -> Rrbvec.empty
      in
      { owner; scopes; join_account; blocked = conflict }

    let step state = function
      | Bind (registration, account) ->
        let next, result =
          if registration <= 0L then state, Error Invalid_registration
          else if Registrations.mem registration state.entries then state, Ok ()
          else if registration <= state.released_through then state, Error Already_released
          else if Registrations.cardinal state.entries >= capacity then state, Error Full
          else
            let entry = match account with None -> Unowned | Some owner -> Owned owner in
            set_entry state registration entry, Ok ()
        in
        { next; effects = [ Binding_result result ] }
      | Observe (registration, account) ->
        let next =
          match registration, account with
          | Some registration, Some owner
            when Registrations.find_opt registration state.entries = Some Unowned ->
            set_entry state registration (Owned owner)
          | _ -> state
        in
        { next; effects = [] }
      | Begin_release request ->
        let entry = Registrations.find_opt request.registration state.entries in
        let owner = Option.bind entry owner_of_entry in
        let next =
          match entry with
          | Some (Unowned | Owned _) -> set_entry state request.registration (Retiring owner)
          | None | Some (Retiring _) -> state
        in
        { next; effects = [ Retirement_planned (plan_release owner request) ] }
      | Release_acknowledged registration ->
        let next =
          { released_through = max state.released_through registration
          ; entries = Registrations.remove registration state.entries
          }
        in
        { next; effects = [] }

    let show state =
      Printf.sprintf "released_through=%Ld entries=%d" state.released_through
        (Registrations.cardinal state.entries)

    let show_input_event = function
      | Bind (registration, account) ->
        Printf.sprintf "Bind(%Ld, owner=%b)" registration (Option.is_some account)
      | Observe (registration, account) ->
        let registration = Option.fold ~none:"none" ~some:Int64.to_string registration in
        Printf.sprintf "Observe(%s, owner=%b)" registration (Option.is_some account)
      | Begin_release { registration; active_account; active_scopes; physical_scopes } ->
        Printf.sprintf "Begin_release(%Ld, account=%b, active=%d, physical=%d)"
          registration (Option.is_some active_account) (Rrbvec.length active_scopes)
          (Rrbvec.length physical_scopes)
      | Release_acknowledged registration -> Printf.sprintf "Release_acknowledged(%Ld)" registration
  end

  include Machine

  module Test = struct
    include Machine

    (* Stale and duplicate inputs are part of the contract and have defined outcomes. *)
    let precond _ _ = true

    let namespace_key (account : Sync.account_scope) =
      Uri.to_string account.managed_sync_origin, account.user_id

    let account_key (account : Sync.account_scope) =
      namespace_key account, account.account_generation

    let graph_key (scope : Sync.graph_scope) =
      account_key scope.account, scope.graph_id, scope.graph_generation

    let check_plan (owner : Sync.account_scope option) request plan =
      let same_namespace, current_owner =
        match owner, request.active_account with
        | Some expected, Some active ->
          let same_namespace = Uri.equal expected.managed_sync_origin active.managed_sync_origin
            && expected.user_id = active.user_id in
          ( same_namespace
          , same_namespace && expected.account_generation = active.account_generation
            && expected.lifecycle_generation = active.lifecycle_generation )
        | _ -> false, false
      in
      let blocked = same_namespace && not current_owner in
      let active_keys = Rrbvec.to_list request.active_scopes |> List.map graph_key in
      let expected_scopes =
        match owner with
        | Some owner when not blocked ->
          Rrbvec.to_list request.physical_scopes
          |> List.fold_left
            (fun found (scope : Sync.graph_scope) ->
              let key = graph_key scope in
              if Uri.equal owner.managed_sync_origin scope.account.managed_sync_origin
                 && owner.user_id = scope.account.user_id
                 && owner.account_generation = scope.account.account_generation
                 && not (List.mem key active_keys)
                 && not (List.mem_assoc key found)
              then (key, scope) :: found
              else found)
            []
          |> List.sort (fun (left, _) (right, _) -> Stdlib.compare left right)
          |> List.map snd
        | _ -> []
      in
      plan.owner = owner
      && plan.blocked = blocked
      && plan.join_account = (Option.is_some owner && not current_owner)
      && Rrbvec.to_list plan.scopes = expected_scopes

    let postcond state event { next; effects } =
      let check_entry registration ~watermark ~entry =
        next.released_through = watermark
        && Registrations.find_opt registration next.entries = entry
        && Registrations.equal ( = )
             (Registrations.remove registration state.entries)
             (Registrations.remove registration next.entries)
      in
      let check_unchanged instructions =
        next.released_through = state.released_through
        && Registrations.equal ( = ) next.entries state.entries
        && effects = instructions
      in
      match event with
      | Bind (registration, account) ->
        (match Registrations.find_opt registration state.entries with
         | _ when registration <= 0L -> check_unchanged [ Binding_result (Error Invalid_registration) ]
         | Some _ -> check_unchanged [ Binding_result (Ok ()) ]
         | None when registration <= state.released_through ->
           check_unchanged [ Binding_result (Error Already_released) ]
         | None when Registrations.cardinal state.entries >= capacity ->
           check_unchanged [ Binding_result (Error Full) ]
         | None ->
           let entry = Some (Option.fold ~none:Unowned ~some:(fun owner -> Owned owner) account) in
           effects = [ Binding_result (Ok ()) ]
           && check_entry registration ~watermark:state.released_through ~entry)
      | Observe (Some registration, Some owner)
        when Registrations.find_opt registration state.entries = Some Unowned ->
        effects = []
        && check_entry registration ~watermark:state.released_through ~entry:(Some (Owned owner))
      | Observe _ -> check_unchanged []
      | Begin_release request ->
        let entry = Registrations.find_opt request.registration state.entries in
        let owner =
          match entry with
          | Some (Owned owner | Retiring (Some owner)) -> Some owner
          | Some (Unowned | Retiring None) | None -> None
        in
        let retired = Option.map (fun _ -> Retiring owner) entry in
        (match effects with
         | [ Retirement_planned plan ] ->
           check_entry request.registration ~watermark:state.released_through ~entry:retired
           && check_plan owner request plan
         | _ -> false)
      | Release_acknowledged registration ->
        effects = []
        && check_entry registration ~watermark:(max registration state.released_through) ~entry:None

    let account =
      { Sync.managed_sync_origin = Uri.of_string "https://sync.example.com"
      ; user_id = "owner"
      ; account_generation = 1
      ; presentation_generation = 1
      ; lifecycle_generation = 1L
      }

    let graph_id =
      Logseq_db_types.Graph_types.Uuid.of_string "00000000-0000-4000-8000-000000000001"
      |> Result.get_ok

    let different_generation generation = if generation = max_int then 0 else generation + 1

    let release_inputs registration entry =
      let owner = Option.value ~default:account (Option.bind entry owner_of_entry) in
      let foreign = { owner with user_id = owner.user_id ^ "-foreign" } in
      let reopened = { owner with account_generation = different_generation owner.account_generation } in
      let restarted = { owner with lifecycle_generation = Int64.logxor owner.lifecycle_generation 1L } in
      let presented =
        { owner with presentation_generation = different_generation owner.presentation_generation }
      in
      let scope = { Sync.account = owner; graph_id; graph_generation = 1 } in
      let same_scope = { scope with account = presented } in
      let replacement = { scope with graph_generation = 2 } in
      let physical_scopes =
        Rrbvec.of_list [ replacement; scope; same_scope; { scope with account = foreign };
                         { scope with account = reopened } ]
      in
      List.map
        (fun (active_account, active_scopes) ->
          Begin_release { registration; active_account; active_scopes; physical_scopes })
        [ None, Rrbvec.empty
        ; Some presented, Rrbvec.singleton { replacement with account = presented }
        ; Some foreign, Rrbvec.empty
        ; Some reopened, Rrbvec.singleton replacement
        ; Some restarted, Rrbvec.empty
        ]

    let arb_input_event state =
      let foreign = { account with user_id = "other" } in
      let highest = match Registrations.max_binding_opt state.entries with
        | Some (registration, _) -> max registration state.released_through
        | None -> state.released_through
      in
      let targets = List.map (fun (registration, entry) -> registration, Some entry)
        (Registrations.bindings state.entries) in
      let targets =
        if highest < Int64.max_int then (Int64.succ highest, None) :: targets
        else if targets = [] then [ (highest, None) ]
        else targets
      in
      let generate =
        let open QCheck.Gen in
        let* registration, entry = oneof_list targets in
        let common =
          [ Bind (registration, Some foreign)
          ; Observe (Some registration, Some foreign)
          ; Observe (Some registration, None)
          ; Observe (None, Some account)
          ; Bind (0L, Some account)
          ; Bind (state.released_through, Some foreign)
          ; Release_acknowledged state.released_through
          ]
        in
        let phase_events =
          match entry with
          | None -> [ Bind (registration, None); Bind (registration, Some account) ]
          | Some Unowned -> [ Observe (Some registration, Some account) ]
          | Some (Retiring _) -> [ Release_acknowledged registration ]
          | Some (Owned _) -> []
        in
        oneof_weighted
          [ 3, oneof_list (phase_events @ common)
          ; 2, oneof_list (release_inputs registration entry)
          ]
      in
      QCheck.make ~print:show_input_event generate
  end
end

module Host_handoff = struct
  module Machine = struct
    module S=Logseq_sync_pure_reducer.Core
    module G=Logseq_db_types.Graph_types
    module Ids=Set.Make(G.Uuid)
    module Receipts=Map.Make(G.Uuid)
    module Scopes=Set.Make(Writer_fence.Scope)
    type mode=Normal|Force
    type change=Close_graph of G.Uuid.t|Remove_graph of G.Uuid.t * mode|Replace_account|Stop_connection
    type facts={authenticated:bool;version:int64;registration:int64 option;account:S.account_scope option;scopes:S.graph_scope Rrbvec.t;catalog:G.Uuid.t Rrbvec.t}
    type request={version:int64;id:G.Uuid.t;registration:int64;owner:S.account_scope;change:change;
      expected:S.graph_scope Rrbvec.t;captured:S.graph_scope Rrbvec.t}
    type attempt={lifetime:G.Uuid.t;serial:int64;id:G.Uuid.t}
    type receipt={attempt:attempt;request:request;copy_generation:Logseq_overlay_db.Types.mirror_generation option}
    type error=Busy|Retired|Mismatch|Owner_changed|Scopes_changed|Baseline_changed|Full|Missing_copy_witness|Not_settled
    type phase=Preparing|Safe of receipt|Consumed of receipt|Failed of error
    type entry={attempt:attempt;request:request;keys:Scopes.t;phase:phase;settlement_pending:bool}
    type t={lifetime:G.Uuid.t;next:int64;active:entry option;retired:Ids.t;consumed_receipts:receipt Receipts.t;retained_cost:int}
    type admission=Start of attempt|Existing of phase|Refused of error
    type config = G.Uuid.t
    type init_error = |

    type input_event =
      | Facts_observed of facts
      | Prepare_requested of facts * request
      | Preparation_finished of facts * attempt * Logseq_overlay_db.Types.mirror_generation option
      | Preparation_failed of facts * attempt
      | Consume_requested of facts * receipt
      | Action_completed of receipt
      | Registration_released of int64

    type output_instruction =
      | Admission of admission
      | Settlement of (receipt, error) result
      | Consumption of (change, error) result
      | Complete_account_handoff of receipt
      | Release_fence of G.Uuid.t

    type transition = { next : t; effects : output_instruction list }

    let initial lifetime =
      Ok {lifetime;next=0L;active=None;retired=Ids.empty;consumed_receipts=Receipts.empty;retained_cost=0}

    let receipt_request (receipt:receipt)=receipt.request
    let receipt_copy_generation (receipt:receipt)=receipt.copy_generation
    let same_attempt (a:attempt)(b:attempt)=a.lifetime=b.lifetime && a.serial=b.serial && a.id=b.id
    let same_logical (a:S.account_scope)(b:S.account_scope)=
      Uri.equal a.managed_sync_origin b.managed_sync_origin && a.user_id=b.user_id
    let same_owner a b=same_logical a b && a.S.account_generation=b.S.account_generation
      && a.lifecycle_generation=b.lifecycle_generation
    let affects change (scope:S.graph_scope)=match change with
      |Close_graph id|Remove_graph(id,_)->scope.graph_id=id
      |Replace_account|Stop_connection->true
    let capture ~owner ~change scopes=Rrbvec.filter(fun (scope:S.graph_scope)->
      affects change scope && (change=Stop_connection || same_logical owner scope.account))scopes
    let all predicate values=Rrbvec.fold_left(fun ok value->ok && predicate value)true values
    let any predicate values=Rrbvec.fold_left(fun yes value->yes || predicate value)false values
    let keys values=Rrbvec.fold_left(fun keys scope->Scopes.add scope keys)Scopes.empty values
    let frame_error (facts:facts)(entry:entry)=
      if facts.registration<>Some entry.request.registration
        || not(Option.exists(same_owner entry.request.owner)facts.account)
      then Some Owner_changed
      else if (match entry.request.change with Remove_graph(id,_)->not facts.authenticated || not(any((=)id)facts.catalog)|_->false)
      then Some Owner_changed
      else if not(all(fun scope->not(affects entry.request.change scope) || Scopes.mem scope entry.keys)facts.scopes)
      then Some Scopes_changed else None
    let observe state facts=match state.active with
      |Some({phase=(Preparing|Safe _);_}as entry)->
        (match frame_error facts entry with None->state
         |Some error->{state with active=Some{entry with phase=Failed error}})
      |_->state
    let equivalent (a:request)(b:request)=a.id=b.id && a.version=b.version && a.registration=b.registration
      && same_owner a.owner b.owner && a.change=b.change && Scopes.equal(keys a.expected)(keys b.expected)
    let prepare state (facts:facts) (request:request)=
      let state=observe state facts in
      if Ids.mem request.id state.retired then state,Refused Retired else
      match state.active with
      |Some entry when entry.request.id=request.id->
        state,(if equivalent entry.request request then Existing entry.phase else Refused Mismatch)
      |Some{settlement_pending=true;_}|Some{phase=(Preparing|Safe _|Consumed _);_}->state,Refused Busy
      |Some entry when entry.request.change<>request.change || not(same_owner entry.request.owner request.owner)->state,Refused Busy
      |previous->
        if state.next=Int64.max_int || Ids.cardinal state.retired + (if previous=None then 1 else 2)>8192
          || Rrbvec.length request.captured>8192 || Rrbvec.length request.expected>8192
          || state.retained_cost + 1 + Rrbvec.length request.expected + Rrbvec.length request.captured > 32768
        then state,Refused Full else
        if request.version<>facts.version then state,Refused Baseline_changed else
        let catalog_allows=match request.change with
          |Remove_graph(id,_)->facts.authenticated && any((=)id)facts.catalog
          |Close_graph id->any((=)id)facts.catalog || any(fun (scope:S.graph_scope)->scope.graph_id=id)request.captured
          |Replace_account|Stop_connection->true in
        let owned_scope(scope:S.graph_scope)=affects request.change scope
          && (request.change=Stop_connection || same_logical scope.account request.owner) in
        if request.registration<=0L || facts.registration<>Some request.registration
          || not(Option.exists(same_owner request.owner)facts.account) || not catalog_allows
          || not(all owned_scope request.expected) || not(all owned_scope request.captured)
        then state,Refused Owner_changed else
        let expected=keys request.expected and captured=keys request.captured in
        if not(all(fun scope->not(affects request.change scope)
          || (Scopes.mem scope expected && Scopes.mem scope captured))facts.scopes)
        then state,Refused Scopes_changed else
        let serial=Int64.succ state.next in
        let attempt={lifetime=state.lifetime;serial;id=request.id} in
        let retired=Option.fold ~none:state.retired ~some:(fun entry->Ids.add entry.request.id state.retired)previous in
        let entry={attempt;request;keys=captured;phase=Preparing;settlement_pending=true} in
        {state with next=serial;retired;active=Some entry},Start attempt
    let released_registration state registration=match state.active with
      |Some entry when entry.request.registration=registration && not entry.settlement_pending->
        (match entry.phase,entry.request.change with Consumed _,(Stop_connection|Replace_account)->state,None|_->
          {state with active=None;retired=Ids.add entry.request.id state.retired},Some entry.request.id)
      |_->state,None
    let phase state id=Option.bind state.active(fun entry->if entry.request.id=id then Some entry.phase else None)
    let settled state attempt copy_generation =
      match state.active with
      | Some entry when same_attempt entry.attempt attempt ->
        let phase =
          match entry.phase with
          | Preparing ->
            (match entry.request.change, copy_generation with
             | Remove_graph _, None -> Failed Missing_copy_witness
             | (Close_graph _ | Replace_account | Stop_connection), Some _ -> Failed Mismatch
             | _ -> Safe {attempt; request=entry.request; copy_generation})
          | phase -> phase
        in
        let effects =
          match phase with
          | Safe receipt -> [Settlement (Ok receipt)]
          | Failed error -> [Settlement (Error error)]
          | Preparing | Consumed _ -> []
        in
        { next = {state with active=Some {entry with phase; settlement_pending=false}}; effects }
      | _ -> { next = state; effects = [] }

    let current state=Option.map(fun entry->entry.request,entry.phase)state.active
    let failed state attempt=match state.active with
      |Some{phase=Consumed _;_}->state
      |Some entry when same_attempt entry.attempt attempt->{state with active=Some{entry with phase=Failed Not_settled;settlement_pending=false}}
      |_->state
    let consumed state (receipt:receipt)=
      if receipt.attempt.lifetime<>state.lifetime then Error Mismatch else
      match Receipts.find_opt receipt.request.id state.consumed_receipts with
      |Some actual when actual=receipt->Ok true
      |Some _->Error Mismatch
      |None->
      match receipt.request.change,state.active with
      |(Replace_account|Stop_connection),Some{phase=Consumed actual;_} when actual=receipt->Ok true
      |(Replace_account|Stop_connection),Some{phase=Safe actual;_} when actual=receipt->Ok false
      |(Replace_account|Stop_connection),Some{phase=Failed _;attempt;request;_}
         when same_attempt attempt receipt.attempt && request=receipt.request && receipt.copy_generation=None->Ok false
      |_->Error Not_settled
    let consume state (facts:facts) (receipt:receipt)=
      let state=observe state facts in
      if receipt.attempt.lifetime<>state.lifetime then state,Error Mismatch else
      match state.active with
      |Some({phase=Safe actual;_}as entry) when actual=receipt->
        let consumed_receipts,retained_cost=match receipt.request.change with
          |Replace_account|Stop_connection->Receipts.add receipt.request.id receipt state.consumed_receipts,
            state.retained_cost+1+Rrbvec.length receipt.request.expected+Rrbvec.length receipt.request.captured
          |Close_graph _|Remove_graph _->state.consumed_receipts,state.retained_cost in
        {state with active=Some{entry with phase=Consumed actual};consumed_receipts;retained_cost},Ok receipt.request.change
      |Some{phase=Failed error;_}->state,Error error
      |_->state,Error(if Ids.mem receipt.request.id state.retired then Retired else Not_settled)

    let step state = function
      | Facts_observed facts ->
        let next = observe state facts in
        let effects =
          match next.active with
          | Some {request; phase=Consumed receipt; _} when request.change=Replace_account
              && not (Option.exists (same_owner request.owner) facts.account) ->
            [Complete_account_handoff receipt]
          | _ -> []
        in
        {next; effects}
      | Prepare_requested (facts, request) ->
        let next, admission = prepare state facts request in
        {next; effects=[Admission admission]}
      | Preparation_finished (facts, attempt, copy_generation) ->
        settled (observe state facts) attempt copy_generation
      | Preparation_failed (facts, attempt) ->
        {next=failed (observe state facts) attempt; effects=[]}
      | Consume_requested (facts, receipt) ->
        let next, result = consume state facts receipt in
        {next; effects=[Consumption result]}
      | Action_completed receipt ->
        (match state.active with
         | Some {phase=Consumed actual; _} when actual=receipt ->
           let id = receipt.request.id in
           {next={state with active=None; retired=Ids.add id state.retired}; effects=[Release_fence id]}
         | _ -> {next=state; effects=[]})
      | Registration_released registration ->
        let next, retired = released_registration state registration in
        {next; effects=Option.to_list (Option.map (fun id -> Release_fence id) retired)}

    let show_input_event = function
      | Facts_observed _ -> "facts observed"
      | Prepare_requested _ -> "prepare requested"
      | Preparation_finished (_, _, None) -> "preparation finished without copy witness"
      | Preparation_finished (_, _, Some _) -> "preparation finished with copy witness"
      | Preparation_failed _ -> "preparation failed"
      | Consume_requested _ -> "consume requested"
      | Action_completed _ -> "action completed"
      | Registration_released _ -> "registration released"

    let show state =
      let phase = match state.active with
        | None -> "idle"
        | Some {phase=Preparing; _} -> "preparing"
        | Some {phase=Safe _; _} -> "safe"
        | Some {phase=Consumed _; _} -> "consumed"
        | Some {phase=Failed _; settlement_pending=true; _} -> "failed, awaiting settlement"
        | Some {phase=Failed _; settlement_pending=false; _} -> "failed, settled"
      in
      Printf.sprintf "host handoff %s (retired: %d)" phase (Ids.cardinal state.retired)
  end

  include Machine

  module Test = struct
    include Machine

    let precond state = function
      | Prepare_requested (_, request) -> request.registration > 0L
      | Preparation_finished (_, attempt, _) | Preparation_failed (_, attempt) ->
        attempt.serial > 0L
      | Action_completed receipt ->
        (match current state with
         | Some (_, Consumed actual) when actual=receipt -> true
         | _ -> receipt.attempt.lifetime=state.lifetime && Ids.mem receipt.request.id state.retired)
      | Registration_released registration -> registration > 0L
      | Facts_observed _ | Consume_requested _ -> true

    let same_round before after =
      before.attempt=after.attempt && before.request=after.request

    let only_invalidates before after =
      match before, after with
      | None, None -> true
      | Some old, Some now ->
        same_round old now && old.settlement_pending=now.settlement_pending
        && (old.phase=now.phase
            || match old.phase, now.phase with
               | (Preparing | Safe _), Failed (Owner_changed | Scopes_changed) -> true
               | _ -> false)
      | _ -> false

    let released state next effects =
      match state.active with
      | Some entry when next.active=None ->
        Ids.mem entry.request.id next.retired && effects=[Release_fence entry.request.id]
      | _ -> false

    let owns_frame (facts : facts) (request : request) =
      facts.registration=Some request.registration
      && Option.exists (same_owner request.owner) facts.account
      && (match request.change with
          | Remove_graph (id, _) -> facts.authenticated && any (G.Uuid.equal id) facts.catalog
          | _ -> true)
      && all (fun (scope : S.graph_scope) ->
        let in_target = match request.change with
          | Close_graph id | Remove_graph (id, _) -> id=scope.graph_id
          | Replace_account | Stop_connection -> true
        in
        not in_target || any (Writer_fence.same_incarnation scope) request.captured)
        facts.scopes

    let postcond state event {next; effects} =
      let preserves_receipts =
        Receipts.for_all
          (fun id receipt -> Receipts.find_opt id next.consumed_receipts=Some receipt)
          state.consumed_receipts
      in
      next.lifetime=state.lifetime && preserves_receipts && Ids.subset state.retired next.retired
      && (match event, current next with
          | (Facts_observed facts | Prepare_requested (facts, _) | Preparation_finished (facts, _, _)
            | Preparation_failed (facts, _) | Consume_requested (facts, _)),
            Some (request, (Preparing | Safe _)) -> owns_frame facts request
          | _ -> true)
      && (match event, effects with
          | Prepare_requested (facts, request), [Admission (Start attempt)] ->
            next.next=Int64.succ state.next && attempt.serial=next.next
            && attempt.lifetime=state.lifetime && attempt.id=request.id
            && not (Ids.mem request.id state.retired)
            && facts.registration=Some request.registration && facts.version=request.version
            && Option.exists (same_owner request.owner) facts.account
            && (match state.active with
                | None -> true
                | Some old ->
                  not old.settlement_pending
                  && old.request.id <> request.id
                  && old.request.change = request.change
                  && same_owner old.request.owner request.owner
                  && (match old.phase with
                      | Failed _ -> true
                      | Safe _ -> not (owns_frame facts old.request)
                      | Preparing | Consumed _ -> false)
                  && Ids.mem old.request.id next.retired)
            && (match next.active with
                | Some entry -> entry.request=request && entry.attempt=attempt
                  && entry.phase=Preparing && entry.settlement_pending
                | None -> false)
          | _, _ -> next.next=state.next)
      && match event, effects with
      | Prepare_requested _, [Admission (Start _)] -> true
      | Prepare_requested (_, request), [Admission (Existing existing_phase)] ->
        only_invalidates state.active next.active && phase next request.id=Some existing_phase
      | Prepare_requested _, [Admission (Refused _)] -> only_invalidates state.active next.active
      | Facts_observed facts, _ ->
        only_invalidates state.active next.active
        && (match current state with
            | Some (request, Consumed receipt) when request.change=Replace_account
                && not (Option.exists (same_owner request.owner) facts.account) ->
              effects=[Complete_account_handoff receipt]
            | _ -> effects=[])
      | Preparation_finished (_, attempt, witness), _ ->
        (match state.active, next.active with
         | Some old, Some now when same_attempt old.attempt attempt ->
           same_round old now && not now.settlement_pending
           && (match old.phase, now.phase with
               | Preparing, Safe receipt ->
                 receipt.attempt=attempt && receipt.request=old.request
                 && receipt.copy_generation=witness
                 && Option.is_some witness=(match old.request.change with Remove_graph _ -> true | _ -> false)
                 && effects=[Settlement (Ok receipt)]
               | Safe original, Safe receipt ->
                 original=receipt && effects=[Settlement (Ok receipt)]
               | Failed prior, Failed error -> prior=error && effects=[Settlement (Error error)]
               | (Preparing | Safe _), Failed error -> effects=[Settlement (Error error)]
               | Consumed original, Consumed receipt -> original=receipt && effects=[]
               | _ -> false)
         | _ -> effects=[] && only_invalidates state.active next.active)
      | Preparation_failed (_, attempt), [] ->
        (match state.active, next.active with
         | Some old, Some now when same_attempt old.attempt attempt ->
           same_round old now && not now.settlement_pending
           && (match old.phase with Consumed _ -> now.phase=old.phase | _ -> now.phase=Failed Not_settled)
         | _ -> only_invalidates state.active next.active)
      | Consume_requested (facts, receipt), [Consumption (Ok change)] ->
        current state=Some (receipt.request, Safe receipt)
        && current next=Some (receipt.request, Consumed receipt)
        && owns_frame facts receipt.request
        && change=receipt.request.change
        && (match change with
            | Replace_account | Stop_connection -> consumed state receipt=Ok false && consumed next receipt=Ok true
            | Close_graph _ | Remove_graph _ -> true)
      | Consume_requested (_, _), [Consumption (Error _)] -> only_invalidates state.active next.active
      | Action_completed receipt, _ ->
        (match current state with
         | Some (_, Consumed actual) when actual=receipt -> released state next effects
         | _ -> next=state && effects=[])
      | Registration_released registration, _ ->
        (match state.active with
         | Some entry when entry.request.registration=registration && not entry.settlement_pending ->
           (match entry.phase, entry.request.change with
            | Consumed _, (Stop_connection | Replace_account) -> next=state && effects=[]
            | _ -> released state next effects)
         | _ -> next=state && effects=[])
      | _ -> false

    let uuid value = G.Uuid.of_string value |> Result.get_ok

    let fixture_request =
      let graph_id = uuid "8e73d8c0-3093-401b-801f-848725c0adc3" in
      let owner : S.account_scope =
        { managed_sync_origin=Uri.of_string "https://handoff.example.invalid"
        ; user_id="host-handoff-fixture"
        ; account_generation=1
        ; presentation_generation=1
        ; lifecycle_generation=1L
        }
      in
      let scope : S.graph_scope = { account=owner; graph_id; graph_generation=1 } in
      let scopes = Rrbvec.singleton scope in
      { version=1L; id=graph_id; registration=1L; owner; change=Close_graph graph_id;
        expected=scopes; captured=scopes }

    let witness =
      Logseq_overlay_db.Types.Mirror_generation.of_string "mirror-generation:v1:host-handoff-fixture"
      |> Result.get_ok

    let arb_input_event state =
      let request = match state.active with None -> fixture_request | Some entry -> entry.request in
      let graph_id = match request.change with
        | Close_graph id | Remove_graph (id, _) -> id
        | Replace_account | Stop_connection -> fixture_request.id
      in
      let facts : facts =
        {authenticated=true; version=request.version; registration=Some request.registration;
         account=Some request.owner; scopes=request.captured; catalog=Rrbvec.singleton graph_id}
      in
      let stale_owner = {facts with account=None; registration=None} in
      let reopened =
        {facts with scopes=Rrbvec.map (fun (scope : S.graph_scope) ->
           {scope with graph_generation=scope.graph_generation+1}) facts.scopes}
      in
      let serial = Printf.sprintf "%016Lx" (Int64.succ state.next) in
      let id = uuid (Printf.sprintf "8e73d8c0-3093-%s-801f-%s" (String.sub serial 0 4) (String.sub serial 4 12)) in
      let fresh = {request with id} in
      let events =
        match state.active with
        | None ->
          [Prepare_requested (facts, fresh);
           Prepare_requested (facts, {fresh with change=Remove_graph (graph_id, Force)});
           Prepare_requested (facts, {fresh with change=Replace_account});
           Prepare_requested (facts, {fresh with change=Stop_connection})]
        | Some entry ->
          let attempt = entry.attempt in
          let stale_attempt = {attempt with serial=Int64.succ attempt.serial} in
          let base =
            [Prepare_requested (facts, request); Prepare_requested (facts, fresh);
             Prepare_requested (facts, {request with version=Int64.succ request.version});
             Facts_observed stale_owner; Facts_observed reopened;
             Preparation_finished (facts, attempt, None);
             Preparation_finished (facts, attempt, Some witness);
             Preparation_finished (stale_owner, attempt, None);
             Preparation_finished (facts, stale_attempt, None);
             Preparation_failed (facts, attempt); Registration_released request.registration]
          in
          (match entry.phase with
           | Preparing | Failed _ -> base
           | Safe receipt -> Consume_requested (facts, receipt) :: Consume_requested (reopened, receipt) :: base
           | Consumed receipt -> Action_completed receipt :: Consume_requested (facts, receipt) :: base)
      in
      let retained =
        match Receipts.min_binding_opt state.consumed_receipts with
        | None -> events
        | Some (_, receipt) -> Consume_requested (facts, receipt) :: events
      in
      QCheck.oneof_list ~print:show_input_event (List.filter (precond state) (Facts_observed facts :: retained))
  end
end

let host_fence_blocks state id=Logseq_sync_pure_reducer.Core.host_fence_blocks state.sync_core id
let host_fence_active state=Logseq_sync_pure_reducer.Core.host_fence_active state.sync_core
