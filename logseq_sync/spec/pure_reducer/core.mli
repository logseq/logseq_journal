(** {1 TLDR}

    Own pure account, graph and synchronization policy. The host owns {!t}.
    The [Stm_spec.S] reducer validates construction with {!initial}.
    {!step} returns a {!transition} whose
    [next] must be installed before interpreting ordered [effects]. [Run] goes
    to the Sync runner, [Delegate] to the Worker and [Publish] to observers.
    Actual I/O, persistence and callback posting remain with those interpreters.
    {!state} exposes startup, unlock, resident graph, network and failure facts.

    The runner GADT and dependent event families appear below. Primary excerpts:
    {[
      val initial : config -> (t, create_error) result
      val step : t -> event -> transition
      val state : t -> state
      val scope_for_graph : t -> graph_id:graph_id -> graph_scope option
    ]}
    Execution, presentation and lifecycle generations are separate. Cancellation
    or [Shutdown] is not rollback or a physical join; exact cleanup completions
    and [Websocket_retired] acknowledge their actual retained owners. *)

(** {1 Minimal usage example}

    The caller supplies validated [config], input [event] and [interpret], which
    dispatches Run/Delegate/Publish to their existing owners:
    {[
      match initial config with
      | Error error -> Error error
      | Ok first ->
        let reducer = ref first in
        let transition = step !reducer event in
        reducer := transition.next;
        List.iter interpret transition.effects;
        Ok reducer
    ]}
    Interpreters queue typed completions for later serialized turns rather than
    recursively calling [step]. On retirement feed [Shutdown] and interpret its
    effects, while keeping the real I/O and callback owners alive to finish cleanup. *)

(** {1 Construction and validation} *)

type limits
type config
type config_error = Invalid_config of string

val limits
  :  maximum_response_bytes:int
  -> maximum_artifact_bytes:int
  -> submission_batch_size:int
  -> (limits, config_error) result

(** Set the authoritative WebSocket input bound independently of the response bound.
    {!limits} uses [maximum_response_bytes] for both. *)
val limits_with_websocket_downlink
  :  maximum_response_bytes:int
  -> maximum_websocket_downlink_bytes:int
  -> maximum_artifact_bytes:int
  -> submission_batch_size:int
  -> (limits, config_error) result

val config : managed_sync_origin:Uri.t -> limits:limits -> (config, config_error) result

(** {1 Capability details} *)

type graph_id = Logseq_db_types.Graph_types.Uuid.t
type graph = Logseq_db_types.Managed_graph.t
type account_generation = int
type graph_generation = int
type connection_generation = int
type presentation_generation = int
type lifecycle_generation = int64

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

type local_unavailability =
  | No_local_account
  | Local_catalog_unavailable
  | Local_mirror_unavailable
  | Local_key_unavailable
  | Local_restore_failed

type local_access =
  | Local_pending
  | Local_available
  | Local_unavailable of local_unavailability

type startup_network_phase =
  | Local_only
  | Online_after_timeline
  | Online_by_user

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
  ; account_generation : account_generation
  ; graph_generation : graph_generation
  ; presentation_generation : presentation_generation
  }

(** Cleanup of an authorized, non-current graph's local copy. The host must
    obtain explicit confirmation that unsynchronized content will be discarded.
    The selected graph and catalog entry are retained. Completion or failure
    releases the deletion flight so selection and retry remain available. *)
type local_deletion_stage =
  | Closing_graph
  | Deleting_mirror
  | Clearing_selection

type local_deletion =
  | Deletion_in_progress of local_deletion_stage
  | Deletion_failed of local_deletion_stage

(** Evidence is created by Core's package/crypto/attachment owners, never from
    UI booleans. Phases are projections; Core rechecks identity and current scope. *)
type unlock_challenge
type unlock_submission
type unlock_attached

type unlock_recovery =
  | Retry_password of unlock_challenge * string
  | Retry_preparation of string

type unlock_phase =
  | Unlock_inactive
  | Unlock_challenge of unlock_challenge
  | Unlock_running of unlock_submission
  | Unlock_bootstrapping of unlock_submission
  | Unlock_presentable of unlock_attached
  | Unlock_failed of unlock_recovery
  | Unlock_cancelled of unlock_submission

val unlock_challenge : unlock_phase -> unlock_challenge option
val equal_unlock_challenge : unlock_challenge -> unlock_challenge -> bool
val unlock_submission_challenge : unlock_submission -> unlock_challenge
val equal_unlock_submission : unlock_submission -> unlock_submission -> bool
val unlock_attached_submission : unlock_attached -> unlock_submission

(** Presentation only: retry eligibility is still determined by the original outcome.
    Unknown and security failures require attention even when transport retries them. *)
type error_attention = Transient_connection | Requires_attention

type snapshot =
  { sync_phase : sync_phase
  ; catalog : graph list
  ; selected_graph : graph_id option
  ; resident_graphs : graph_id list
  ; applied_server_t : Logseq_db_types.Server_cursor.t option
  ; timeline_presentation_pending : bool
  ; unlock : unlock_phase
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

type bootstrap_progress =
  { graph_id : graph_id
  ; received_bytes : int64
  ; total_bytes : int64 option
  }

type invalidation =
  { basis : int64
  ; changed_uuids : graph_id list
  ; changed_uuids_truncated : bool
  }

(** {1 Lifecycle and recovery}

    Core allocates execution generations and effect tickets for current owners;
    runners hold the original tickets and return matching completions. Scope data
    is not authority by itself. Account replacement, graph retirement and lifecycle
    changes invalidate ordinary work; retained cleanup owners still require exact
    acknowledgements. Process-local tickets are not restart recovery evidence. *)

type account_scope =
  { managed_sync_origin : Uri.t
  ; user_id : string
  ; account_generation : account_generation
  ; presentation_generation : presentation_generation
  ; lifecycle_generation : lifecycle_generation
  }

type graph_scope =
  { account : account_scope
  ; graph_id : graph_id
  ; graph_generation : graph_generation
  }

(** Execution admission gate owned by a pending host handoff. It grants no
    deletion authority. Release is exact-ID and cannot unfreeze a later round. *)
type host_fence_target=One_graph of graph_id|All_graphs
type host_fence={id:Logseq_db_types.Graph_types.Uuid.t;owner:account_scope;
  target:host_fence_target;captured_scopes:graph_scope Rrbvec.t;previous:Logseq_db_types.Graph_types.Uuid.t option}

type connection_scope =
  { graph : graph_scope
  ; connection_generation : connection_generation
  }

type effect_scope =
  { account_generation : account_generation option
  ; graph_generation : graph_generation option
  ; connection_generation : connection_generation option
  ; presentation_generation : presentation_generation option
  ; lifecycle_generation : lifecycle_generation option
  }

type effect_id

type crypto_failure_kind =
  | Invalid_key_material
  | Crypto_provider_unavailable

type effect_error =
  | Effect_failed of string
  | Crypto_failed of crypto_failure_kind * string

type graph_key_handle
type snapshot_download
type staged_artifact
type catalog_cache

val graph_key_handle : id:string -> scope:graph_scope -> graph_key_handle
val graph_key_handle_id : graph_key_handle -> string
val graph_key_handle_scope : graph_key_handle -> graph_scope

(** The download producer must carry the exact admitted request. This receipt
    binds its artifact to the metadata attempt; Core also checks identity/current
    scope on completion. Disk/stream validation remains the producer's job. *)
val stage_snapshot_download
  : snapshot_download -> path:string -> expected_rows:int -> (staged_artifact, string) result

val snapshot_download_scope : snapshot_download -> graph_scope
val snapshot_download_uri : snapshot_download -> Uri.t
val snapshot_download_expected_bytes : snapshot_download -> int64 option
val snapshot_download_maximum_bytes : snapshot_download -> int

val staged_artifact_path : staged_artifact -> string
val staged_artifact_expected_rows : staged_artifact -> int
val unlock_challenge_scope : unlock_challenge -> graph_scope
val unlock_attached_scope : unlock_attached -> graph_scope

val effect_scope_of_account : account_scope -> effect_scope
val effect_scope_of_graph : graph_scope -> effect_scope

val catalog_cache
  :  user_id:string
  -> graphs:graph list
  -> selected_graph:graph_id option
  -> catalog_cache

val catalog_cache_user_id : catalog_cache -> string
val catalog_cache_graphs : catalog_cache -> graph list
val catalog_cache_selected_graph : catalog_cache -> graph_id option
val encode_catalog_cache : catalog_cache -> string
val decode_catalog_cache : string -> (catalog_cache, string) result

(** {2 Protected values and assets} *)

type encryption_batch =
  { scope : graph_scope
  ; key : graph_key_handle
  ; plaintexts : string list
  }

type encrypted_values = (string * string) list

type decryption_batch =
  { scope : graph_scope
  ; key : graph_key_handle
  ; protected_values : (string * string) list
  }

type decrypted_values = string list
type snapshot_baseline = Logseq_db_types.Server_cursor.t
type snapshot_metadata

val decode_snapshot_metadata : string -> (snapshot_metadata, string) result

type graph_key_request =
  { scope : graph_scope
  ; encrypted_graph_key : string
  }

type private_key_unlock =
  { scope : account_scope
  ; password : string
  ; private_key_package : string
  }

type asset_context =
  { scope : graph_scope
  ; encrypted : bool
  ; key : graph_key_handle option
  }

(** A transaction identity, never the target graph UUID. *)
type retirement_id = Logseq_db_types.Graph_types.Retirement_id.t
val retirement_id_of_string : string -> (retirement_id, string) result
val retirement_id_to_string : retirement_id -> string

(** A scoped reference to one durable, exclusive retired asset namespace.
    Construction grants no access; execution validates the producer journal. *)
type asset_deletion
val asset_deletion_reference : scope:graph_scope -> retirement:retirement_id -> asset_deletion
val asset_deletion_scope : asset_deletion -> graph_scope
val asset_deletion_retirement : asset_deletion -> retirement_id

(** Business inputs carry identities and resource references, never asset bytes. *)
type asset_action =
  | Check_asset_cache of graph_id * Logseq_db_types.Asset_descriptor.version
  | Fetch_asset of
      { asset : graph_id
      ; version : Logseq_db_types.Asset_descriptor.version
      ; maximum_plaintext_bytes : int
      }
  | Stage_asset_file of
      { operation : graph_id
      ; file_type : string
      ; source_file : string
      }
  | Put_asset_file of
      { asset : graph_id
      ; version : Logseq_db_types.Asset_descriptor.version
      ; file : string
      ; maximum_plaintext_bytes : int
      }
  | Publish_staged_asset of
      { asset : Logseq_db_types.Graph_types.Uuid.t
      ; version : Logseq_db_types.Asset_descriptor.version
      ; file : string
      }
  | Retain_asset_file of string
  | Retain_staged_file of string
  | Release_asset_file of string
  | Release_staged_file of string
  | Prune_asset_staging of string list
  (** Join already admitted actual asset I/O tasks and their callback posting.
      This read-only barrier neither closes caches nor grants a host permit. *)
  | Await_asset_operations
  (** Checked scope close preserves retained handles and failed physical cleanup
      on error. The caller releases its original handles and retries; cancellation
      or scope retirement does not stand in for a physical release ACK. *)
  | Close_asset_scope
  (** Cancels every target generation and waits for operations/native leases.
      New target work remains blocked until its terminal action; lease release
      remains available. Preparing retires files without unlinking their bytes.
      The worker journals the mirror identity and frozen upload intents first. *)
  | Prepare_graph_asset_deletion of retirement_id
  (** Collects only this captured namespace. Both terminal actions are replayable;
      committed work is never restored, and a replacement cache is never swept. *)
  | Commit_graph_asset_deletion of asset_deletion
  | Cancel_graph_asset_deletion of asset_deletion
  | Delete_account_assets
  | Asset_retry_after of float
  | Cancel_asset_operation of string

type asset_failure =
  | Asset_network
  | Asset_not_found
  | Asset_checksum_mismatch
  | Asset_authentication
  | Asset_locked
  | Asset_storage_full
  | Asset_missing_source
  | Asset_size_rejected
  | Asset_revoked_access
  | Asset_cancelled
  | Asset_invalid_content of string
  | Asset_with_cause of asset_failure * Logseq_db_types.Failure_diagnostic.t

(** Preserve the retry category independently of bounded diagnostic context. *)
val asset_failure_kind : asset_failure -> asset_failure
val asset_failure_cause : asset_failure -> Logseq_db_types.Failure_diagnostic.t option
val asset_failure_with_cause : asset_failure -> Logseq_db_types.Failure_diagnostic.t -> asset_failure

type asset_value =
  | Asset_unit
  | Asset_cached of string option
  | Asset_downloaded of string
  | Asset_staged of
      { file : string
      ; checksum : string
      ; size : int64
      }
  | Asset_retained of (string * string) option
  | Asset_deletion_prepared of asset_deletion
  | Asset_pruned of int
  | Asset_retry_elapsed

type asset_result = (asset_value, asset_failure) result

type asset_request =
  { scope : graph_scope
  ; operation : string
  ; action : asset_action
  }

type asset_io_request =
  { context : asset_context
  ; operation : string
  ; action : asset_action
  }

type asset_ticket

type _ asset_cleanup_io =
  | Release_file : string -> [ `File_released ] asset_cleanup_io
  | Release_stage : string -> [ `Stage_released ] asset_cleanup_io
  | Close_scope : [ `Scope_closed ] asset_cleanup_io
  | Await_operations : [ `Operations_awaited ] asset_cleanup_io

type _ asset_cleanup_ack =
  | File_released : [ `File_released ] asset_cleanup_ack
  | Stage_released : [ `Stage_released ] asset_cleanup_ack
  | Scope_closed : [ `Scope_closed ] asset_cleanup_ack
  | Operations_awaited : [ `Operations_awaited ] asset_cleanup_ack

type 'a asset_cleanup_result = ('a asset_cleanup_ack, asset_failure) result

(** Core issues a scope- and operation-bound ticket. Complete it once with the
    matching ACK after physical execution, or with the execution failure. *)
type 'a asset_cleanup_ticket

val asset_cleanup_request : 'a asset_cleanup_ticket -> asset_io_request
val asset_cleanup_io : 'a asset_cleanup_ticket -> 'a asset_cleanup_io

val asset_ticket_id : asset_ticket -> string

type asset_output =
  { request : asset_request
  ; result : asset_result
  }

type protected_action =
  | Encrypt_values of graph_key_handle * string list
  | Decrypt_value of graph_key_handle * string

type protected_request =
  { protected_operation : string
  ; protected_scope : graph_scope
  ; protected_action : protected_action
  }

type protected_value =
  | Encrypted_values of (string * string) list
  | Decrypted_value of string

type protected_result = (protected_value, effect_error) result

type protected_output =
  { protected_request : protected_request
  ; protected_result : protected_result
  }

type protected_ticket

val protected_ticket_id : protected_ticket -> string

(** {2 Runner requests and completions} *)

type _ runner_request =
  | Load_catalog : account_scope -> catalog_cache option runner_request
  | Save_catalog :
      { account : account_scope
      ; cache : catalog_cache
      }
      -> unit runner_request
  | Fetch_catalog : account_scope -> graph list runner_request
  | Fetch_snapshot_baseline : graph_scope -> snapshot_baseline runner_request
  | Fetch_snapshot_metadata : graph_scope -> snapshot_metadata runner_request
  | Download_snapshot : snapshot_download -> staged_artifact runner_request
  | Fetch_e2ee_graph_key : graph_scope -> string runner_request
  | Fetch_e2ee_user_keys : account_scope -> string runner_request
  | Load_and_unlock_graph_key : graph_scope -> graph_key_handle runner_request
  | Fetch_and_unlock_graph_key : graph_key_request -> graph_key_handle runner_request
  | Unlock_private_key : private_key_unlock -> unit runner_request
  | Delete_account_secrets : account_scope -> unit runner_request
  | Encrypt_protected_values : encryption_batch -> encrypted_values runner_request
  | Decrypt_protected_values : decryption_batch -> decrypted_values runner_request

type 'a effect_ticket

val effect_ticket_id : 'a effect_ticket -> effect_id
val effect_ticket_scope : 'a effect_ticket -> effect_scope
val effect_id_to_string : effect_id -> string

type websocket_request =
  { scope : connection_scope
  ; uri : Uri.t
  }

type websocket_send =
  { scope : connection_scope
  ; message : Sync_protocol.Client.message
  }

(** Only recoverable peer closure or transport failure is eligible for retry.
    Local closure, authentication rejection and protocol failure do not retry. *)
type websocket_termination =
  | Recoverable_close of { message : string option; attention : error_attention }
  | Local_close
  | Authentication_failure of string
  | Protocol_failure of string

type timer_id

type timer_request =
  { id : timer_id
  ; scope : effect_scope
  ; delay_seconds : float
  }

type runner_effect = private
  (* Snapshot actual I/O owners before fork; wait off the serial consumer and
      report after their physical task and callback posting finish. No host,
      filesystem or data-admission permission is granted. *)
  | Await_io of int64 * effect_scope
  | Asset_io of asset_ticket * asset_io_request
  | Asset_cleanup_io : 'a asset_cleanup_ticket -> runner_effect
  | Protected_io of protected_ticket * protected_request
  | Request : 'a effect_ticket * 'a runner_request -> runner_effect
  | Start_websocket of websocket_request
  | Send_websocket of websocket_send
  (** Cancel setup or close the exact owner, join its I/O and callback fibers,
      then emit [Websocket_retired]. Duplicate requests are idempotent. *)
  | Close_websocket of connection_scope
  | Schedule_timer of timer_request
  | Cancel_effects of effect_scope
  | Cancel_network_effects of effect_scope

type runner_completion =
  | Asset_completion of asset_ticket * asset_result
  | Asset_cleanup_completion : 'a asset_cleanup_ticket * 'a asset_cleanup_result -> runner_completion
  | Protected_completion of protected_ticket * protected_result
  | Completion : 'a effect_ticket * ('a, effect_error) result -> runner_completion

val runner_effect_scope : runner_effect -> effect_scope
val equal_runner_effect : runner_effect -> runner_effect -> bool
val runner_effect_diagnostic : runner_effect -> string

(** {2 Worker delegation} *)

type mirror_request =
  { graph : graph
  ; scope : graph_scope
  }

(** Constructed only by Core after matching the active attempt and its artifact.
    Consumers cannot replace its graph scope, metadata cursor or key independently. *)
type snapshot_activation_request
val snapshot_activation_scope : snapshot_activation_request -> graph_scope
val snapshot_activation_cursor : snapshot_activation_request -> Logseq_db_types.Server_cursor.t
val snapshot_activation_artifact : snapshot_activation_request -> staged_artifact
val snapshot_activation_key : snapshot_activation_request -> graph_key_handle option

type mirror_deletion =
  { account : account_scope
  ; graph_id : graph_id
  ; scope : effect_scope
  }

type mirror_inspection =
  | Mirror_available of mirror_request
  | Mirror_absent of graph_scope

type outbox_attempt_id
type authoritative_attempt_id

type outbox_transition_request = private
  { attempt_id : outbox_attempt_id
  ; expected : Logseq_overlay_db.Types.sync_token
  ; key : graph_key_handle option
  ; scope : graph_scope
  ; transition : Logseq_overlay_db.Types.outbox_transition
  }

(** Workers return the original delegated request for every outcome. Core assigns
    a fresh attempt identity for each application, independent of the durable token. *)
type outbox_transition_failure =
  { request : outbox_transition_request
  ; message : string
  }

type authoritative_batch = private
  { attempt_id : authoritative_attempt_id
  ; input : Logseq_overlay_db.Types.authoritative_batch
  ; key : graph_key_handle option
  ; scope : connection_scope
  ; presentation_generation : presentation_generation
  ; lifecycle_generation : lifecycle_generation
  }

type worker_effect =
  | Inspect_mirror of mirror_request
  | Activate_snapshot of snapshot_activation_request
  | Delete_mirror of mirror_deletion
  | Attach_graph of mirror_request
  | Detach_graph of graph_scope
  | Reset_managed_account of account_scope
  | Inspect_sync of graph_scope
  | Apply_outbox_transition of outbox_transition_request
  | Apply_authoritative_batch of authoritative_batch

type output =
  | Asset_finished of asset_output
  | Protected_finished of protected_output
  | State_changed of state
  | Resident_scopes_changed of graph_scope list
  | Session_state_changed of graph_scope * state
  | Bootstrap_progressed of bootstrap_progress

type instruction =
  | Run of runner_effect
  | Delegate of worker_effect
  | Publish of output

val equal_instruction : instruction -> instruction -> bool
val equal_instructions : instruction list -> instruction list -> bool

type scoped_error =
  { scope : effect_scope
  ; message : string
  }

type graph_attachment =
  { scope : graph_scope
  ; sync : Logseq_overlay_db.Types.sync_view
  }

type sync_inspection =
  { scope : graph_scope
  ; sync : Logseq_overlay_db.Types.sync_view
  }

type authoritative_commit_result =
  { request : authoritative_batch
  ; commit : Logseq_overlay_db.Types.authoritative_commit
  ; sync : Logseq_overlay_db.Types.sync_view
  }

type authoritative_deferred_result =
  { request : authoritative_batch
  ; defer : Logseq_overlay_db.Types.authoritative_defer
  }

type outbox_transition_result =
  { request : outbox_transition_request
  ; commit : Logseq_overlay_db.Types.outbox_commit
  ; sync : Logseq_overlay_db.Types.sync_view
  }

(** Completion/failure producers must return the exact delegated activation.
    Same-scope retries still have different attempt identities. *)
type snapshot_activation
type snapshot_activation_error
val snapshot_activation_completed : snapshot_activation_request -> snapshot_activation
val snapshot_activation_failed : snapshot_activation_request -> message:string -> snapshot_activation_error

type startup_scope =
  { account_generation : account_generation
  ; presentation_generation : presentation_generation
  }

type timeline_scope =
  { startup : startup_scope
  ; graph_id : graph_id
  ; graph_generation : graph_generation
  }

(** {2 Serialized events and transitions} *)

type event =
  | Host_fence_started of host_fence
  | Host_fence_released of Logseq_db_types.Graph_types.Uuid.t
  | IO_fence_requested of int64 * effect_scope
  | IO_fence_completed of int64 * effect_scope * (unit,string) result
  | Asset_requested of asset_request
  | Protected_requested of protected_request
  | Restore_local_account of { user_id : string }
  | Account_authenticated of { user_id : string option }
  | Local_feed_acknowledged
  | Local_outbox_changed
  | Resident_graphs_changed of graph_id list
  | Visible_graph_changed of graph_id
  | Local_graph_outbox_changed of graph_scope
  | Timeline_presented of timeline_scope
  | Graph_selected of graph_id
  | Graph_picker_requested
  | Sign_in_requested of startup_scope
  | Catalog_refresh_requested of startup_scope
  | Online_recovery_requested of timeline_scope
  | Online_cancelled of startup_scope
  | Local_account_unavailable of startup_scope * local_unavailability
  | E2ee_password_submitted of unlock_challenge * string
  | Local_cache_deletion_requested of graph_id
  | Foreground_changed of
      { foreground : bool
      ; lifecycle_generation : lifecycle_generation
      }
  (** Acknowledges the captured graph close after outstanding database operations,
      subscriptions, storage, and ownership have been released. *)
  | Graph_detached of graph_scope * (unit, string) result
  (** Acknowledges the exact deletion request; stale or repeated results are inert. *)
  | Mirror_deleted of mirror_deletion * (unit, string) result
  | Mirror_inspected of mirror_inspection
  | Graph_attached of graph_attachment
  | Graph_attachment_failed of scoped_error
  | Sync_inspected of sync_inspection
  | Outbox_transition_applied of outbox_transition_result
  (** An uncommitted preparation lost its token to a newer durable revision.
      The exact pending request and a changed token fence recovery; this is not
      evidence of a commit or permission to repeat an unchanged failed request. *)
  | Outbox_transition_superseded of
      { request : outbox_transition_request; sync : Logseq_overlay_db.Types.sync_view }
  | Outbox_transition_failed of outbox_transition_failure
  | Authoritative_batch_applied of authoritative_commit_result
  | Authoritative_batch_deferred of authoritative_deferred_result
  | Authoritative_batch_failed of { request : authoritative_batch; message : string }
  | Snapshot_activated of snapshot_activation
  | Snapshot_activation_failed of snapshot_activation_error
  | Runner_completed of runner_completion
  | Snapshot_download_progress of bootstrap_progress
  | Websocket_opened of connection_scope
  | Websocket_message of connection_scope * Sync_protocol.Server.message
  | Websocket_protocol_error of connection_scope * Sync_protocol.codec_error
  (** Termination classification; replacement waits for [Websocket_retired]. *)
  | Websocket_closed of connection_scope * websocket_termination
  (** The exact owner's resources are closed and its I/O and callback fibers have
      completed. No further callbacks may be emitted. Match the retained owner
      even after a graph/lifecycle change; unrelated or duplicate events are inert. *)
  | Websocket_retired of connection_scope
  | Timer_elapsed of timer_id
  | Shutdown

type t
type create_error = Invalid_create of string

type input_event = event
type output_instruction = instruction
type init_error = create_error

include Stm_spec.S
  with type t := t
   and type input_event := input_event
   and type output_instruction := output_instruction
   and type config := config
   and type init_error := init_error

val state : t -> state
val admitted_graph_scope : t -> graph_scope option
val asset_context : t -> asset_context option

(** {1 Observation and helpers} *)

(** Ordered, currently resident graphs; at most three unique authorized entries. *)
val resident_graphs : t -> graph_id list
val scope_for_graph : t -> graph_id:graph_id -> graph_scope option
val catalog_cache_resident_graphs : catalog_cache -> graph_id list

val state_for_scope : t -> graph_scope -> state option
val asset_context_for_scope : t -> graph_scope -> asset_context option
val event_graph_scope : t -> event -> graph_scope option

type coordination_state =
  { account : account_scope option
  ; desired_residents : graph_id list
  ; residents : (graph_scope * state) list
  ; selected : timeline_scope option
  ; deletion : (graph_scope * local_deletion) option
  }

(** One immutable owner read, including non-admitted resident lifetimes and the
    exact local deletion flight. Execution identity excludes focus generations;
    selected carries the current presentation separately. No IO or registration. *)
val coordination_state : t -> coordination_state

val host_fence_blocks : t -> graph_id -> bool
val host_fence_active : t -> host_fence option

(** {2 Pure transition checks}

    The generator exercises scoped I/O fences and, on single-graph turns,
    network permission, cancellation and WebSocket retirement. Stale and
    duplicate events are admissible where they exercise a delivery fence.
    [show] and [show_input_event] report reducer status and event names without
    rendering user identities, credentials, graph content or wire payloads. *)
module Test : Stm_spec.TEST
  with type t = t
   and type input_event = input_event
   and type output_instruction = output_instruction
   and type config = config
   and type init_error = init_error
   and type transition = transition
