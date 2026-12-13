module Read = Worker_pure_read
module Db = Logseq_db_worker
module Pure = Logseq_db_worker_pure_reducer.Core
module Worker_runner = Logseq_db_worker_effect_runner.Effect_runner
module Sync = Logseq_sync_pure_reducer.Core
module Unlock = Sync
module Sync_runner = Logseq_sync_effect_runner.Effect_runner
module Overlay = Logseq_overlay_db.Database
module ID = Journal_worker_ids
module Authorized_graphs = Set.Make (String)

let await_cognito_token get_token =
  Eio.Fiber.check ();
  let result, completed = Eio.Promise.create ~label:"Cognito token" () in
  (* A cancelled lease can release its wait while the process-wide owner
     completes the flight for other callers. *)
  ignore (Thread.create (fun () ->
    let outcome = try Ok (get_token ()) with exn -> Error exn in
    Eio.Promise.resolve completed outcome) () : Thread.t);
  Eio.Promise.await_exn result
;;

let unlock_log_count = Atomic.make 0

let unlock_queue_log context =
  if Sys.getenv_opt "JOURNAL_UNLOCK_DIAGNOSTICS" = Some "1"
  then (
    let count = Atomic.fetch_and_add unlock_log_count 1 in
    try
      if count < 256 then Printf.eprintf
        "[journal-unlock] source=queue request_id=%Ld phase=post-password\n%!"
        (ID.Worker.Request_id.to_int64 (Journal_worker.Request_context.request_id context))
      else if count = 256 then Printf.eprintf "[journal-unlock] source=queue limit=reached\n%!"
    with _ -> ())
;;

type graph_id = Logseq_db_types.Graph_types.Uuid.t
type graph = Logseq_db_types.Managed_graph.t

type sync_phase =
  | Offline
  | Connecting
  | Pulling
  | Submitting
  | Current
  | Paused
  | Failed

type startup_failure_stage =
  | During_authentication
  | During_catalog
  | During_local_restore
  | During_bootstrap
  | During_e2ee

type local_unavailability = Logseq_sync_pure_reducer.Core.local_unavailability =
  | No_local_account
  | Local_catalog_unavailable
  | Local_mirror_unavailable
  | Local_key_unavailable
  | Local_restore_failed

type local_access = Logseq_sync_pure_reducer.Core.local_access =
  | Local_pending
  | Local_available
  | Local_unavailable of local_unavailability

type startup_network_phase = Logseq_sync_pure_reducer.Core.startup_network_phase =
  | Local_only
  | Online_after_timeline
  | Online_by_user

type startup_scope = Logseq_sync_pure_reducer.Core.startup_scope
type timeline_scope = Logseq_sync_pure_reducer.Core.timeline_scope

type startup_facts =
  { authenticated : bool
  ; local_access : local_access
  ; network_phase : startup_network_phase
  ; catalog_loading : bool
  ; awaiting_selection : bool
  ; restoring_local : bool
  ; bootstrapping : bool
  ; awaiting_e2ee_password : bool
  ; failure : startup_failure_stage option
  ; account_generation : int
  ; graph_generation : int
  ; presentation_generation : int
  }

type local_deletion_stage = Logseq_sync_pure_reducer.Core.local_deletion_stage =
  | Closing_graph
  | Deleting_mirror
  | Clearing_selection

type local_deletion = Logseq_sync_pure_reducer.Core.local_deletion =
  | Deletion_in_progress of local_deletion_stage
  | Deletion_failed of local_deletion_stage

type error_attention = Logseq_sync_pure_reducer.Core.error_attention =
  | Transient_connection
  | Requires_attention

type snapshot =
  { sync_phase : sync_phase
  ; catalog : graph list
  ; selected_graph : graph_id option
  ; resident_graphs : graph_id list
  ; resident_scopes : Unlock.graph_scope list
  ; applied_server_t : Logseq_db_types.Server_cursor.t option
  ; timeline_presentation_pending : bool
  ; unlock : Unlock.unlock_phase
  ; startup : startup_facts
  ; last_error : string option
  ; last_error_attention : error_attention option
  ; local_deletion : local_deletion option
  }

type diagnostic_group =
  { title : string
  ; entries : (string * string) list
  }

type diagnostics = { groups : diagnostic_group list }

type state =
  { snapshot : snapshot
  ; diagnostics : diagnostics
  }

type token_request =
  { request : Worker_runner.id_token_request
  ; control : Journal_worker.control_ticket
  }

let token_request_id token = Worker_runner.id_token_request_id token.request

type bootstrap_progress =
  { graph_id : graph_id
  ; received_bytes : int64
  ; total_bytes : int64 option
  }

let sync_phase = function
  | Sync.Offline -> Offline
  | Connecting -> Connecting
  | Pulling -> Pulling
  | Submitting -> Submitting
  | Current -> Current
  | Paused -> Paused
  | Failed -> Failed
;;

let failure_stage = function
  | Sync.During_authentication -> During_authentication
  | During_catalog -> During_catalog
  | During_local_restore -> During_local_restore
  | During_bootstrap -> During_bootstrap
  | During_e2ee -> During_e2ee
;;

let startup_facts (facts : Sync.startup_facts) =
  { authenticated = facts.authenticated
  ; local_access = facts.local_access
  ; network_phase = facts.network_phase
  ; catalog_loading = facts.catalog_loading
  ; awaiting_selection = facts.awaiting_selection
  ; restoring_local = facts.restoring_local
  ; bootstrapping = facts.bootstrapping
  ; awaiting_e2ee_password = facts.awaiting_e2ee_password
  ; failure = Option.map failure_stage facts.failure
  ; account_generation = facts.account_generation
  ; graph_generation = facts.graph_generation
  ; presentation_generation = facts.presentation_generation
  }
;;

let snapshot (value : Sync.snapshot) =
  { sync_phase = sync_phase value.sync_phase
  ; catalog = value.catalog
  ; selected_graph = value.selected_graph
  ; resident_graphs = value.resident_graphs
  ; resident_scopes = []
  ; applied_server_t = value.applied_server_t
  ; timeline_presentation_pending = value.timeline_presentation_pending
  ; unlock = value.unlock
  ; startup = startup_facts value.startup
  ; last_error = value.last_error
  ; last_error_attention = value.last_error_attention
  ; local_deletion = value.local_deletion
  }
;;

let diagnostics (value : Sync.diagnostics) =
  { groups =
      List.map
        (fun (group : Sync.diagnostic_group) ->
           { title = group.title; entries = group.entries })
        value.groups
  }
;;

let client_state (value : Sync.state) =
  { snapshot = snapshot value.snapshot; diagnostics = diagnostics value.diagnostics }
;;

let bootstrap_progress (value : Sync.bootstrap_progress) =
  { graph_id = value.graph_id
  ; received_bytes = value.received_bytes
  ; total_bytes = value.total_bytes
  }
;;

type client_command =
  | Restore_local_account of { user_id : string }
  | Reconcile_authenticated_user of { user_id : string option }
  | Acknowledge_local_feed
  | Acknowledge_timeline_presented of timeline_scope
  | Request_sign_in of startup_scope
  | Cancel_online of startup_scope
  | Local_account_unavailable of startup_scope * local_unavailability
  | Provide_token of
      { request : token_request
      ; token : string
      }
  | Reject_token of token_request
  | Configure_resident_graphs of graph_id list
  | Focus_resident_graph of graph_id
  | Select_graph of Sync.graph_id
  | Return_to_graph_picker
  | Refresh_catalog of startup_scope
  | Begin_online_recovery of timeline_scope
  | Submit_e2ee_password of Unlock.unlock_challenge * string
  | Delete_local_cache of Sync.graph_id
  | Set_foreground of bool
  | Background_granted of Sync.background_grant
  | Background_expired of Sync.background_task

module Asset = struct
  type priority = Logseq_sync_pure_reducer.Asset_transfer.priority =
    | Foreground
    | Background

  type failure = Logseq_sync_pure_reducer.Asset_transfer.failure =
    | Network
    | Not_found
    | Checksum_mismatch
    | Authentication
    | Locked
    | Storage_full
    | Invalid_content of string

  type availability = Logseq_sync_pure_reducer.Asset_transfer.availability =
    | Queued
    | Downloading
    | Ready of string
    | Waiting_remote
    | Waiting_network
    | Waiting_unlock
    | Failed of
        { failure : failure
        ; attempts : int
        ; retry_scheduled : bool
        }
end

type account_scope = Logseq_sync_pure_reducer.Core.account_scope
type asset_scope = Logseq_sync_pure_reducer.Core.graph_scope

type asset_notice = Logseq_db_worker_pure_reducer.Core.asset_notice =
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
      ; status : Logseq_db_worker_pure_reducer.Asset_upload.status
      }

type asset_command =
  | Replace_asset_demand of
      { consumer : string
      ; priority : Logseq_sync_pure_reducer.Asset_transfer.priority
      ; assets : Logseq_db_types.Asset_descriptor.t list
      }
  | Release_asset_demand of string
  | Retry_asset of Logseq_db_types.Graph_types.Uuid.t
  | Retry_upload of Logseq_db_types.Graph_types.Uuid.t

type local_copy_presence = Downloaded | Not_downloaded

type local_copy_request =
  { graph_id : graph_id
  ; account_generation : int
  }

type coordination_baseline =
  { registration : int64
  ; baseline : Logseq_db_worker.coordination_snapshot
  ; authority_user : string option option
  ; limits : Worker_pure_data.capability_limits
  }

type coordination_update =
  | Coordination_snapshot of coordination_baseline
  | Coordination_revoked of int64 * string

let coordination_network (baseline:coordination_baseline) (scope:asset_scope) =
  List.find_map(fun(owner,(state:Sync.state))->
    if owner=scope then Some(sync_phase state.snapshot.sync_phase) else None)
    baseline.baseline.state.sync.residents
;;


type observation_invalidation =
  { registration_id : int64
  ; owner : timeline_scope
  ; observation_id : Logseq_db_types.Graph_types.Uuid.t
  ; epoch : int64
  }

type observation_signal =
  | Observation_invalidated of observation_invalidation
  | Observations_resync
type request =
  | Coordination_prepare_host_change of Logseq_db_worker.host_plan
  | Coordination_confirm_host_change of Logseq_db_worker_pure_reducer.Core.Host_handoff.receipt
  | Coordination_apply_host_change of Logseq_db_worker_pure_reducer.Core.Host_handoff.receipt
  | Coordination_quiesce_writers of
      {registration:int64;owner:asset_scope;request_id:Logseq_db_types.Graph_types.Uuid.t}
  | Coordination_recover_import_inputs of
      {registration:int64;owner:asset_scope;request_id:Logseq_db_types.Graph_types.Uuid.t;
       after:int64 option;maximum_items:int;maximum_bytes:int}
  | Coordination_confirm_import_input of
      {registration:int64;owner:asset_scope;request_id:Logseq_db_types.Graph_types.Uuid.t;input:string}
  | Coordination_acknowledge_import_input of
      {registration:int64;owner:asset_scope;request_id:Logseq_db_types.Graph_types.Uuid.t;input:string;prepared:string}
  | Coordination_import of
      {registration:int64;owner:asset_scope;request_id:Logseq_db_types.Graph_types.Uuid.t;
       source:Logseq_db_types.Asset_import.t}
  | Coordination_finalize_asset_demand of
      {registration:int64;owner:asset_scope;request_id:Logseq_db_types.Graph_types.Uuid.t;consumer:string}
  | Coordination_finalize_observation of
      {registration:int64;owner:timeline_scope;observation_id:Logseq_db_types.Graph_types.Uuid.t}
  | Coordination_asset_demand of
      {registration:int64;owner:timeline_scope;request_id:Logseq_db_types.Graph_types.Uuid.t;
       consumer:string;priority:Logseq_sync_pure_reducer.Asset_transfer.priority;
       assets:Logseq_db_types.Asset_descriptor.t list}
  | Coordination_release_asset_demand of
      {registration:int64;owner:asset_scope;request_id:Logseq_db_types.Graph_types.Uuid.t;consumer:string}
  | Coordination_observe of
      { registration : int64
      ; owner : timeline_scope
      ; observation_id : Logseq_db_types.Graph_types.Uuid.t
      ; request_id : Logseq_db_types.Graph_types.Uuid.t
      ; read : Worker_pure_read.packed_query
      }
  | Coordination_refresh_observation of
      { registration : int64
      ; owner : timeline_scope
      ; observation_id : Logseq_db_types.Graph_types.Uuid.t
      ; request_id : Logseq_db_types.Graph_types.Uuid.t
      }
  | Coordination_release_observation of
      { registration : int64
      ; owner : timeline_scope
      ; observation_id : Logseq_db_types.Graph_types.Uuid.t
      }
  | Register_coordination of int64
  | Release_coordination of int64
  | Coordination_query of
      { registration : int64; owner : timeline_scope; request_id : Logseq_db_types.Graph_types.Uuid.t; read : Worker_pure_read.packed_query }
  | Coordination_acknowledge_changes of
      { registration : int64; owner : timeline_scope; request_id : Logseq_db_types.Graph_types.Uuid.t; batch : Worker_pure_read.change_batch }
  | Coordination_mutation of
      { registration : int64; owner : timeline_scope;
        request_id : Logseq_db_types.Graph_types.Uuid.t; intent : Logseq_db_worker_contract.Worker_pure_mutation.durable_intent }
  | Coordination_confirm of
      { registration : int64; owner : timeline_scope; presentation : int64;
        request_id : Logseq_db_types.Graph_types.Uuid.t; intent : Logseq_db_worker_contract.Worker_pure_mutation.durable_intent;
        original : string * string * string; read : Worker_pure_read.packed_query }
  | Coordination_recover_mutations of
      { registration:int64; owner:timeline_scope; request_id:Logseq_db_types.Graph_types.Uuid.t;
        after:int64 option; maximum_items:int; maximum_bytes:int }
  | Coordination_acknowledge_mutation of
      { registration:int64; owner:timeline_scope; presentation:int64;
        request_id:Logseq_db_types.Graph_types.Uuid.t; intent:Logseq_db_worker_contract.Worker_pure_mutation.durable_intent;
        original:(string * string * string) option }
  | Get_graph_state_at of timeline_scope
  | Get_timeline_unread of
      { scope : asset_scope
      ; from_day : int
      ; through_day : int
      ; since_ms : int64
      ; tags : graph_id list
      ; statuses : graph_id list
      }
  | Asset_command_at of timeline_scope * asset_command
  | Import_asset_at of timeline_scope * Logseq_db_types.Asset_import.t
  | Inspect_local_copy of local_copy_request
  | Delete_local_copy of local_copy_request
  | Import_asset of
      { graph_generation : int
      ; source : Logseq_db_types.Asset_import.t
      }
  | Client_command of client_command
  | Get_graph_state
  | Asset_command of
      { graph_generation : int
      ; command : asset_command
      }
  | Acquire_imported_file of
      { scope : Logseq_sync_pure_reducer.Core.graph_scope
      ; operation : Logseq_db_types.Graph_types.Uuid.t
      }
  | Acquire_asset_file of
      { scope : Logseq_sync_pure_reducer.Core.graph_scope
      ; handle : string
      }
  | Release_asset_file of
      { scope : Logseq_sync_pure_reducer.Core.graph_scope
      ; handle : string
      }

type response =
  | Coordination_host_prepared of Logseq_db_worker_pure_reducer.Core.Host_handoff.receipt
  | Coordination_host_confirmed of Logseq_db_worker_pure_reducer.Core.Host_handoff.receipt * bool
  | Coordination_host_applied of Logseq_db_types.Graph_types.Uuid.t
  | Coordination_writers_quiesced of
      {registration:int64;owner:asset_scope;request_id:Logseq_db_types.Graph_types.Uuid.t}
  | Coordination_import_inputs_recovered of
      {registration:int64;owner:asset_scope;request_id:Logseq_db_types.Graph_types.Uuid.t;
       page:Logseq_db_types.Asset_import.Recovery.page}
  | Coordination_import_input_confirmed of
      {registration:int64;owner:asset_scope;request_id:Logseq_db_types.Graph_types.Uuid.t;
       input:Logseq_db_types.Asset_import.Recovery.item option}
  | Coordination_import_input_acknowledged of
      {registration:int64;owner:asset_scope;request_id:Logseq_db_types.Graph_types.Uuid.t}
  | Coordination_imported of
      {registration:int64;owner:asset_scope;request_id:Logseq_db_types.Graph_types.Uuid.t;
       result:(Logseq_db_worker.import_receipt,string)result}
  | Coordination_asset_demand_finalized of
      {registration:int64;owner:asset_scope;request_id:Logseq_db_types.Graph_types.Uuid.t;consumer:string}
  | Coordination_observation_finalized of
      {registration:int64;owner:timeline_scope;observation_id:Logseq_db_types.Graph_types.Uuid.t}
  | Coordination_asset_demand_accepted of {request_id:Logseq_db_types.Graph_types.Uuid.t}
  | Coordination_asset_demand_released of
      {registration:int64;owner:asset_scope;request_id:Logseq_db_types.Graph_types.Uuid.t;consumer:string}
  | Coordination_mutations_recovered of
      { request_id:Logseq_db_types.Graph_types.Uuid.t;
        page:Logseq_db_worker_contract.Worker_pure_mutation.recovery_page }
  | Coordination_mutation_acknowledged of {request_id:Logseq_db_types.Graph_types.Uuid.t}
  | Coordination_confirmed of
      {registration:int64;owner:timeline_scope;presentation:int64;request_id:Logseq_db_types.Graph_types.Uuid.t;
       answer:Worker_pure_read.answer}
  | Coordination_query_revoked of
      {registration:int64;owner:timeline_scope;request_id:Logseq_db_types.Graph_types.Uuid.t}
  | Coordination_queried of
      { registration:int64; owner:timeline_scope; request_id:Logseq_db_types.Graph_types.Uuid.t;
        answer:Worker_pure_read.answer }
  | Coordination_changes_acknowledged of
      { registration:int64; owner:timeline_scope; request_id:Logseq_db_types.Graph_types.Uuid.t;
        result:(Worker_pure_read.change_ack,Worker_pure_read.error)result }
  | Coordination_observed of
      { registration : int64
      ; owner : timeline_scope
      ; observation_id : Logseq_db_types.Graph_types.Uuid.t
      ; epoch : int64
      ; request_id : Logseq_db_types.Graph_types.Uuid.t
      ; answer : Worker_pure_read.answer
      }
  | Coordination_observation_released of
      { registration : int64
      ; owner : timeline_scope
      ; observation_id : Logseq_db_types.Graph_types.Uuid.t
      }
  | Coordination_mutation_result of
      { request_id : Logseq_db_types.Graph_types.Uuid.t;
        outcome : Logseq_db_worker_contract.Worker_pure_mutation.outcome }
  | Coordination_registered of coordination_baseline
  | Coordination_released of int64
  | Local_copy_inspected of local_copy_request * (local_copy_presence, string) result
  | Local_copy_deleted of local_copy_request * (unit, string) result
  | Asset_imported of (Logseq_db_worker.import_receipt, string) result
  | Client_command_completed
  | Asset_file of (string * string) option
  | Graph_state of Db.graph_state
  | Timeline_unread of graph_id Rrbvec.t

type asset_fact =
  | Availability_fact of string * Logseq_db_types.Graph_types.Uuid.t
  | Admission_fact of string
  | Upload_fact of Logseq_db_types.Graph_types.Uuid.t
  | Capacity_fact

module Asset_facts = Map.Make (struct
    type t = asset_scope * asset_fact

    let compare = Stdlib.compare
  end)

type asset_notice_batch =
  { next_order : int
  ; distinct_count : int
  ; facts : (int * asset_scope * asset_notice) Asset_facts.t
  }

type push =
  | Coordination_observations of observation_signal Rrbvec.t
  | Coordination_updates of coordination_update list
  | Graph_pushes of (asset_scope * Worker_pure_data.changefeed_signal) list
  | Graph_states of (asset_scope * Logseq_db_worker.graph_state) list
  | Session_states of (asset_scope * state) list
  | Asset_notices of asset_notice_batch
  | Asset_transfer_progress of (asset_scope * Logseq_db_types.Asset_transfer_progress.t) list
  | Graph_push of Worker_pure_data.changefeed_signal
  | Client_state_changed of state
  | Need_id_token of token_request
  | Bootstrap_progress of bootstrap_progress
  | Background_finished of (Sync.background_task * Sync.background_result) Rrbvec.t
  | Graph_state_changed of Db.graph_state
  | Asset_notice of
      Logseq_sync_pure_reducer.Core.graph_scope
      * Logseq_db_worker_pure_reducer.Core.asset_notice

let invalidation_topic = ID.Worker.Push_topic.of_int 0
let manager_topic = ID.Worker.Push_topic.of_int 1
let auth_topic = ID.Worker.Push_topic.of_int 2
let bootstrap_topic = ID.Worker.Push_topic.of_int 3
let graph_state_topic = ID.Worker.Push_topic.of_int 4
let asset_topic = ID.Worker.Push_topic.of_int 5
let session_topic = ID.Worker.Push_topic.of_int 6
let coordination_topic = ID.Worker.Push_topic.of_int 7
let observation_topic = ID.Worker.Push_topic.of_int 8
let asset_progress_topic = ID.Worker.Push_topic.of_int 9
let background_topic = ID.Worker.Push_topic.of_int 10

let asset_notices = function
  | Asset_notice (scope, notice) -> [ scope, notice ]
  | Asset_notices batch ->
    Asset_facts.bindings batch.facts
    |> List.map snd
    |> List.sort (fun (left, _, _) (right, _, _) -> Int.compare left right)
    |> List.map (fun (_, scope, notice) -> scope, notice)
  | _ -> []
;;

let add_asset_fact batch (scope, notice) =
  let fact =
    match notice with
    | Asset_availability { consumer; asset; _ } -> Availability_fact (consumer, asset)
    | Asset_demand_accepted consumer | Asset_backpressure consumer ->
      Admission_fact consumer
    | Upload_status { operation; _ } -> Upload_fact operation
    | Asset_capacity_available -> Capacity_fact
  in
  let key = scope, fact in
  let is_new = not (Asset_facts.mem key batch.facts) in
  if batch.distinct_count >= 4096 && is_new
  then failwith "Worker pending asset fact limit exceeded";
  if batch.next_order = max_int then failwith "Worker asset fact sequence exhausted";
  { next_order = batch.next_order + 1
  ; distinct_count = (batch.distinct_count + if is_new then 1 else 0)
  ; facts = Asset_facts.add key (batch.next_order, scope, notice) batch.facts
  }
;;

let merge_scoped previous next =
  let merged=List.fold_left (fun entries (scope,value) ->
    List.filter (fun (owner,_) -> owner<>scope) entries @ [scope,value]) previous next in
  if List.length merged>128 then failwith "Worker pending graph scope limit exceeded";
  merged
let merge_graph_pushes previous next =
  List.fold_left(fun entries (scope,push)->
    let push=match List.assoc_opt scope entries,push with
      | Some(Worker_pure_data.Resync_required _ as required),Worker_pure_data.Changes_available _->required
      | _->push in
    merge_scoped entries [scope,push]) previous next
;;
module Observation_facts = Map.Make (struct
    type t = int64 * Logseq_db_types.Graph_types.Uuid.t

    let compare (registration, id) (other_registration, other_id) =
      let order = Int64.compare registration other_registration in
      if order = 0 then Logseq_db_types.Graph_types.Uuid.compare id other_id else order
    ;;
  end)

let merge_observations previous next =
  let add (facts, count, overflow) = function
    | Observations_resync -> Observation_facts.empty, 0, true
    | Observation_invalidated _ when overflow -> facts, count, true
    | Observation_invalidated value ->
      let key = value.registration_id, value.observation_id in
      let old = Observation_facts.find_opt key facts in
      if Option.exists (fun old -> old.epoch >= value.epoch) old
      then facts, count, false
      else (
        let count = count + if old = None then 1 else 0 in
        if count > 512
        then Observation_facts.empty, 0, true
        else Observation_facts.add key value facts, count, false)
  in
  let facts, _, overflow =
    Rrbvec.fold_left
      add
      (Rrbvec.fold_left add (Observation_facts.empty, 0, false) previous)
      next
  in
  if overflow
  then Rrbvec.singleton Observations_resync
  else
    Observation_facts.to_seq facts
    |> Seq.map (fun (_, value) -> Observation_invalidated value)
    |> Rrbvec.of_seq
;;
let coalesce_push ~topic previous next =
  match previous,next with
  | Background_finished previous, Background_finished next ->
    Background_finished (Rrbvec.append previous next)
  | Asset_transfer_progress previous, Asset_transfer_progress next ->
    let key (scope, (sample : Logseq_db_types.Asset_transfer_progress.t)) =
      scope, sample.asset, sample.direction, sample.version.checksum, sample.version.file_type
    in
    let newer = List.map key next in
    let pending = List.filter (fun sample -> not (List.mem (key sample) newer)) previous in
    (* Each producer emits one sample. A suspended UI only needs recent values. *)
    Asset_transfer_progress
      (next @ List.take (max 0 (256 - List.length next)) pending)
  | Coordination_observations previous,Coordination_observations next ->
    Coordination_observations (merge_observations previous next)
  | Coordination_updates previous,Coordination_updates next ->
    let id = function Coordination_snapshot b->b.registration | Coordination_revoked(id,_)->id in
    let merged=List.fold_left(fun entries update ->
      update :: List.filter(fun old -> id old<>id update) entries) previous next in
    if List.length merged>8 then failwith "Pending coordination binding limit exceeded";
    Coordination_updates merged
  | Graph_pushes previous,Graph_pushes next -> Graph_pushes (merge_graph_pushes previous next)
  | Graph_states previous,Graph_states next -> Graph_states (merge_scoped previous next)
  | Session_states previous,Session_states next -> Session_states (merge_scoped previous next)
  | _ -> if not (ID.Worker.Push_topic.equal topic asset_topic)
  then next
  else (
    match previous, next with
    | (Asset_notice _ | Asset_notices _), (Asset_notice _ | Asset_notices _) ->
      let batch =
        match previous with
        | Asset_notices batch -> batch
        | _ ->
          List.fold_left
            add_asset_fact
            { next_order = 0; distinct_count = 0; facts = Asset_facts.empty }
            (asset_notices previous)
      in
      Asset_notices (List.fold_left add_asset_fact batch (asset_notices next))
    | _ -> next)
;;

type dependencies =
  { overlay : Overlay.dependencies
  ; tls_authenticator : Sync_runner.tls_authenticator
  ; secrets : Sync_runner.secrets
  ; crypto : Sync_runner.crypto
  }

let dependencies ~overlay ~tls_authenticator ~secrets ~crypto =
  { overlay; tls_authenticator; secrets; crypto }
;;

let production_dependencies () =
  let limits =
    Logseq_overlay_db.Types.
      { response_budget_bytes = Worker_pure_data.maximum_response_bytes
      ; outbox_max_records = 4_096
      ; outbox_max_bytes = 8 * 1024 * 1024
      ; change_max_items = Worker_pure_data.maximum_changed_uuids
      ; change_max_bytes = Worker_pure_data.maximum_push_bytes
      ; dispatcher_capacity = 256
      ; wire_batch_max_bytes = Worker_pure_data.maximum_response_bytes
      }
  in
  let overlay =
    Overlay.dependencies
      ~epoch_ms:(fun () -> Unix.gettimeofday () *. 1_000. |> Int64.of_float)
      ~monotonic_ns:Mtime_clock.elapsed_ns
      ~limits
    |> Result.get_ok
  in
  let secrets = Sync_runner.apple_secrets () |> Result.get_ok in
  let crypto = Sync_runner.apple_crypto () |> Result.get_ok in
  let tls_authenticator = Sync_runner.system_tls_authenticator () |> Result.get_ok in
  { overlay; tls_authenticator; secrets; crypto }
;;

(* Diagnostic strings are internal signals, never display text. Unknown values
   receive a fixed fallback so exception/path/content strings cannot escape. *)
let diagnostic_report = function
  | code when String.starts_with ~prefix:Logseq_db_types.Failure_diagnostic.signal_prefix code ->
    let module D=Logseq_db_types.Failure_diagnostic in
    let prefix=D.signal_prefix in
    (match D.decode(String.sub code (String.length prefix) (String.length code-String.length prefix)) with
     | Some detail -> D.operation detail,D.phase detail,D.message detail
     | None -> "workerOperation","worker","A Worker operation could not finish. Retry the operation or reopen Journal.")
  | code when String.starts_with ~prefix:Logseq_db_types.Authoritative_diagnostic.integrity_signal_prefix code ->
    let module D=Logseq_db_types.Authoritative_diagnostic in
    let prefix=D.integrity_signal_prefix in
    let source=String.sub code (String.length prefix) (String.length code-String.length prefix) in
    "applyAuthoritative", "sync", D.message (D.integrity_of_source source)
  | code when String.starts_with ~prefix:Logseq_db_types.Authoritative_diagnostic.signal_prefix code ->
    let module Diagnostic = Logseq_db_types.Authoritative_diagnostic in
    let prefix=Diagnostic.signal_prefix in
    let detail=Diagnostic.decode (String.sub code (String.length prefix) (String.length code-String.length prefix)) in
    "applyAuthoritative", "sync",
    Option.fold ~none:"Authoritative transaction format is unsupported." ~some:Diagnostic.message detail
  | "worker.readTagTitles" -> "readTagTitles", "presentation", "Tag labels could not be read. Reopen this page, or reopen Journal."
  | "worker.closeDatabase" -> "closeDatabase", "cleanup", "The current graph could not finish closing. Reopen Journal before trying again."
  | "worker.confirmMirrorRetirement" -> "confirmMirrorRetirement", "localDeletion", "Local copy removal could not be confirmed as durable. Reopen Journal and check the local copy before trying again."
  | "worker.finishLocalRetirement" -> "finishLocalRetirement", "localDeletion", "Local copy cleanup is pending. Reopen Journal to resume cleanup."
  | "worker.inspectMirror" -> "inspectMirror", "localRestore", "Local graph inspection failed. Retry or choose another graph."
  | "worker.attachGraph" -> "attachGraph", "localRestore", "The local graph could not be opened. Retry or choose another graph."
  | "worker.inspectSync" -> "inspectSync", "sync", "Sync information is unavailable. Retry sync."
  | "worker.applyAuthoritative.authoritativeDatabaseClosed" ->
    "applyAuthoritative", "sync", "Authoritative database is closed."
  | "worker.applyAuthoritative.authoritativeSyncTokenConflict" ->
    "applyAuthoritative", "sync", "Authoritative sync version changed."
  | "worker.applyAuthoritative.authoritativeCursorDiscontinuous" ->
    "applyAuthoritative", "sync", "Authoritative transaction cursors are not continuous."
  | "worker.applyAuthoritative.authoritativeChecksumMismatch" ->
    "applyAuthoritative", "sync", "Authoritative checksum does not match."
  | "worker.applyAuthoritative.authoritativeCryptoRequired" ->
    "applyAuthoritative", "sync", "Authoritative transition requires decrypted values."
  | "worker.applyAuthoritative.authoritativeCryptoUnexpected" ->
    "applyAuthoritative", "sync", "Authoritative transition received unexpected decrypted values."
  | "worker.applyAuthoritative.authoritativeCryptoInvalid" ->
    "applyAuthoritative", "sync", "Authoritative decrypted values are invalid."
  | "worker.applyAuthoritative.authoritativeDecodeFailed" ->
    "applyAuthoritative", "sync", "Authoritative transaction format is unsupported."
  | "worker.applyAuthoritative.authoritativeOriginUnresolved" ->
    "applyAuthoritative", "sync", "Authoritative transaction origin is unresolved."
  | "worker.applyAuthoritative.authoritativePreparationConsumed" ->
    "applyAuthoritative", "sync", "Authoritative preparation was already consumed."
  | "worker.applyAuthoritative.authoritativePrepareBusy" ->
    "applyAuthoritative", "sync", "Authoritative preparation is busy."
  | "worker.applyAuthoritative.authoritativeIntegrityFailure" ->
    "applyAuthoritative", "sync", "Authoritative integrity validation failed."
  | "worker.applyAuthoritative.authoritativeCommitDatabaseClosed" ->
    "applyAuthoritative", "sync", "Authoritative database closed before commit."
  | "worker.applyAuthoritative.authoritativeCommitTokenConflict" ->
    "applyAuthoritative", "sync", "Authoritative sync version changed before commit."
  | "worker.applyAuthoritative.authoritativeCommitGenerationInvalidated" ->
    "applyAuthoritative", "sync", "Authoritative database generation changed before commit."
  | "worker.applyAuthoritative.authoritativeCommitBusy" ->
    "applyAuthoritative", "sync", "Authoritative commit is busy."
  | "worker.applyAuthoritative.authoritativeCommitPersistenceFailed" ->
    "applyAuthoritative", "sync", "Authoritative commit could not be persisted."
  | "worker.applyAuthoritative.authoritativeCommitFatalState" ->
    "applyAuthoritative", "sync", "Authoritative storage requires recovery."
  | "worker.applyAuthoritative" -> "applyAuthoritative", "sync", "Remote changes could not be applied. Retry sync or reopen Journal."
  | "worker.applyOutbox" -> "applyOutbox", "sync", "Local sync progress could not be saved. Retry sync or reopen Journal."
  | "worker.resetAccount" -> "resetAccount", "account", "Local account cleanup could not finish. Retry or reopen Journal."
  | "asset.retryTimer" -> "assetRetryTimer", "asset", "Attachment retry could not be scheduled. Retry the attachment."
  | "asset.release" -> "releaseAsset", "asset", "Attachment cleanup could not finish. Retry or reopen Journal."
  | "asset.preview" -> "prepareAssetPreview", "asset", "Attachment preview is unavailable. Retry opening the attachment."
  | "asset.metadata" -> "readAssetMetadata", "asset", "Attachment metadata is unavailable. Retry the attachment."
  | "Upload queue capacity reached" -> "admitUpload", "upload", "The upload queue is full. Finish pending uploads, then retry."
  | "Upload recovery could not read a valid checkpoint page" -> "restoreUploads", "upload", "Saved uploads could not be recovered. Retry online recovery."
  | "asset.download" -> "downloadAsset", "asset", "Attachment download needs attention. Retry or check access and available storage."
  | "asset.upload" -> "uploadAsset", "upload", "Attachment upload needs attention. Retry, or attach the source again."
  | _ -> "workerOperation", "worker", "A Worker operation could not finish. Retry the operation or reopen Journal."
;;

let diagnostic_code signal operation =
  let module D = Logseq_db_types.Failure_diagnostic in
  if String.starts_with ~prefix:D.signal_prefix signal
  then
    Option.fold
      ~none:(operation ^ ".failed")
      ~some:D.code
      (D.decode
         (String.sub
            signal
            (String.length D.signal_prefix)
            (String.length signal - String.length D.signal_prefix)))
  else if operation = "applyAuthoritative"
  then (
    let prefix = "worker.applyAuthoritative." in
    let categories =
      [ "authoritativeDatabaseClosed"
      ; "authoritativeSyncTokenConflict"
      ; "authoritativeCursorDiscontinuous"
      ; "authoritativeChecksumMismatch"
      ; "authoritativeCryptoRequired"
      ; "authoritativeCryptoUnexpected"
      ; "authoritativeCryptoInvalid"
      ; "authoritativeDecodeFailed"
      ; "authoritativeOriginUnresolved"
      ; "authoritativePreparationConsumed"
      ; "authoritativePrepareBusy"
      ; "authoritativeIntegrityFailure"
      ; "authoritativeCommitDatabaseClosed"
      ; "authoritativeCommitTokenConflict"
      ; "authoritativeCommitGenerationInvalidated"
      ; "authoritativeCommitBusy"
      ; "authoritativeCommitPersistenceFailed"
      ; "authoritativeCommitFatalState"
      ]
    in
    match
      List.find_opt
        (fun category ->
           signal = prefix ^ category
           || String.starts_with ~prefix:(prefix ^ category ^ ":") signal)
        categories
    with
    | Some category -> operation ^ "." ^ category
    | None -> operation ^ ".failed")
  else operation ^ ".failed"
;;

(* The service owns this projection; callers retain the original typed notice. *)
let diagnostic_asset_notice notice =
  let module D=Logseq_db_types.Failure_diagnostic in
  let signal operation reason source =
    let detail=match source with
      | None->D.create ~operation ~reason ()
      | Some source->D.of_source ~operation ~reason source in
    Some(D.signal_prefix ^ D.encode detail) in
  match notice with
  | Asset_availability{availability=Failed{failure;retry_scheduled=false;_};_}->
    let reason,source=match failure with
      | Logseq_sync_pure_reducer.Asset_transfer.Network -> "networkFailed",None
      | Not_found -> "notFound",None | Checksum_mismatch -> "checksumMismatch",None
      | Authentication -> "authenticationFailed",None | Locked -> "locked",None
      | Storage_full -> "storageFull",None | Invalid_content s -> "invalidContent",Some s in
    signal "assetDownload" reason source
  | Upload_status{status=Failed_upload failure;_}->
    let reason,source=match failure with
      | Logseq_db_worker_pure_reducer.Asset_upload.Network -> "networkFailed",None
      | Authentication -> "authenticationFailed",None | Missing_source -> "missingSource",None
      | Size_rejected -> "sizeRejected",None | Revoked_access -> "revokedAccess",None
      | Invalid_content -> "invalidContent",None | Persistence_failed s -> "persistenceFailed",Some s in
    signal "assetUpload" reason source
  | _ -> None
;;

let publish context ~graph_scopes =
  let latest : state option ref = ref None in
  let owner = ref None in
  let reports = ref [] in
  let with_reports (state : state) =
    let scope = state.snapshot.startup in
    let entries =
      [ "Scope", Printf.sprintf "account=%d graph=%d"
          scope.account_generation scope.graph_generation ] @ !reports
    in
    { state with diagnostics =
        { groups =
            (if !reports = [] then [] else [{title="Worker errors";entries}])
            @ List.filter (fun (g:diagnostic_group)->g.title<>"Worker errors") state.diagnostics.groups
        }
    }
  in
  let emit state = Journal_worker.Session_context.emit context ~topic:manager_topic
      (Client_state_changed (with_reports state)) in
  let report code =
    let operation, phase, message = diagnostic_report code in
    let value = Printf.sprintf "%s · phase=%s · code=%s · %s" operation phase (diagnostic_code code operation) message in
    let rec take n = function [] -> [] | _ when n=0 -> [] | x::xs -> x::take (n-1) xs in
    reports := take 16 ((operation,value)::List.remove_assoc operation !reports);
    Option.iter emit !latest
  in
  function
  | Pure.Asset_notice (scope, notice) ->
    (match !latest with
     | Some current when current.snapshot.startup.account_generation=scope.account.account_generation
         && current.snapshot.startup.graph_generation=scope.graph_generation ->
       Option.iter report (diagnostic_asset_notice notice)
     | _ -> ());
    Journal_worker.Session_context.emit
      context
      ~topic:asset_topic
      (Asset_notice (scope, notice))
  | Pure.Reply _ -> ()
  | Pure.Scoped_graph_push (scope,push) ->
    Journal_worker.Session_context.emit context ~topic:invalidation_topic (Graph_pushes [scope,push])
  | Pure.Scoped_graph_state_changed (scope,state) ->
    Journal_worker.Session_context.emit context ~topic:graph_state_topic (Graph_states [scope,state])
  | Graph_push push ->
    Journal_worker.Session_context.emit
      context
      ~topic:invalidation_topic
      (Graph_push push)
  | Sync_output output ->
    (match output with
     | State_changed state ->
       let state = client_state state in
       let state = {state with snapshot={state.snapshot with resident_scopes=graph_scopes ()}} in
       let scope = state.snapshot.startup.account_generation, state.snapshot.startup.graph_generation in
       if !owner <> Some scope then reports := [];
       owner := Some scope;
       latest := Some state;
       emit state
     | Bootstrap_progressed progress ->
       Journal_worker.Session_context.emit
         context
         ~topic:bootstrap_topic
         (Bootstrap_progress (bootstrap_progress progress))
     | Resident_scopes_changed scopes ->
       (match !latest with None->() | Some state->
         let state={state with snapshot={state.snapshot with resident_scopes=scopes}} in
         latest:=Some state;emit state)
     | Session_state_changed (scope,state) ->
       Journal_worker.Session_context.emit context ~topic:session_topic (Session_states [scope,client_state state])
     | Background_finished (task, result) ->
       Journal_worker.Session_context.emit
         context
         ~topic:background_topic
         (Background_finished (Rrbvec.singleton (task, result)))
     | Asset_finished _ | Protected_finished _ -> ())
  | Graph_state_changed state ->
    Journal_worker.Session_context.emit
      context
      ~topic:graph_state_topic
      (Graph_state_changed state)
  | Diagnostic code -> report code
;;

let sync_limits config =
  Sync.limits_with_websocket_downlink
    ~maximum_response_bytes:config.Db.Config.response_budget_bytes
    ~maximum_websocket_downlink_bytes:Logseq_db_types.Limits.maximum_sync_websocket_downlink_bytes
    ~maximum_artifact_bytes:(1024 * 1024 * 1024)
    ~submission_batch_size:32
;;

let sync_dependencies dependencies context config id_token_provider =
  let environment = Journal_worker.Session_context.environment context in
  let clock = Eio.Stdenv.clock environment in
  Result.bind
    (Sync_runner.runtime
       ~fork:(fun ~sw task -> Eio.Fiber.fork ~sw task)
       ~sleep:(Eio.Time.sleep clock))
    (fun runtime ->
       Result.bind
         (Sync_runner.transport
            ~websocket_liveness:
              (Sync_runner.Ping_pong { interval_seconds = 30.; timeout_seconds = 10. })
            ~tls_authenticator:dependencies.tls_authenticator
            ~network:(Eio.Stdenv.net environment)
            ~clock)
         (fun transport ->
            Result.bind
              (Sync_runner.local_store
                 ~application_support_directory:
                   config.Db.Config.application_support_directory
                 ())
              (fun local_store ->
                 Result.bind
                   (Sync_runner.artifact_store
                      ~staging_directory:
                        (Filename.concat
                           config.application_support_directory
                           "sync-staging"))
                   (fun artifact_store ->
                      Sync_runner.dependencies
                        ~runtime
                        ~transport
                        ~local_store
                        ~artifact_store
                        ~secrets:dependencies.secrets
                        ~crypto:dependencies.crypto
                        ~id_token_provider))))
;;

let client_event = function
  | Restore_local_account { user_id } ->
    Pure.Sync_event (Sync.Restore_local_account { user_id })
  | Reconcile_authenticated_user { user_id } ->
    Pure.Sync_event (Sync.Account_authenticated { user_id })
  | Acknowledge_local_feed -> Pure.Sync_event Sync.Local_feed_acknowledged
  | Acknowledge_timeline_presented scope -> Pure.Sync_event (Sync.Timeline_presented scope)
  | Request_sign_in scope -> Pure.Sync_event (Sync.Sign_in_requested scope)
  | Cancel_online scope -> Pure.Sync_event (Sync.Online_cancelled scope)
  | Local_account_unavailable (scope,reason) -> Pure.Sync_event (Sync.Local_account_unavailable (scope,reason))
  | Provide_token _ | Reject_token _ ->
    invalid_arg "token commands are handled by the service"
  | Configure_resident_graphs ids -> Pure.Sync_event (Sync.Resident_graphs_changed ids)
  | Focus_resident_graph id -> Pure.Sync_event (Sync.Visible_graph_changed id)
  | Select_graph graph_id -> Pure.Sync_event (Sync.Graph_selected graph_id)
  | Return_to_graph_picker -> Pure.Sync_event Sync.Graph_picker_requested
  | Refresh_catalog scope -> Pure.Sync_event (Sync.Catalog_refresh_requested scope)
  | Begin_online_recovery scope -> Pure.Sync_event (Sync.Online_recovery_requested scope)
  | Submit_e2ee_password (challenge, password) ->
    Pure.Sync_event (Sync.E2ee_password_submitted (challenge, password))
  | Delete_local_cache graph_id ->
    Pure.Sync_event (Sync.Local_cache_deletion_requested graph_id)
  | Set_foreground foreground -> Pure.Set_foreground foreground
  | Background_granted grant -> Pure.Sync_event (Sync.Background_granted grant)
  | Background_expired task -> Pure.Sync_event (Sync.Background_expired task)
;;

let error_message = function
  | Sync.Invalid_config message -> message
;;

let sync_create_error_message = function
  | Sync_runner.Invalid_create message -> message
;;

let sync_dependency_error_message = function
  | Sync_runner.Invalid_dependency message -> message
;;

let worker_dependency_error_message = function
  | Worker_runner.Invalid_dependency message -> message
;;

let typed_asset_consumer_owner registration (scope:asset_scope) wire =
  match String.split_on_char ':' wire with
  | "journal-asset/v1"::epoch::generation::binding::account::lifecycle::graph::execution::round::names->
    Int64.of_string_opt epoch<>None && Int64.of_string_opt generation<>None
    && Int64.of_string_opt binding=Some registration
    && int_of_string_opt account=Some scope.account.account_generation
    && Int64.of_string_opt lifecycle=Some scope.account.lifecycle_generation
    && Logseq_db_types.Graph_types.Uuid.of_string graph=Ok scope.graph_id
    && int_of_string_opt execution=Some scope.graph_generation
    && Result.is_ok(Logseq_db_types.Graph_types.Uuid.of_string round)
    && let name=String.concat ":" names in name<>"" && String.length name<=128
  | _->false
let reserved_asset_command = function
  | Replace_asset_demand{consumer;_}|Release_asset_demand consumer->String.starts_with ~prefix:"journal-asset/v1:" consumer
  | Retry_asset _|Retry_upload _->false
;;

let discarded_asset_retain request response =
  match request,response with
  | (Acquire_asset_file{scope;_}|Acquire_imported_file{scope;_}),Asset_file(Some(handle,_))->Some(scope,handle)
  | Coordination_import _,Coordination_imported{result=Ok receipt;_}
  | (Import_asset_at _|Import_asset _),Asset_imported(Ok receipt)->
    Option.map(fun(handle,_)->receipt.Db.scope,handle)receipt.preview
  | _->None
;;

let read_timeline_unread context worker ~limits ~(scope : asset_scope)
    ~from_day ~through_day ~since_ms ~tags ~statuses =
  let module Context = Journal_worker.Request_context in
  let module F = Read.For_worker in
  let module Timeline = Read.Timeline in
  let ( let* ) = Result.bind in
  let* from_day = Timeline.Day.create from_day in
  let* through_day = Timeline.Day.create through_day in
  let account = scope.account in
  let incarnation = Read.worker_incarnation ~runtime_epoch:(Context.runtime_epoch context)
    ~worker_generation:(Context.worker_generation context) in
  let binding = F.binding ~serial:(ID.Worker.Request_id.to_int64 (Context.request_id context))
    ~incarnation ~origin:(Uri.to_string account.managed_sync_origin) ~user:account.user_id in
  let timeline : timeline_scope =
    { startup = { account_generation = account.account_generation
                ; presentation_generation = account.presentation_generation }
    ; graph_id = scope.graph_id
    ; graph_generation = scope.graph_generation } in
  let owner = F.session ~binding ~graph:scope.graph_id ~account:account.account_generation
    ~lifecycle:account.lifecycle_generation ~generation:scope.graph_generation
    ~scope:timeline ~asset_scope:scope ~limits in
  let budget = F.read_budget ~owner ~maximum_items:1 ~maximum_bytes:limits.response_budget_bytes in
  let query = Timeline.unread ~from_day ~through_day ~since_ms ~tags ~statuses in
  let rec pages after collected =
    let read = F.pack_query budget (Read.Timeline_read {query; after}) in
    match Db.read_for_scope worker ~scope read with
    | Read.Query_answer (_, _, Error error) -> Error (Timeline.error_message (Read_failed error))
    | Read.Query_answer (_, Read.Timeline_read _, Ok (Error error)) -> Error (Timeline.error_message error)
    | Read.Query_answer (_, Read.Timeline_read {query=Timeline.Unread _; _}, Ok (Ok packet)) ->
      (match Rrbvec.to_list packet.items with
       | [roots] ->
         let collected = Rrbvec.append collected (Rrbvec.of_list roots) in
         (match packet.next with
          | Timeline.End -> Ok (Timeline_unread collected)
          | More cursor -> pages (Some cursor) collected)
       | _ -> Error "Incomplete unread timeline result.")
    | _ -> Error "Unexpected unread timeline response."
  in
  pages None Rrbvec.empty
;;

let build_service ?cognito ~(dependencies : dependencies) () =
  let module Session = struct
    type t =
      { worker : Db.t
      ; application_support_directory : string
      ; mutable catalog_source : Sync.graph list
      ; mutable authorized_graphs : Authorized_graphs.t
      ; token_cache : Worker_runner.id_token_cache option
      ; authenticated_user : string option ref
      ; auth_seen : bool ref
      ; queue_auth : string option -> unit
      ; auth_sequence : int ref
      ; auth_enqueued_sequence : int ref
      ; auth_wake : Eio.Condition.t
      ; mutable coordination_registration : int64 option
      ; mutable coordination_account : Sync.account_scope option
      ; first_authentication : unit -> bool
      ; coordination_limits : Worker_pure_data.capability_limits
      ; emit_observation : observation_signal -> unit
      ; emit_coordination : coordination_update -> unit
      }
  end
  in
  Journal_worker.Service.create
    ~push_topic_count:11
    ~merge_push:coalesce_push
    ~concurrency:(Journal_worker.Service.Concurrent { max_in_flight = 2 })
    ~discard_response:(fun session ~request_id:_ request response->
      Option.iter(fun(scope,handle)->Db.abandon_asset_file session.Session.worker ~scope ~handle)
        (discarded_asset_retain request response))
    ~request_settled:(fun session ~request_id:_ -> function
      | Coordination_observe{registration;observation_id;_}->
        Db.observation_creator_finished session.Session.worker ~registration ~id:observation_id
      | Coordination_asset_demand{registration;consumer;_}->
        Db.asset_demand_creator_finished session.Session.worker ~registration ~consumer
      | _->())
    ~data_directory:(fun config -> Ok config.Db.Config.application_support_directory)
    ~control_topic_count:2
    ~classify_control:(function
      | Client_command (Provide_token { request; _ } | Reject_token request) ->
        Some (Journal_worker.Reply request.control)
      | Client_command (Reconcile_authenticated_user { user_id }) ->
        let key =
          match user_id with
          | None -> "none"
          | Some user -> "user:" ^ user
        in
        Some (Journal_worker.Latest { topic = 1; key; invalidates = Some 0 })
      | _ -> None)
    ~handle_control:(fun session -> function
       | Client_command (Provide_token { request; token }) ->
         Option.iter (fun cache -> Worker_runner.provide_id_token cache request.request token)
           session.Session.token_cache
       | Client_command (Reject_token request) ->
         Option.iter (fun cache -> Worker_runner.reject_id_token cache request.request "host rejected request")
           session.Session.token_cache
       | Client_command (Reconcile_authenticated_user { user_id }) ->
         (* Confirming the restored account does not change graph authority.
            Only the first admitted identity can make this transition: a first
            executed A may hide a coalesced B -> A or signed-out -> A. *)
         let confirms_restored_account =
           not !(session.Session.auth_seen) && session.first_authentication ()
           && match user_id, session.coordination_registration, session.coordination_account with
           | Some user, Some registration, Some account ->
             String.equal user account.user_id
             && Db.coordination_current session.worker ~registration
           | _ -> false
         in
         if not confirms_restored_account then (
           Option.iter (fun id -> session.Session.emit_coordination
             (Coordination_revoked(id,"Authentication authority changed"))) session.coordination_registration;
           session.coordination_registration<-None;
           session.coordination_account<-None;
           Db.revoke_coordination session.worker);
         session.Session.authenticated_user := user_id;
         (* Every admitted changed key revoked the old reply ticket, including
           A -> B -> A coalescing. Preserve that invalidation even when only
           final A reaches the cache. Identical keys never reach this handler. *)
         Option.iter (fun cache ->
           Worker_runner.reconcile_authenticated_user cache ~user_id:None;
           Worker_runner.reconcile_authenticated_user cache ~user_id)
           session.Session.token_cache;
         session.Session.auth_seen := true;
         session.Session.queue_auth user_id
       | _ -> invalid_arg "Only token replies and authentication state are short controls")
    ~init:(fun context config ->
      let sw = Journal_worker.Session_context.switch context in
      let event_sink = ref (fun (_ : Pure.event) -> ()) in
      let graph_scopes = ref (fun () -> []) in
      let asset_diagnostic_sink =
        ref (fun ~scope:_ ~operation:_ ~request_operation:_
                 (_ : Logseq_db_types.Failure_diagnostic.t) -> ()) in

      let authenticated_user = ref None in
      let token_cache =
        if Option.is_some cognito then None else
        Some (Worker_runner.id_token_cache
          ~wall_clock_s:Unix.gettimeofday
          ~monotonic_ns:Mtime_clock.elapsed_ns
          ~request:(fun request ->
            match Journal_worker.Session_context.issue_control context ~topic:0 with
            | None -> failwith "Token control session is stopped or changing account"
            | Some control ->
              Journal_worker.Session_context.emit
                context
                ~topic:auth_topic
                (Need_id_token { request; control })))
      in
      let id_token_provider =
        let acquire (account : Sync.account_scope) =
          match cognito, token_cache with
          | Some owner, _ ->
            await_cognito_token (fun () ->
              Journal_cognito_session.id_token owner ~user_id:(Some account.user_id))
            |> Result.map_error (function
              | Journal_cognito_session.Authentication_required -> "Authentication required."
              | Cancelled -> "ID token request is no longer current."
              | Failure _ -> "ID token is unavailable.")
          | None, Some cache -> Worker_runner.acquire_id_token cache ~account
          | None, None -> assert false
        in
        Sync_runner.id_token_provider
          ~acquire:(fun (account : Sync.account_scope) ->
            if !authenticated_user <> Some account.user_id
            then Error "ID token request is no longer current."
            else (
              let result = acquire account in
              Eio.Fiber.check ();
              if !authenticated_user = Some account.user_id then result
              else Error "ID token request is no longer current."))
          ~invalidate:(fun (account : Sync.account_scope) ~token ->
            match cognito, token_cache with
            | Some owner, _ ->
              Eio_unix.run_in_systhread ~label:"Cognito invalidate" (fun () ->
                Journal_cognito_session.invalidate owner ~user_id:account.user_id ~token)
            | None, Some cache -> Worker_runner.invalidate_id_token cache ~account ~token
            | None, None -> assert false)
      in
      let (Managed_sync { base_url }) = config.Db.Config.target in
      let selected =
        match sync_limits config with
        | Error error -> Error (error_message error)
        | Ok limits ->
          (match Sync.config ~managed_sync_origin:(Uri.of_string base_url) ~limits with
           | Error error -> Error (error_message error)
           | Ok sync_config ->
             (match sync_dependencies dependencies context config id_token_provider with
              | Error error -> Error (sync_dependency_error_message error)
              | Ok runner_dependencies ->
                (match
                   Sync_runner.create ~sw runner_dependencies
                     ~on_asset_diagnostic:(fun ~scope ~operation ~request_operation diagnostic ->
                       !asset_diagnostic_sink ~scope ~operation ~request_operation diagnostic)
                     ~on_asset_progress:(fun ~scope sample ->
                       Journal_worker.Session_context.emit
                         context ~topic:asset_progress_topic (Asset_transfer_progress [ scope, sample ]))
                     ~post:(fun event ->
                     !event_sink (Pure.Sync_event event))
                 with
                 | Error error -> Error (sync_create_error_message error)
                 | Ok runner ->
                   Ok
                     ( sync_config
                     , Worker_runner.sync_runner
                         ~retire_account:(Sync_runner.retire_account runner)
                         ~submit:(Sync_runner.submit runner)
                         ~shutdown:(fun () -> Sync_runner.shutdown runner)
                         () ))))
      in
      match selected with
      | Error message -> Error message
      | Ok (sync_config, selected_sync_runner) ->
        (match
           Worker_runner.runtime
             ~sleep:
               (Eio.Time.sleep
                  (Eio.Stdenv.clock (Journal_worker.Session_context.environment context)))
             ~fork:(fun ~sw task -> Eio.Fiber.fork ~sw task)
         with
         | Error error -> Error (worker_dependency_error_message error)
         | Ok runtime ->
           let pure_config = Pure.config ~worker:config ~sync:sync_config in
           (match
              Worker_runner.dependencies
                ~runtime
                ~config
                ~overlay:dependencies.overlay
                ~sync_runner:selected_sync_runner
                ~publish:(publish context ~graph_scopes:(fun () -> !graph_scopes ()))
            with
            | Error error -> Error (worker_dependency_error_message error)
            | Ok runner_dependencies ->
              (match Db.create ~sw ~config:pure_config ~runner_dependencies with
               | Error (Db.Invalid_create message) -> Error message
               | Ok worker ->
                 event_sink := Db.post worker;
                 (* Include the selected graph even for catalogs saved before
                    multi-graph residency. Sample on the worker domain. *)
                 graph_scopes := (fun () -> Db.graph_scopes worker);
                 asset_diagnostic_sink := Db.report_asset_diagnostic worker;
                 let auth_seen = ref false in
                 let auth_sequence = ref 0
                 and auth_enqueued_sequence = ref 0 in
                 let auth_pending = ref None
                 and auth_wake = Eio.Condition.create () in
                 let queue_auth user_id =
                   incr auth_sequence;
                   auth_pending := Some (!auth_sequence, user_id);
                   Eio.Condition.broadcast auth_wake
                 in
                 (* One in-flight Core event and one coalesced pending state.
                    Db.post may wait for Core capacity, so it belongs to this
                    registered daemon, never the short token coordinator. *)
                 Journal_worker.Session_context.fork_daemon
                   context
                   ~name:"authentication-state"
                   (fun () ->
                      let rec deliver () =
                        let sequence, user_id =
                          Eio.Condition.loop_no_mutex auth_wake (fun () -> !auth_pending)
                        in
                        auth_pending := None;
                        Db.post
                          worker
                          (client_event (Reconcile_authenticated_user { user_id }));
                        auth_enqueued_sequence := max !auth_enqueued_sequence sequence;
                        Eio.Condition.broadcast auth_wake;
                        deliver ()
                      in
                      deliver ());
                 Ok
                   Session.
                     { worker
                     ; application_support_directory = config.Db.Config.application_support_directory
                     ; catalog_source = []
                     ; authorized_graphs = Authorized_graphs.empty
                     ; token_cache
                     ; authenticated_user
                     ; auth_seen
                     ; queue_auth
                     ; auth_sequence
                     ; auth_enqueued_sequence
                     ; auth_wake
                     ; coordination_registration=None
                     ; coordination_account=None
                     ; first_authentication=(fun () ->
                         Journal_worker.Session_context.latest_control_version context ~topic:1 = Some 1)
                     ; coordination_limits=(let limits=Overlay.dependency_limits dependencies.overlay in
                         {response_budget_bytes=min limits.response_budget_bytes
                           (min config.response_budget_bytes Worker_pure_data.maximum_response_bytes);
                          outbox_max_records=limits.outbox_max_records;outbox_max_bytes=limits.outbox_max_bytes;
                          change_max_items=limits.change_max_items;change_max_bytes=limits.change_max_bytes;
                          dispatcher_capacity=limits.dispatcher_capacity;wire_batch_max_bytes=limits.wire_batch_max_bytes})
                     ; emit_observation=(fun signal -> Journal_worker.Session_context.emit context
                         ~topic:observation_topic (Coordination_observations (Rrbvec.singleton signal)))
                     ; emit_coordination=(fun update -> Journal_worker.Session_context.emit context
                         ~topic:coordination_topic (Coordination_updates [update]))
                     }))))
    ~handle:(fun context session request ->
      let resolve (owner:timeline_scope) = List.find_opt (fun (scope:Sync.graph_scope) ->
        scope.account.account_generation=owner.startup.account_generation && scope.graph_id=owner.graph_id
          && scope.graph_generation=owner.graph_generation) (Db.graph_scopes session.worker) in
      let with_import_input_owner ~registration ~(owner:asset_scope) action=
        let timeline:timeline_scope={startup={account_generation=owner.account.account_generation;
          presentation_generation=owner.account.presentation_generation};graph_id=owner.graph_id;graph_generation=owner.graph_generation} in
        match resolve timeline with None->Error "The import source graph session is no longer open."
        |Some scope->
          let authorized()=Db.coordination_current session.worker ~registration && resolve timeline=Some scope
            && scope.account.user_id=owner.account.user_id && Uri.equal scope.account.managed_sync_origin owner.account.managed_sync_origin
            && scope.account.lifecycle_generation=owner.account.lifecycle_generation
            && (not !(session.auth_seen) || !(session.authenticated_user)=Some scope.account.user_id) in
          if not(authorized())then Error "Import source authority retired" else
          Result.bind(action scope authorized)(fun value->if authorized()then Ok value else Error "Import source authority retired") in
      match request with
      | Coordination_prepare_host_change plan->
        if !(session.auth_seen) && !(session.authenticated_user)<>Some plan.owner.user_id
        then Error "The host account authority has retired."
        else Db.prepare_host_change session.worker plan |> Result.map(fun receipt->Coordination_host_prepared receipt)
      | Coordination_confirm_host_change receipt->
        Db.confirm_host_change session.worker receipt |> Result.map(fun consumed->Coordination_host_confirmed(receipt,consumed))
      | Coordination_apply_host_change receipt->
        let plan=Pure.Host_handoff.receipt_request receipt in
        if !(session.auth_seen) && !(session.authenticated_user)<>Some plan.owner.user_id
        then Error "The host account authority has retired."
        else Db.apply_host_change session.worker receipt |> Result.map(fun()->Coordination_host_applied plan.id)
      | Coordination_quiesce_writers{registration;owner;request_id}->
        let timeline:timeline_scope={startup={account_generation=owner.account.account_generation;
          presentation_generation=owner.account.presentation_generation};graph_id=owner.graph_id;graph_generation=owner.graph_generation} in
        (match resolve timeline with
         |Some scope when scope.account.user_id=owner.account.user_id
           && Uri.equal scope.account.managed_sync_origin owner.account.managed_sync_origin
           && scope.account.lifecycle_generation=owner.account.lifecycle_generation
           && (not !(session.auth_seen) || !(session.authenticated_user)=Some scope.account.user_id)->
           Db.quiesce_writers session.worker ~registration ~scope
           |> Result.map(fun()->Coordination_writers_quiesced{registration;owner=scope;request_id})
         |_->Error "The writer fence account or graph owner retired.")
      | Coordination_recover_import_inputs{registration;owner;request_id;after;maximum_items;maximum_bytes}->
        with_import_input_owner ~registration ~owner(fun scope current->
          Db.recover_import_inputs_for_scope session.worker ~scope ~after ~maximum_items ~maximum_bytes ~current
          |> Result.map(fun page->Coordination_import_inputs_recovered{registration;owner=scope;request_id;page}))
      | Coordination_confirm_import_input{registration;owner;request_id;input}->
        with_import_input_owner ~registration ~owner(fun scope current->
          Db.confirm_import_input_for_scope session.worker ~scope ~input ~current
          |> Result.map(fun input->Coordination_import_input_confirmed{registration;owner=scope;request_id;input}))
      | Coordination_acknowledge_import_input{registration;owner;request_id;input;prepared}->
        with_import_input_owner ~registration ~owner(fun scope current->
          Db.acknowledge_import_input_for_scope session.worker ~scope ~input ~prepared ~current
          |> Result.map(fun()->Coordination_import_input_acknowledged{registration;owner=scope;request_id}))
      | Coordination_import{registration;owner;request_id;source}->
        let timeline:timeline_scope={startup={account_generation=owner.account.account_generation;
          presentation_generation=owner.account.presentation_generation};graph_id=owner.graph_id;graph_generation=owner.graph_generation} in
        (match resolve timeline with
         |None->Error "The import graph session is no longer open."
         |Some scope->
           let authorized()=Db.coordination_current session.worker ~registration
             && resolve timeline=Some scope
             && scope.account.user_id=owner.account.user_id
             && Uri.equal scope.account.managed_sync_origin owner.account.managed_sync_origin
             && scope.account.lifecycle_generation=owner.account.lifecycle_generation
             && (not !(session.auth_seen) || !(session.authenticated_user)=Some scope.account.user_id) in
           if not(authorized()) then Error "The import registration or account authority retired." else
           Ok(Coordination_imported{registration;owner=scope;request_id;
             result=Db.import_asset ~scope ~current:authorized session.worker ~graph_generation:scope.graph_generation source}))
      | Coordination_finalize_asset_demand{registration;owner;request_id;consumer}->
        if not(typed_asset_consumer_owner registration owner consumer) then Error "Asset finalization owner mismatch" else
        Db.finalize_coordinated_asset_demand session.worker ~registration ~scope:owner ~consumer
        |> Result.map(fun()->Coordination_asset_demand_finalized{registration;owner;request_id;consumer})
      | Coordination_finalize_observation{registration;owner;observation_id}->
        Db.finalize_observation session.worker ~registration ~id:observation_id ~owner
        |> Result.map(fun()->Coordination_observation_finalized{registration;owner;observation_id})
      | Coordination_asset_demand{registration;owner;request_id;consumer;priority;assets}->
        (match resolve owner with
         | None->Error "The asset demand graph session is not open."
         | Some scope when not(typed_asset_consumer_owner registration scope consumer)->Error "The asset demand namespace does not match its owner."
         | Some scope when !(session.auth_seen) && !(session.authenticated_user)<>Some scope.account.user_id->Error "The asset account is no longer current."
         | Some scope->Db.replace_coordinated_asset_demand session.worker ~registration ~scope ~consumer ~priority ~assets
           |> Result.map(fun()->Coordination_asset_demand_accepted{request_id}))
      | Coordination_release_asset_demand{registration;owner;request_id;consumer}->
        if not(typed_asset_consumer_owner registration owner consumer) then Error "The asset cleanup namespace does not match its owner." else
        Db.release_coordinated_asset_demand session.worker ~registration ~scope:owner ~consumer
        |> Result.map(fun()->Coordination_asset_demand_released{registration;owner;request_id;consumer})
      | Coordination_observe { registration; owner; observation_id; request_id; read }
        ->
        (match resolve owner with
         | None -> Error "Observation graph session is not open"
         | Some scope ->
           let current () =
             Db.coordination_current session.worker ~registration
             && resolve owner = Some scope
             && ((not !(session.auth_seen))
                 || !(session.authenticated_user) = Some scope.account.user_id)
             &&
             match Db.graph_state_for_scope session.worker ~scope with
             | Some { phase = Db.Graph_open; _ } -> true
             | _ -> false
           in
           Db.register_observation
             session.worker
             ~registration
             ~id:observation_id
             ~scope
             ~read
             ~current
             ~notify:(fun ~epoch ->
               session.emit_observation
                 (Observation_invalidated
                    { registration_id = registration; owner; observation_id; epoch }))
           |> Result.map (fun (epoch, answer) ->
             Coordination_observed { registration; owner; observation_id; request_id; epoch; answer }))
      | Coordination_refresh_observation { registration; owner; observation_id; request_id }
        ->
        (match resolve owner with
         | None -> Error "Observation graph session is not open"
         | Some scope ->
           Db.refresh_observation
             session.worker
             ~registration
             ~id:observation_id
             ~scope
           |> Result.map (fun (epoch, answer) ->
             Coordination_observed { registration; owner; observation_id; request_id; epoch; answer }))
      | Coordination_release_observation { registration; owner; observation_id } ->
        let result=match Db.observation_scope session.worker ~registration ~id:observation_id with
        | Some scope when scope.graph_id=owner.graph_id && scope.graph_generation=owner.graph_generation
            && scope.account.account_generation=owner.startup.account_generation ->
          Db.release_observation session.worker ~registration ~id:observation_id ~scope
        | Some _ -> Error "Observation cleanup owner mismatch"
        | None -> Db.release_unallocated_observation session.worker ~registration ~id:observation_id ~owner in
        Result.map (fun () -> Coordination_observation_released {registration;owner;observation_id}) result
      | Register_coordination registration ->
        let baseline snapshot={registration;baseline=snapshot;limits=session.Session.coordination_limits;
          authority_user=(if !(session.auth_seen) then Some !(session.authenticated_user) else None)} in
        (match Db.register_coordination session.worker ~registration
          ~notify:(fun snapshot ->
            if session.coordination_registration=Some registration then
              session.coordination_account<-snapshot.state.sync.account;
            session.emit_coordination (Coordination_snapshot(baseline snapshot))) with
         | Error message -> Error message
         | Ok snapshot ->
           (match session.coordination_registration with
            | Some id when id<>registration -> session.emit_coordination
              (Coordination_revoked(id,"Coordination binding replaced"))
            | _ -> ());
           session.coordination_registration<-Some registration;
           session.coordination_account<-snapshot.state.sync.account;
           Ok(Coordination_registered(baseline snapshot)))
      | Release_coordination registration ->
        Result.map(fun()->
          (match session.coordination_registration with
           | Some id when id<=registration ->
             session.coordination_registration<-None;
             session.coordination_account<-None
           | _ -> ());
          Coordination_released registration)(Db.release_coordination session.worker ~registration)
      | Coordination_query {registration;owner;request_id;read} ->
        let Read.Read_query(budget,query)=read in
        let source=Read.For_worker.read_budget_owner budget in
        if Read.For_worker.binding_serial(Read.For_worker.session_binding source)<>registration
           || not(Read.matches_scope source owner)
        then Error "The query belongs to another coordination session"
        else if not(Db.coordination_current session.worker ~registration) then
          Ok(Coordination_query_revoked{registration;owner;request_id})
        else (match resolve owner with
          |None->Error "The graph session is no longer open."
          |Some scope->
            let authorized ()=Db.coordination_current session.worker ~registration && resolve owner=Some scope
              && (not !(session.auth_seen) || !(session.authenticated_user)=Some scope.account.user_id) in
            if not(authorized()) then Error "Coordination account authority changed" else
            (match Read.validate_query source budget query with
             |Error _->Error "Invalid coordination query"
             |Ok()->let answer=Db.read_for_scope session.worker ~scope read in
               if authorized() then Ok(Coordination_queried{registration;owner;request_id;answer})
               else if not(Db.coordination_current session.worker ~registration) then
                 Ok(Coordination_query_revoked{registration;owner;request_id})
               else Error "The graph session is no longer open."))
      | Coordination_acknowledge_changes {registration;owner;request_id;batch} ->
        (match resolve owner with
         |None->Error "The graph session is no longer open."
         |Some scope->
           let authorized ()=Db.coordination_current session.worker ~registration && resolve owner=Some scope
             && (not !(session.auth_seen) || !(session.authenticated_user)=Some scope.account.user_id) in
           if not(authorized()) then Error "Coordination account authority changed" else
           let result=Db.acknowledge_change_batch session.worker ~registration ~scope ~batch ~current:authorized in
           if authorized() then Ok(Coordination_changes_acknowledged{registration;owner;request_id;result})
           else Error "Coordination binding retired")
      | Coordination_mutation {registration;owner;request_id;intent} ->
        let current ()=Db.coordination_current session.worker ~registration in
        if not(current ()) then Error "Coordination binding retired"
        else (match resolve owner with
          | None -> Error "The graph session is no longer open."
          | Some scope ->
            let authorized ()=current () && resolve owner=Some scope &&
              (not !(session.auth_seen) || !(session.authenticated_user)=Some scope.account.user_id) &&
              (match Db.graph_state_for_scope session.worker ~scope with
               | Some {phase=Db.Graph_open;graph_id=Some id;generation;_} ->
                 id=scope.graph_id && generation=scope.graph_generation
               | _ -> false) in
            if not(authorized ()) then Error "Coordination account authority changed" else
            let response=Db.durable_mutation_for_scope session.worker ~scope ~intent
              ~current:authorized in
            if authorized () then Ok(Coordination_mutation_result{request_id;outcome=response}) else Error "Coordination binding retired")
      | Coordination_confirm {registration;owner;presentation;request_id;intent;original;read} ->
        (match resolve owner with
         | None -> Error "The graph session is no longer open."
         | Some scope ->
           let current ()=Db.coordination_presentation_current session.worker ~registration ~presentation ~owner &&
             resolve owner=Some scope &&
             (not !(session.auth_seen) || !(session.authenticated_user)=Some scope.account.user_id) in
           if not(current ()) then Error "The confirmation presentation retired."
           else
             let response=Db.confirm_mutation_for_scope session.worker ~scope ~read
               ~intent ~original ~current in
             if current () then Ok(Coordination_confirmed{registration;owner;presentation;request_id;answer=response})
             else Error "The confirmation presentation retired.")
      | Coordination_recover_mutations {registration;owner;request_id;after;maximum_items;maximum_bytes} ->
        (match resolve owner with
         | None -> Error "The graph session is no longer open."
         | Some scope ->
           let current ()=Db.coordination_current session.worker ~registration && resolve owner=Some scope &&
             (not !(session.auth_seen) || !(session.authenticated_user)=Some scope.account.user_id) in
           if not(current()) then Error "Durable recovery authority retired"
           else if maximum_bytes>Logseq_db_worker_contract.Worker_pure_mutation.maximum_recovery_bytes
           then Error "Invalid durable recovery byte budget"
           else Result.bind(Db.recover_mutations_for_scope session.worker ~scope ~after
             ~maximum_items ~maximum_bytes ~current)(fun page->
             if current() then Ok(Coordination_mutations_recovered{request_id;page})
             else Error "Durable recovery authority retired"))
      | Coordination_acknowledge_mutation {registration;owner;presentation;request_id;intent;original} ->
        (match resolve owner with
         | None -> Error "The graph session is no longer open."
         | Some scope ->
           let current ()=Db.coordination_presentation_current session.worker ~registration ~presentation ~owner &&
             resolve owner=Some scope &&
             (not !(session.auth_seen) || !(session.authenticated_user)=Some scope.account.user_id) in
           if not(current()) then Error "Durable acknowledgement presentation retired"
           else Result.bind(Db.acknowledge_mutation_for_scope session.worker ~scope ~intent ~original ~current)(fun()->
             if current() then Ok(Coordination_mutation_acknowledged{request_id})
             else Error "Durable acknowledgement presentation retired"))
      | Get_graph_state_at owner ->
        (match Option.bind (resolve owner) (fun scope->Db.graph_state_for_scope session.worker ~scope) with
         | Some state -> Ok (Graph_state state) | None -> Error "The graph session is no longer open.")
      | Get_timeline_unread {scope; from_day; through_day; since_ms; tags; statuses} ->
        let auth = !(session.auth_sequence) in
        let presentation = (Db.view session.worker).sync.snapshot.startup.presentation_generation in
        let current () =
          let snapshot = (Db.view session.worker).sync.snapshot in
          snapshot.selected_graph = Some scope.graph_id
          && snapshot.startup.presentation_generation = presentation
          && auth = !(session.auth_sequence)
          && (not !(session.auth_seen) || !(session.authenticated_user) = Some scope.account.user_id)
          && match Db.graph_state_for_scope session.worker ~scope with
             | Some {phase=Graph_open; _} -> true
             | _ -> false in
        let retired = Error "The unread timeline graph session is no longer current." in
        if not (current ()) then retired else
        let result = read_timeline_unread context session.worker ~limits:session.coordination_limits
          ~scope ~from_day ~through_day ~since_ms ~tags ~statuses in
        if current () then result else retired
      | Import_asset_at (owner,source) ->
        (match resolve owner with Some scope ->
           let current()=resolve owner=Some scope && (not !(session.auth_seen) || !(session.authenticated_user)=Some scope.account.user_id) in
           if not(current()) then Error "The import account authority retired." else
           Ok (Asset_imported (Db.import_asset ~scope ~current session.worker ~graph_generation:scope.graph_generation source))
         | None -> Error "The graph session is no longer open.")
      | Asset_command_at (_,command) when reserved_asset_command command->Error "Use the typed asset coordination entry."
      | Asset_command_at (owner,command) ->
        (match resolve owner with
         | None -> Error "The graph session is no longer open."
         | Some scope ->
           let event=match command with
             | Retry_upload operation -> Pure.Upload_requested_for_scope (scope,operation,Logseq_db_worker_pure_reducer.Asset_upload.Retry)
             | Replace_asset_demand {consumer;priority;assets} -> Pure.Asset_requested_for_scope (scope,Logseq_sync_pure_reducer.Asset_transfer.Replace {consumer;priority;assets})
             | Release_asset_demand consumer -> Pure.Asset_requested_for_scope (scope,Release consumer)
             | Retry_asset asset -> Pure.Asset_requested_for_scope (scope,Retry asset) in
           Db.post session.worker event;Ok Client_command_completed)
      | Delete_local_copy request ->
        Eio.Condition.loop_no_mutex session.auth_wake (fun () ->
          if !(session.auth_enqueued_sequence) >= !(session.auth_sequence) then Some () else None);
        Ok (Local_copy_deleted (request,
          Db.delete_local_copy session.worker ~account_generation:request.account_generation
            ~graph_id:request.graph_id))
      | Inspect_local_copy request ->
        let snapshot = (Db.view session.worker).sync.snapshot in
        if session.catalog_source != snapshot.catalog then (
          session.catalog_source <- snapshot.catalog;
          session.authorized_graphs <- List.fold_left (fun ids (graph : Sync.graph) ->
            Authorized_graphs.add (Logseq_db_types.Graph_types.Uuid.to_string graph.graph_id) ids)
              Authorized_graphs.empty snapshot.catalog);
        let result =
          if not snapshot.startup.authenticated
             || request.account_generation <> snapshot.startup.account_generation
             || not (Authorized_graphs.mem (Logseq_db_types.Graph_types.Uuid.to_string request.graph_id) session.authorized_graphs)
          then Error "The graph account is no longer current."
          else
            let path = Filename.concat session.application_support_directory
              ("logseq-db-worker/synced-graphs/" ^ Logseq_db_types.Graph_types.Uuid.to_string request.graph_id) in
            (match Unix.lstat path with
             | { st_kind = Unix.S_DIR; _ } -> Ok Downloaded
             | _ -> Error "Unable to check the local copy. Try again."
             | exception Unix.Unix_error (Unix.ENOENT, _, _) -> Ok Not_downloaded
             | exception _ -> Error "Unable to check the local copy. Try again.")
        in
        Ok (Local_copy_inspected (request, result))
      | Import_asset { graph_generation; source } ->
        Ok (Asset_imported (Db.import_asset session.worker ~graph_generation source))
      | Get_graph_state -> Ok (Graph_state (Db.graph_state session.worker))
      | Asset_command {command;_} when reserved_asset_command command->Error "Use the typed asset coordination entry."
      | Asset_command { graph_generation; command } ->
        let event =
          match command with
          | Retry_upload operation ->
            Pure.Upload_requested
              { graph_generation
              ; operation
              ; event = Logseq_db_worker_pure_reducer.Asset_upload.Retry
              }
          | Replace_asset_demand { consumer; priority; assets } ->
            Pure.Asset_requested
              { graph_generation
              ; event =
                  Logseq_sync_pure_reducer.Asset_transfer.Replace
                    { consumer; priority; assets }
              }
          | Release_asset_demand consumer ->
            Pure.Asset_requested { graph_generation; event = Release consumer }
          | Retry_asset asset ->
            Pure.Asset_requested { graph_generation; event = Retry asset }
        in
        Db.post session.worker event;
        Ok Client_command_completed
      | Acquire_imported_file { scope; operation } ->
        Eio.Cancel.protect(fun()->Ok (Asset_file (Db.retain_imported_file session.worker ~scope ~operation)))
      | Acquire_asset_file { scope; handle } ->
        Eio.Cancel.protect(fun()->Ok (Asset_file (Db.retain_asset_file session.worker ~scope ~handle)))
      | Release_asset_file { scope; handle } ->
        Result.map(fun()->Client_command_completed)
          (Db.release_asset_file_checked session.worker ~scope ~handle)
      | Client_command (Provide_token { request; token }) ->
        Option.iter (fun cache -> Worker_runner.provide_id_token cache request.request token)
          session.token_cache;
        Ok Client_command_completed
      | Client_command (Reject_token request) ->
        Option.iter (fun cache -> Worker_runner.reject_id_token cache request.request "host rejected request")
          session.token_cache;
        Ok Client_command_completed
      | Client_command (Reconcile_authenticated_user _) ->
        (* Latest controls may coalesce an identical user even after local startup
           closed the network gate. An admitted fresh verification must still
           reach Core. Reassert the latest observed SDK identity, never the
           possibly superseded value carried by an old admitted request. *)
        if !(session.auth_seen) then session.queue_auth !(session.authenticated_user);
        Eio.Condition.loop_no_mutex session.auth_wake (fun () ->
          if !(session.auth_enqueued_sequence) >= !(session.auth_sequence)
          then Some ()
          else None);
        Ok Client_command_completed
      | Client_command (Restore_local_account { user_id }) ->
        Db.post session.worker (client_event (Restore_local_account { user_id }));
        (* Local restoration may arrive after the SDK authentication event.
           Reassert the observed SDK state after restoration's ordered post. *)
        if !(session.auth_seen) then session.queue_auth !(session.authenticated_user);
        Ok Client_command_completed
      | Client_command (Delete_local_cache _) ->
        Error "Local deletion requires an account-scoped request."
      | Client_command command ->
        (match command with Submit_e2ee_password _ -> unlock_queue_log context | _ -> ());
        Db.post session.worker (client_event command);
        Ok Client_command_completed
      )
    ~shutdown:(fun session ->
      Option.iter Worker_runner.shutdown_id_token_cache session.token_cache;
      Db.shutdown session.worker)
    ()
;;

(* Injected services without an owner support existing host challenge fixtures. *)
let create ~dependencies = build_service ~dependencies ()
let create_with_cognito ~dependencies owner = build_service ~dependencies ~cognito:owner ()
let service_with_cognito owner = create_with_cognito ~dependencies:(production_dependencies ()) owner
let service = service_with_cognito Journal_cognito_session.production

let answer_token client request answer =
  let command =
    match answer with
    | Ok token when String.length token <= 1_048_576 -> Provide_token { request; token }
    | Ok _ | Error _ -> Reject_token request
  in
  Journal_worker.send_control client (Client_command command)
;;
