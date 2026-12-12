module Overlay = Logseq_overlay_db.Types
module Server_cursor = Overlay.Server_cursor

type graph_id = Logseq_db_types.Graph_types.Uuid.t [@@deriving yojson]

type cache_schema = Logseq_db_types.Managed_graph.schema =
  { major : int
  ; minor : int
  ; exact : bool
  }
[@@deriving yojson]

type graph = Logseq_db_types.Managed_graph.t =
  { graph_id : graph_id
  ; name : string
  ; schema : cache_schema
  ; encrypted : bool
  }
[@@deriving yojson]

type account_generation = int
type graph_generation = int
type connection_generation = int
type presentation_generation = int
type lifecycle_generation = int64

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
module Host_cleanup_scopes=Set.Make(struct type t=graph_scope let compare=Stdlib.compare end)
type host_fence_target=One_graph of graph_id|All_graphs
type host_fence={id:Logseq_db_types.Graph_types.Uuid.t;owner:account_scope;
  target:host_fence_target;captured_scopes:graph_scope Rrbvec.t;previous:Logseq_db_types.Graph_types.Uuid.t option}

type connection_scope =
  { graph : graph_scope
  ; connection_generation : connection_generation
  }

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

type local_deletion_stage =
  | Closing_graph
  | Deleting_mirror
  | Clearing_selection

type local_deletion =
  | Deletion_in_progress of local_deletion_stage
  | Deletion_failed of local_deletion_stage

type unlock_challenge =
  { challenge_scope : graph_scope
  ; challenge_id : int
  ; encrypted_graph_key : string
  ; private_key_package : string
  }

type unlock_stage = Private_key of int | Graph_key of int | Attachment

type unlock_submission =
  { challenge : unlock_challenge
  ; operation_id : int
  ; stage : unlock_stage
  }

type unlock_attached = { submission : unlock_submission; attached_scope : graph_scope }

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

let unlock_challenge = function
  | Unlock_challenge challenge | Unlock_failed (Retry_password (challenge, _)) -> Some challenge
  | _ -> None
;;

let equal_unlock_challenge a b =
  a.challenge_id = b.challenge_id && a.challenge_scope = b.challenge_scope
let unlock_challenge_scope challenge = challenge.challenge_scope
let unlock_submission_challenge submission = submission.challenge
let equal_unlock_submission a b =
  a.operation_id = b.operation_id && equal_unlock_challenge a.challenge b.challenge
;;
let unlock_attached_submission receipt = receipt.submission
let unlock_attached_scope receipt = receipt.attached_scope

(** Presentation only: retry eligibility is still determined by the original outcome.
    Unknown and security failures require attention even when transport retries them. *)
type error_attention = Transient_connection | Requires_attention

type snapshot =
  { sync_phase : sync_phase
  ; catalog : graph list
  ; selected_graph : graph_id option
  ; resident_graphs : graph_id list
  ; applied_server_t : Server_cursor.t option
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

type limits =
  { maximum_websocket_downlink_bytes : int
  ; maximum_artifact_bytes : int
  ; submission_batch_size : int
  }

type config =
  { managed_sync_origin : Uri.t
  ; limits : limits
  }

type config_error = Invalid_config of string

let limits_with_websocket_downlink
      ~maximum_response_bytes ~maximum_websocket_downlink_bytes
      ~maximum_artifact_bytes ~submission_batch_size =
  if
    maximum_response_bytes <= 0
    || maximum_response_bytes > Logseq_db_types.Limits.maximum_response_bytes
  then Error (Invalid_config "maximum response bytes are outside the supported bound")
  else if maximum_artifact_bytes <= 0
  then Error (Invalid_config "maximum artifact bytes must be positive")
  else if submission_batch_size <= 0 || submission_batch_size > 4096
  then Error (Invalid_config "submission batch size is outside the supported bound")
  else if maximum_websocket_downlink_bytes <= 0
          || maximum_websocket_downlink_bytes > Logseq_db_types.Limits.maximum_sync_websocket_downlink_bytes
  then Error (Invalid_config "maximum WebSocket downlink bytes are outside the supported bound")
  else Ok { maximum_websocket_downlink_bytes; maximum_artifact_bytes; submission_batch_size }
;;

let limits ~maximum_response_bytes ~maximum_artifact_bytes ~submission_batch_size =
  limits_with_websocket_downlink ~maximum_response_bytes
    ~maximum_websocket_downlink_bytes:maximum_response_bytes
    ~maximum_artifact_bytes ~submission_batch_size
;;

let config ~managed_sync_origin ~limits =
  match Uri.scheme managed_sync_origin, Uri.host managed_sync_origin with
  | Some "https", Some host when String.length host > 0 ->
    Ok { managed_sync_origin; limits }
  | _ -> Error (Invalid_config "managed sync origin must be an absolute HTTPS URI")
;;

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

type effect_scope =
  { account_generation : account_generation option
  ; graph_generation : graph_generation option
  ; connection_generation : connection_generation option
  ; presentation_generation : presentation_generation option
  ; lifecycle_generation : lifecycle_generation option
  }

type effect_id = int

type crypto_failure_kind =
  | Invalid_key_material
  | Crypto_provider_unavailable

type effect_error =
  | Effect_failed of string
  | Crypto_failed of crypto_failure_kind * string

type graph_key_handle =
  { handle_id : string
  ; handle_scope : graph_scope
  }

type snapshot_download =
  { scope : graph_scope
  ; uri : Uri.t
  ; expected_bytes : int64 option
  ; maximum_bytes : int
  ; metadata_cursor : Server_cursor.t
  ; attempt_id : effect_id
  ; download_id : effect_id
  }

type staged_artifact =
  { download : snapshot_download
  ; artifact_path : string
  ; artifact_expected_rows : int
  }

type catalog_cache =
  { cache_user_id : string
  ; cache_graphs : graph list
  ; cache_selected_graph : graph_id option
  ; cache_resident_graphs : graph_id list option [@default None]
  }
[@@deriving yojson]

let graph_key_handle ~id ~scope = { handle_id = id; handle_scope = scope }
let graph_key_handle_id handle = handle.handle_id
let graph_key_handle_scope handle = handle.handle_scope

let stage_snapshot_download download ~path ~expected_rows =
  if path = "" || expected_rows < 0 then Error "Invalid staged snapshot artifact"
  else Ok { download; artifact_path = path; artifact_expected_rows = expected_rows }
;;

let snapshot_download_scope request = request.scope
let snapshot_download_uri request = request.uri
let snapshot_download_expected_bytes request = request.expected_bytes
let snapshot_download_maximum_bytes request = request.maximum_bytes

let staged_artifact_path artifact = artifact.artifact_path
let staged_artifact_expected_rows artifact = artifact.artifact_expected_rows

let effect_scope_of_account (account : account_scope) =
  { account_generation = Some account.account_generation
  ; graph_generation = None
  ; connection_generation = None
  ; presentation_generation = Some account.presentation_generation
  ; lifecycle_generation = Some account.lifecycle_generation
  }
;;

let effect_scope_of_graph (graph : graph_scope) =
  { (effect_scope_of_account graph.account) with
    graph_generation = Some graph.graph_generation
  }
;;

let effect_scope_of_connection (connection : connection_scope) =
  { (effect_scope_of_graph connection.graph) with
    connection_generation = Some connection.connection_generation
  }
;;

let catalog_cache ~user_id ~graphs ~selected_graph =
  { cache_user_id = user_id
  ; cache_graphs = graphs
  ; cache_selected_graph = selected_graph
  ; cache_resident_graphs = None
  }
;;

let catalog_cache_user_id cache = cache.cache_user_id
let catalog_cache_graphs cache = cache.cache_graphs
let catalog_cache_selected_graph cache = cache.cache_selected_graph
let catalog_cache_resident_graphs cache =
  Option.value cache.cache_resident_graphs ~default:(Option.to_list cache.cache_selected_graph)
let encode_catalog_cache cache = catalog_cache_to_yojson cache |> Yojson.Safe.to_string

let decode_catalog_cache source =
  let bounded_text value =
    String.length value > 0
    && String.length value <= 512
    && String.is_valid_utf_8 value
    && not (String.contains value '\000')
  in
  try
    match
      Logseq_db_types.Json_codec.decode
        catalog_cache_of_yojson
        (Yojson.Safe.from_string source)
    with
    | Error message ->
      let fields = List.concat_map (fun (prefix, names) ->
        List.map (fun name -> prefix ^ name,
          "field " ^ name ^ " is missing or has an invalid type") names)
        [ "Core.catalog_cache.", ["cache_user_id"; "cache_graphs"; "cache_selected_graph"; "cache_resident_graphs"]
        ; "Core.graph.", ["graph_id"; "name"; "schema"; "encrypted"]
        ; "Core.cache_schema.", ["major"; "minor"; "exact"] ] in
      Error ("catalog cache: " ^ Logseq_db_types.Json_codec.error_context ~fields message)
    | Ok cache ->
      if
        (not (bounded_text cache.cache_user_id))
        || (match cache.cache_resident_graphs with
            | None -> false
            | Some ids -> List.length ids > 3
              || List.length (List.sort_uniq compare ids) <> List.length ids
              || List.exists (fun id -> not (List.exists (fun (graph:graph) -> graph.graph_id=id) cache.cache_graphs)) ids
              || (match cache.cache_selected_graph with
                  | Some id -> not (List.mem id ids)
                  | None -> ids <> []))
        || List.exists
             (fun (graph : graph) ->
                (not (bounded_text graph.name))
                || graph.schema.major < 0
                || graph.schema.minor < 0)
             cache.cache_graphs
      then Error "catalog cache contains invalid domain values"
      else Ok cache
  with
  | Yojson.Json_error _ -> Error "catalog cache: invalid JSON syntax"
  | Failure _ | Invalid_argument _ -> Error "catalog cache: invalid shape"
;;

type encryption_batch =
  { scope : graph_scope
  ; key : graph_key_handle
  ; plaintexts : string list
  }

type encrypted_values = (string * string) list

type decryption_batch =
  { scope : graph_scope
  ; key : graph_key_handle
  ; protected_values : encrypted_values
  }

type decrypted_values = string list
type snapshot_baseline = Server_cursor.t
type snapshot_metadata = { uri : Uri.t; cursor : Server_cursor.t }

type graph_key_request =
  { scope : graph_scope
  ; encrypted_graph_key : string
  }

type private_key_unlock =
  { scope : account_scope
  ; password : string
  ; private_key_package : string
  }

type retirement_id = Logseq_db_types.Graph_types.Retirement_id.t
let retirement_id_of_string = Logseq_db_types.Graph_types.Retirement_id.of_string
let retirement_id_to_string = Logseq_db_types.Graph_types.Retirement_id.to_string

type asset_deletion = { deletion_scope : graph_scope; retirement : retirement_id }
let asset_deletion_reference ~scope ~retirement = { deletion_scope = scope; retirement }
let asset_deletion_scope deletion = deletion.deletion_scope
let asset_deletion_retirement deletion = deletion.retirement

type asset_context =
  { scope : graph_scope
  ; encrypted : bool
  ; key : graph_key_handle option
  }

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
  | Close_asset_scope
  | Prepare_graph_asset_deletion of retirement_id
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

let rec asset_failure_kind = function
  | Asset_with_cause (failure, _) -> asset_failure_kind failure
  | failure -> failure
;;

let asset_failure_cause = function
  | Asset_with_cause (_, cause) -> Some cause
  | _ -> None
;;

let asset_failure_with_cause failure cause =
  Asset_with_cause (asset_failure_kind failure, cause)
;;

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

type asset_ticket =
  { asset_serial : int
  ; asset_request : asset_io_request
  }

let asset_ticket_id ticket = "asset:" ^ string_of_int ticket.asset_serial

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

type 'a asset_cleanup_ticket =
  { cleanup_ticket : asset_ticket
  ; cleanup_io : 'a asset_cleanup_io
  }

let asset_cleanup_request ticket = ticket.cleanup_ticket.asset_request
let asset_cleanup_io ticket = ticket.cleanup_io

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
  | Encrypted_values of encrypted_values
  | Decrypted_value of string

type protected_result = (protected_value, effect_error) result

type protected_output =
  { protected_request : protected_request
  ; protected_result : protected_result
  }

type protected_ticket =
  { protected_serial : int
  ; protected_input : protected_request
  }

let protected_ticket_id ticket = "protected:" ^ string_of_int ticket.protected_serial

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

type _ request_kind =
  | Load_catalog_kind : catalog_cache option request_kind
  | Save_catalog_kind : unit request_kind
  | Fetch_catalog_kind : graph list request_kind
  | Fetch_snapshot_baseline_kind : snapshot_baseline request_kind
  | Fetch_snapshot_metadata_kind : snapshot_metadata request_kind
  | Download_snapshot_kind : staged_artifact request_kind
  | Fetch_e2ee_graph_key_kind : string request_kind
  | Fetch_e2ee_user_keys_kind : string request_kind
  | Load_and_unlock_graph_key_kind : graph_key_handle request_kind
  | Fetch_and_unlock_graph_key_kind : graph_key_handle request_kind
  | Unlock_private_key_kind : unit request_kind
  | Delete_account_secrets_kind : unit request_kind
  | Encrypt_protected_values_kind : encrypted_values request_kind
  | Decrypt_protected_values_kind : decrypted_values request_kind

type 'a effect_ticket =
  { id : effect_id
  ; scope : effect_scope
  ; kind : 'a request_kind
  }

let effect_ticket_id ticket = ticket.id
let effect_ticket_scope ticket = ticket.scope
let effect_id_to_string = string_of_int

type websocket_request =
  { scope : connection_scope
  ; uri : Uri.t
  }

type websocket_send =
  { scope : connection_scope
  ; message : Sync_protocol.Client.message
  }

type websocket_termination =
  | Recoverable_close of { message : string option; attention : error_attention }
  | Local_close
  | Authentication_failure of string
  | Protocol_failure of string

type timer_id = int

type timer_request =
  { id : timer_id
  ; scope : effect_scope
  ; delay_seconds : float
  }

type runner_effect =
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
  | Close_websocket of connection_scope
  | Schedule_timer of timer_request
  | Cancel_effects of effect_scope
  | Cancel_network_effects of effect_scope

type runner_completion =
  | Asset_completion of asset_ticket * asset_result
  | Asset_cleanup_completion : 'a asset_cleanup_ticket * 'a asset_cleanup_result -> runner_completion
  | Protected_completion of protected_ticket * protected_result
  | Completion : 'a effect_ticket * ('a, effect_error) result -> runner_completion

let scope_of_request : type a. a runner_request -> effect_scope = function
  | Load_catalog account | Save_catalog { account; _ } -> effect_scope_of_account account
  | Fetch_catalog value -> effect_scope_of_account value
  | Fetch_snapshot_baseline value | Fetch_snapshot_metadata value ->
    effect_scope_of_graph value
  | Download_snapshot value -> effect_scope_of_graph value.scope
  | Fetch_e2ee_graph_key value -> effect_scope_of_graph value
  | Fetch_e2ee_user_keys value -> effect_scope_of_account value
  | Load_and_unlock_graph_key value -> effect_scope_of_graph value
  | Fetch_and_unlock_graph_key value -> effect_scope_of_graph value.scope
  | Unlock_private_key value -> effect_scope_of_account value.scope
  | Delete_account_secrets value -> effect_scope_of_account value
  | Encrypt_protected_values value -> effect_scope_of_graph value.scope
  | Decrypt_protected_values value -> effect_scope_of_graph value.scope
;;

let runner_effect_scope = function
  | Await_io(_,scope)->scope
  | Protected_io (_, request) -> effect_scope_of_graph request.protected_scope
  | Asset_io (_, request) -> effect_scope_of_graph request.context.scope
  | Asset_cleanup_io ticket -> effect_scope_of_graph (asset_cleanup_request ticket).context.scope
  | Request (ticket, _) -> ticket.scope
  | Start_websocket value -> effect_scope_of_connection value.scope
  | Send_websocket value -> effect_scope_of_connection value.scope
  | Close_websocket value -> effect_scope_of_connection value
  | Schedule_timer value -> value.scope
  | Cancel_effects value | Cancel_network_effects value -> value
;;

let runner_effect_diagnostic = function
  | Await_io(id,_)->Printf.sprintf "io-fence:%Ld" id
  | Protected_io (ticket, _) -> protected_ticket_id ticket
  | Asset_io (ticket, _) -> asset_ticket_id ticket
  | Asset_cleanup_io ticket -> asset_ticket_id ticket.cleanup_ticket
  | Request (ticket, _) -> Printf.sprintf "request:%d" ticket.id
  | Start_websocket _ -> "start-websocket"
  | Send_websocket _ -> "send-websocket"
  | Close_websocket _ -> "close-websocket"
  | Schedule_timer value -> Printf.sprintf "timer:%d" value.id
  | Cancel_effects _ -> "cancel-effects"
  | Cancel_network_effects _ -> "cancel-network-effects"
;;

let equal_runner_effect left right = left = right

type mirror_request =
  { graph : graph
  ; scope : graph_scope
  }

type snapshot_activation_request =
  { artifact : staged_artifact
  ; scope : graph_scope
  ; applied_server_t : Server_cursor.t
  ; key : graph_key_handle option
  }

let snapshot_activation_scope request = request.scope
let snapshot_activation_cursor request = request.applied_server_t
let snapshot_activation_artifact request = request.artifact
let snapshot_activation_key request = request.key

(* Each phase owns all evidence needed by the next phase. Effect ids identify
   attempts at runtime; sharing an OCaml type never establishes identity. *)
type bootstrap =
  | No_bootstrap
  | Preparing_snapshot of graph_scope
  | Awaiting_snapshot_metadata of graph_scope * effect_id
  | Awaiting_snapshot_key of snapshot_download
  | Downloading_snapshot of snapshot_download
  | Activating_snapshot of snapshot_activation_request

let bootstrap_scope = function
  | No_bootstrap -> None
  | Preparing_snapshot scope | Awaiting_snapshot_metadata (scope, _) -> Some scope
  | Awaiting_snapshot_key request | Downloading_snapshot request -> Some request.scope
  | Activating_snapshot request -> Some request.scope
;;

let bootstrap_downloading = function Downloading_snapshot _ -> true | _ -> false
let bootstrap_activating = function Activating_snapshot _ -> true | _ -> false

type mirror_deletion =
  { account : account_scope
  ; graph_id : graph_id
  ; scope : effect_scope
  }

type mirror_inspection =
  | Mirror_available of mirror_request
  | Mirror_absent of graph_scope

type outbox_attempt_id = int
type authoritative_attempt_id = int

type outbox_transition_request =
  { attempt_id : outbox_attempt_id
  ; expected : Overlay.sync_token
  ; key : graph_key_handle option
  ; scope : graph_scope
  ; transition : Overlay.outbox_transition
  }

type outbox_transition_failure =
  { request : outbox_transition_request
  ; message : string
  }

type authoritative_batch =
  { attempt_id : authoritative_attempt_id
  ; input : Overlay.authoritative_batch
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

type background_task =
  { task_id : int64
  ; graph : graph_scope
  ; lifecycle_generation : lifecycle_generation
  }

type background_grant =
  { task : background_task
  ; now : float
  ; soft_deadline : float
  }

type background_result =
  | Completed
  | System_expired
  | Soft_deadline_elapsed
  | Revoked

type output =
  | Background_finished of background_task * background_result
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

let equal_instruction left right = left = right
let equal_instructions left right = left = right

type scoped_error =
  { scope : effect_scope
  ; message : string
  }

type graph_attachment =
  { scope : graph_scope
  ; sync : Overlay.sync_view
  }

type sync_inspection =
  { scope : graph_scope
  ; sync : Overlay.sync_view
  }

type authoritative_commit_result =
  { request : authoritative_batch
  ; commit : Overlay.authoritative_commit
  ; sync : Overlay.sync_view
  }

type authoritative_deferred_result =
  { request : authoritative_batch
  ; defer : Overlay.authoritative_defer
  }

type outbox_transition_result =
  { request : outbox_transition_request
  ; commit : Overlay.outbox_commit
  ; sync : Overlay.sync_view
  }

type snapshot_activation = snapshot_activation_request
type snapshot_activation_error = { activation : snapshot_activation_request; message : string }
let snapshot_activation_completed (request : snapshot_activation_request) : snapshot_activation = request
let snapshot_activation_failed activation ~message = { activation; message }

type startup_scope =
  { account_generation : account_generation
  ; presentation_generation : presentation_generation
  }

type timeline_scope =
  { startup : startup_scope
  ; graph_id : graph_id
  ; graph_generation : graph_generation
  }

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
  | Background_granted of background_grant
  | Background_expired of background_task
  | Graph_detached of graph_scope * (unit, string) result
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
  | Websocket_closed of connection_scope * websocket_termination
  | Websocket_retired of connection_scope
  | Timer_elapsed of timer_id
  | Shutdown

type pending_effect = Pending_effect : 'a effect_ticket -> pending_effect

type submission_owner =
  { batch_id : Overlay.submission_batch_id
  ; mutation_ids : graph_id list
  ; connection : connection_scope
  ; accepted_through : Server_cursor.t option
  ; response_timer : timer_id option
  }

type pull_stage =
  | Awaiting_pull_response of timer_id
  | Applying_pull
  | Awaiting_pull_retry of timer_id

type pull_owner =
  { pull_connection : connection_scope
  ; issued_since : Server_cursor.t
  ; pull_stage : pull_stage
  }

type pending_asset =
  { asset_ticket : asset_ticket
  ; asset_cancelled : bool
  ; asset_notify : bool
  }

type websocket_phase =
  | Opening
  | Open
  | Retiring

type websocket_owner =
  { physical_scope : connection_scope
  ; phase : websocket_phase
  }

module Asset_retirement_set = Map.Make (String)
module Pending_id_set = Set.Make (Int)
let asset_retirement_key (scope : graph_scope) retirement =
  Printf.sprintf "%S:%S:%S:%S" (Uri.to_string scope.account.managed_sync_origin)
    scope.account.user_id (Logseq_db_types.Graph_types.Uuid.to_string scope.graph_id)
    (retirement_id_to_string retirement)
;;

type unlock_preparation =
  | No_unlock_preparation
  | Fetching_graph_key of graph_scope * effect_id
  | Fetching_user_keys of graph_scope * string * effect_id

type graph_session =
  { saved_identity : graph_scope
  ; saved_snapshot : snapshot
  ; saved_diagnostics : diagnostics
  ; saved_pending_effects : pending_effect list
  ; saved_asset_retirement_observed : unit Asset_retirement_set.t
  ; saved_asset_known_scopes : graph_scope list
  ; saved_protected_pending : protected_ticket list
  ; saved_assets_pending : pending_asset list
  ; saved_selected_graph_value : graph option
  ; saved_current_graph_scope : graph_scope option
  ; saved_connection_generation : connection_generation
  ; saved_graph_key : graph_key_handle option
  ; saved_pending_graph_open : mirror_request option
  ; saved_pending_mirror_inspection : mirror_request option
  ; saved_pending_selected_download : graph_scope option
  ; saved_pending_attachment : mirror_request option
  ; saved_unlock_preparation : unlock_preparation
  ; saved_bootstrap : bootstrap
  ; saved_sync_view : Overlay.sync_view option
  ; saved_pending_sync_inspection : graph_scope option
  ; saved_pending_outbox_transition : outbox_transition_request option
  ; saved_submission_owner : submission_owner option
  ; saved_pull_owner : pull_owner option
  ; saved_pull_wanted : (graph_scope * Server_cursor.t) option
  ; saved_force_pull_pending : bool
  ; saved_diagnostic_remote_cursor : (graph_scope * Server_cursor.t) option
  ; saved_pull_retry_delay : float
  ; saved_active_authoritative_batch : authoritative_batch option
  ; saved_queued_authoritative_batch : authoritative_batch option
  ; saved_deferred_authoritative_owner : Overlay.submission_batch_id option
  ; saved_websocket_live : bool
  ; saved_websocket_owner : websocket_owner option
  ; saved_wanted_websocket : websocket_request option
  ; saved_reconnect_timer : (timer_id * connection_scope) option
  ; saved_reconnect_pending : bool
  ; saved_reconnect_delay : float
  ; saved_closed : bool
  }

type lease =
  { task : background_task
  ; deadline_timer : timer_id
  (* A reconnect must settle its own opening pull. *)
  ; caught_up_on : connection_scope option
  }
type execution = Foreground | Suspended | Background of lease

type t =
  { host_fence : host_fence option
  ; host_cleanup_scopes : Host_cleanup_scopes.t
  ; host_assets_pending : pending_asset list
  ; resident_order : graph_id list
  ; resident_sessions : graph_session list
  ; resident_next_generation : int
  ; resident_enabled : bool
  ; restored_residents : graph_id list option
  ; asset_retirement_observed : unit Asset_retirement_set.t
  ; asset_known_scopes : graph_scope list
  ; protected_pending : protected_ticket list
  ; assets_pending : pending_asset list
  ; config : config
  ; public_state : state
  ; user_id : string option
  ; lifecycle_generation : lifecycle_generation
  ; next_effect_id : int
  ; pending_effects : pending_effect list
  ; catalog_cache_loading : bool
  ; deferred_catalog_reconciliation : bool
  ; cached_selected_graph : graph_id option
  ; selected_graph_value : graph option
  ; deletion_scope : graph_scope option
  ; current_graph_scope : graph_scope option
  ; connection_generation : connection_generation
  ; graph_key : graph_key_handle option
  ; pending_graph_open : mirror_request option
  ; pending_mirror_inspection : mirror_request option
  ; pending_selected_download : graph_scope option
  ; pending_attachment : mirror_request option
  ; unlock_preparation : unlock_preparation
  ; bootstrap : bootstrap
  ; sync_view : Overlay.sync_view option
  ; pending_sync_inspection : graph_scope option
  ; pending_outbox_transition : outbox_transition_request option
  ; submission_owner : submission_owner option
  ; pull_owner : pull_owner option
  ; pull_wanted : (graph_scope * Server_cursor.t) option
  ; force_pull_pending : bool
  ; diagnostic_remote_cursor : (graph_scope * Server_cursor.t) option
  ; pull_retry_delay : float
  ; active_authoritative_batch : authoritative_batch option
  ; queued_authoritative_batch : authoritative_batch option
  ; deferred_authoritative_owner : Overlay.submission_batch_id option
  ; websocket_live : bool
  ; execution : execution
  ; execution_generation : lifecycle_generation option
  ; last_background_task : int64 option
  ; websocket_owner : websocket_owner option
  ; wanted_websocket : websocket_request option
  ; reconnect_timer : (timer_id * connection_scope) option
  ; reconnect_pending : bool
  ; reconnect_delay : float
  ; closed : bool
  }

type create_error = Invalid_create of string

let initial_startup =
  { authenticated = false
  ; local_access = Local_pending
  ; network_phase = Local_only
  ; catalog_loading = false
  ; awaiting_selection = false
  ; restoring_local = false
  ; bootstrapping = false
  ; awaiting_e2ee_password = false
  ; failure = None
  ; account_generation = 0
  ; graph_generation = 0
  ; presentation_generation = 0
  }
;;

let initialize config =
  let snapshot =
    { local_deletion = None
    ; sync_phase = Offline
    ; catalog = []
    ; selected_graph = None
    ; resident_graphs = []
    ; applied_server_t = None
    ; timeline_presentation_pending = false
    ; unlock = Unlock_inactive
    ; startup = initial_startup
    ; last_error = None
    ; last_error_attention = None
    }
  in
  Ok
    { host_fence = None
    ; host_cleanup_scopes = Host_cleanup_scopes.empty
    ; host_assets_pending = []
    ; resident_order = []
    ; resident_sessions = []
    ; resident_next_generation = 0
    ; resident_enabled = false
    ; restored_residents = None
    ; asset_retirement_observed = Asset_retirement_set.empty
    ; asset_known_scopes = []
    ; protected_pending = []
    ; assets_pending = []
    ; config
    ; public_state = { snapshot; diagnostics = { groups = [] } }
    ; user_id = None
    ; lifecycle_generation = 0L
    ; next_effect_id = 1
    ; pending_effects = []
    ; catalog_cache_loading = false
    ; deferred_catalog_reconciliation = false
    ; cached_selected_graph = None
    ; selected_graph_value = None
    ; deletion_scope = None
    ; current_graph_scope = None
    ; pending_selected_download = None
    ; connection_generation = 0
    ; graph_key = None
    ; pending_graph_open = None
    ; pending_mirror_inspection = None
    ; pending_attachment = None
    ; unlock_preparation = No_unlock_preparation
    ; bootstrap = No_bootstrap
    ; sync_view = None
    ; pending_sync_inspection = None
    ; pending_outbox_transition = None
    ; pull_owner = None
    ; pull_wanted = None; force_pull_pending = false
    ; diagnostic_remote_cursor = None
    ; pull_retry_delay = 1.
    ; submission_owner = None
    ; active_authoritative_batch = None
    ; queued_authoritative_batch = None
    ; deferred_authoritative_owner = None
    ; websocket_live = false
    ; execution = Foreground
    ; execution_generation = None
    ; last_background_task = None
    ; websocket_owner = None
    ; wanted_websocket = None
    ; reconnect_timer = None
    ; reconnect_pending = false
    ; reconnect_delay = 1.
    ; closed = false
    }
;;

let state core = core.public_state
let admitted_graph_scope core = core.current_graph_scope

let asset_context core =
  match core.current_graph_scope, core.selected_graph_value with
  | Some scope, Some graph ->
    Some { scope; encrypted = graph.encrypted; key = core.graph_key }
  | _ -> None
;;

type input_event = event
type output_instruction = instruction
type init_error = create_error

type transition =
  { next : t
  ; effects : output_instruction list
  }

let unchanged next = { next; effects = [] }
let publish core = Publish (State_changed core.public_state)

let set_snapshot core (snapshot : snapshot) =
  let previous = core.public_state.snapshot.startup in
  let unlock =
    if previous.account_generation <> snapshot.startup.account_generation
       || previous.graph_generation <> snapshot.startup.graph_generation
    then Unlock_inactive else snapshot.unlock
  in
  let last_error_attention = match snapshot.last_error with
    | None -> None
    | Some _ -> Some (Option.value snapshot.last_error_attention ~default:Requires_attention) in
  let snapshot = { snapshot with unlock; last_error_attention; startup = { snapshot.startup with
    awaiting_e2ee_password = Option.is_some (unlock_challenge unlock) } } in
  let previous = core.public_state.snapshot.startup in
  let diagnostics =
    if previous.account_generation <> snapshot.startup.account_generation
       || previous.graph_generation <> snapshot.startup.graph_generation
    then { groups = [] }
    else core.public_state.diagnostics
  in
  let diagnostic_remote_cursor =
    if previous.account_generation <> snapshot.startup.account_generation
       || previous.graph_generation <> snapshot.startup.graph_generation
    then None
    else core.diagnostic_remote_cursor
  in
  { core with public_state = { snapshot; diagnostics }; diagnostic_remote_cursor }
;;

let network_allowed core =
  let f=core.public_state.snapshot.startup in
  f.network_phase <> Local_only && f.authenticated
;;

let background_target_current core (task : background_task) =
  let snapshot = core.public_state.snapshot in
  core.execution_generation = Some task.lifecycle_generation
  && core.current_graph_scope = Some task.graph
  && snapshot.selected_graph = Some task.graph.graph_id
  && snapshot.startup.account_generation = task.graph.account.account_generation
  && core.user_id = Some task.graph.account.user_id
  && snapshot.startup.local_access = Local_available
  && Option.is_some snapshot.applied_server_t
  && Option.is_some core.sync_view
  && not core.closed
;;

let websocket_allowed core =
  match core.execution with
  | Foreground -> network_allowed core && not core.closed
  | Suspended -> false
  | Background lease -> background_target_current core lease.task
;;
let startup_scope_is_current core (scope : startup_scope) =
  let f=core.public_state.snapshot.startup in
  scope.account_generation=f.account_generation && scope.presentation_generation=f.presentation_generation
;;
let timeline_scope_is_current core (scope : timeline_scope) =
  startup_scope_is_current core scope.startup
  && core.public_state.snapshot.selected_graph=Some scope.graph_id
  && core.public_state.snapshot.startup.graph_generation=scope.graph_generation
;;
let network_phase core phase =
  let snapshot=core.public_state.snapshot in
  set_snapshot core {snapshot with startup={snapshot.startup with network_phase=phase}}
;;
let local_unavailable core reason message =
  let snapshot=core.public_state.snapshot in
  let startup={snapshot.startup with local_access=Local_unavailable reason;
    restoring_local=false;bootstrapping=false;catalog_loading=false;awaiting_e2ee_password=false;
    failure=Some (if reason=Local_catalog_unavailable then During_catalog else During_local_restore)} in
  let next=set_snapshot core {snapshot with startup; unlock = Unlock_failed (Retry_preparation message);
      last_error=Some message;last_error_attention=Some Requires_attention;sync_phase=Offline} in
  {next;effects=[publish next]}
;;

let fail core stage message =
  let startup =
    { core.public_state.snapshot.startup with
      failure = Some stage
    ; restoring_local = false
    ; bootstrapping = false
    ; catalog_loading = false
    ; local_access = (match core.public_state.snapshot.startup.local_access with
        | Local_available -> Local_available
        | _ -> Local_unavailable (if stage=During_catalog then Local_catalog_unavailable else Local_restore_failed))
    ; awaiting_e2ee_password = false
    }
  in
  let snapshot =
    { core.public_state.snapshot with
      sync_phase = Failed
    ; startup
    ; unlock = Unlock_failed (Retry_preparation message)
    ; last_error_attention = Some Requires_attention
    ; last_error = Some message
    }
  in
  let core =
    { core with
      pending_effects = []
    ; pull_owner = None
    ; pull_wanted = None; force_pull_pending = false
    ; pull_retry_delay = 1.
    ; pending_mirror_inspection = None
    ; pending_selected_download = None
    ; pending_attachment = None
    ; unlock_preparation = No_unlock_preparation
    ; bootstrap = No_bootstrap
    ; pending_sync_inspection = None
    ; pending_outbox_transition = None
    ; active_authoritative_batch = None
    ; queued_authoritative_batch = None
    ; deferred_authoritative_owner = None
    }
  in
  let next = set_snapshot core snapshot in
  { next; effects = [ publish next ] }
;;

let cleanup_failed core message =
  let next =
    set_snapshot core { core.public_state.snapshot with last_error = Some message; last_error_attention = Some Requires_attention }
  in
  { next; effects = [ publish next ] }
;;

let account_scope core user_id =
  { managed_sync_origin = core.config.managed_sync_origin
  ; user_id
  ; account_generation = core.public_state.snapshot.startup.account_generation
  ; presentation_generation = core.public_state.snapshot.startup.presentation_generation
  ; lifecycle_generation = core.lifecycle_generation
  }
;;

let graph_scope_is_current core scope = core.current_graph_scope = Some scope

let connection_is_current core (scope : connection_scope) =
  graph_scope_is_current core scope.graph
  && scope.connection_generation = core.connection_generation
;;

let request_kind : type a. a runner_request -> a request_kind = function
  | Load_catalog _ -> Load_catalog_kind
  | Save_catalog _ -> Save_catalog_kind
  | Fetch_catalog _ -> Fetch_catalog_kind
  | Fetch_snapshot_baseline _ -> Fetch_snapshot_baseline_kind
  | Fetch_snapshot_metadata _ -> Fetch_snapshot_metadata_kind
  | Download_snapshot _ -> Download_snapshot_kind
  | Fetch_e2ee_graph_key _ -> Fetch_e2ee_graph_key_kind
  | Fetch_e2ee_user_keys _ -> Fetch_e2ee_user_keys_kind
  | Load_and_unlock_graph_key _ -> Load_and_unlock_graph_key_kind
  | Fetch_and_unlock_graph_key _ -> Fetch_and_unlock_graph_key_kind
  | Unlock_private_key _ -> Unlock_private_key_kind
  | Delete_account_secrets _ -> Delete_account_secrets_kind
  | Encrypt_protected_values _ -> Encrypt_protected_values_kind
  | Decrypt_protected_values _ -> Decrypt_protected_values_kind
;;

let issue_request : type a. t -> a runner_request -> t * runner_effect =
  fun core request ->
  let ticket =
    { id = core.next_effect_id
    ; scope =
        (match request, (bootstrap_scope core.bootstrap) with
         | (Fetch_e2ee_user_keys _ | Unlock_private_key _), Some graph ->
           (* Shared account material is requested for this graph's challenge. *)
           effect_scope_of_graph graph
         | _ -> scope_of_request request)
    ; kind = request_kind request
    }
  in
  ( { core with
      next_effect_id = core.next_effect_id + 1
    ; pending_effects = Pending_effect ticket :: core.pending_effects
    }
  , Request (ticket, request) )
;;

let begin_snapshot_bootstrap core scope =
  if not (network_allowed core) then local_unavailable core Local_mirror_unavailable "This graph is not downloaded. Connect to download it." else
  let unlock = match core.public_state.snapshot.unlock with
    | Unlock_running submission when submission.stage = Attachment -> Unlock_bootstrapping submission
    | phase -> phase in
  let core = set_snapshot
    { core with bootstrap = Awaiting_snapshot_metadata (scope, core.next_effect_id) }
    { core.public_state.snapshot with unlock } in
  let next, request = issue_request core (Fetch_snapshot_metadata scope) in
  let effects = match unlock with
    | Unlock_bootstrapping _ -> [ publish next; Run request ]
    | _ -> [ Run request ] in
  { next; effects }
;;

let begin_snapshot_download core (download : snapshot_download) =
  if not (network_allowed core)
  then
    local_unavailable
      { core with bootstrap = No_bootstrap }
      Local_mirror_unavailable
      "This graph is not downloaded. Connect to download it."
  else (
    let download = { download with download_id = core.next_effect_id } in
    let unlock =
      match core.public_state.snapshot.unlock with
      | Unlock_running submission when submission.stage = Attachment ->
        Unlock_bootstrapping submission
      | phase -> phase
    in
    let core = set_snapshot core { core.public_state.snapshot with unlock } in
    let next, request = issue_request core (Download_snapshot download) in
    { next = { next with bootstrap = Downloading_snapshot download }
    ; effects =
        (match unlock with
         | Unlock_bootstrapping _ -> [ publish next; Run request ]
         | _ -> [ Run request ])
    })
;;
let begin_e2ee_key_access core scope =
  if not (network_allowed core) then local_unavailable core Local_key_unavailable "The local encryption key is unavailable. Connect to recover access." else
  let core = set_snapshot
    { core with bootstrap = (match core.bootstrap with
        | Awaiting_snapshot_key _ as waiting -> waiting
        | _ -> Preparing_snapshot scope)
      ; unlock_preparation = Fetching_graph_key (scope, core.next_effect_id) }
    { core.public_state.snapshot with unlock = Unlock_inactive } in
  let next, request = issue_request core (Fetch_e2ee_graph_key scope) in
  { next; effects = [ Run request ] }
;;

let admitted_authoritative_write core =
  if Option.is_none core.deferred_authoritative_owner
  then core.active_authoritative_batch
  else None
;;

let start_websocket core graph =
  if not (websocket_allowed core)
     || Option.is_none core.public_state.snapshot.applied_server_t
     || Option.exists (fun (request : websocket_request) -> request.scope.graph = graph)
          core.wanted_websocket
  then unchanged core else
  let core =
    { core with
      connection_generation = core.connection_generation + 1
    ; websocket_live = false
    ; submission_owner = None
    ; pull_owner = None
    ; pull_wanted =
        (match core.pull_wanted with
         | Some (scope, _) as wanted when scope = graph -> wanted
         | _ -> None)
    ; pull_retry_delay = 1.
    ; active_authoritative_batch = admitted_authoritative_write core
    ; queued_authoritative_batch = None
    ; deferred_authoritative_owner = None
    }
  in
  let scope = { graph; connection_generation = core.connection_generation } in
  let uri =
    Uri.with_scheme core.config.managed_sync_origin (Some "wss")
    |> fun uri ->
    Uri.with_path
      uri
      ("/sync/" ^ Logseq_db_types.Graph_types.Uuid.to_string graph.graph_id)
  in
  let next =
    set_snapshot core { core.public_state.snapshot with sync_phase = Connecting }
  in
  { next; effects = [ publish next; Run (Start_websocket { scope; uri }) ] }
;;

let authoritative_input_error_message = function
  | Overlay.Invalid_server_cursor -> "authoritative server cursor is invalid"
  | Invalid_encoded_transaction -> "authoritative transaction is empty or its byte limit is invalid"
  | Authoritative_transaction_too_large -> "authoritative transaction exceeds the byte limit"
  | Authoritative_batch_empty -> "authoritative batch contains no transactions"
  | Authoritative_batch_too_large -> "authoritative batch exceeds its transaction count or byte limit"
  | Authoritative_cursor_not_strictly_ordered -> "authoritative transaction cursors are not strictly ordered"
  | Authoritative_through_mismatch -> "authoritative batch final cursor does not match its through cursor"
;;

let checksum value = Overlay.Checksum.of_string ("checksum:v1:" ^ value)

type snapshot_uri_response =
  { ok : bool
  ; url : string
  ; t : int64
  }
[@@deriving of_yojson { strict = false }]

let decode_snapshot_metadata source =
  try
    match
      Logseq_db_types.Json_codec.decode
        snapshot_uri_response_of_yojson
        (Yojson.Safe.from_string source)
    with
    | Ok { ok = true; url; t } ->
      let uri = Uri.of_string url in
      (match Server_cursor.of_int64 t with
       | Error `Negative_cursor -> Error "snapshot metadata cursor is invalid"
       | Ok server_t ->
         (match Uri.scheme uri, Uri.host uri, Uri.userinfo uri, Uri.fragment uri with
          | Some "https", Some host, None, None when String.length host > 0 ->
            Ok { uri; cursor = server_t }
          | _ -> Error "snapshot download URL is invalid"))
    | Ok _ -> Error "snapshot metadata: server reported ok=false"
    | Error message ->
      let fields = List.map (fun name -> "Core.snapshot_uri_response." ^ name,
        "field " ^ name ^ " is missing or has an invalid type") ["ok"; "url"; "t"] in
      Error ("snapshot metadata: " ^ Logseq_db_types.Json_codec.error_context ~fields message)
  with
  | Yojson.Json_error _ -> Error "snapshot metadata is not valid JSON"
;;

let save_cache core =
  match core.user_id with
  | None -> core, []
  | Some user_id ->
    let cache =
      catalog_cache
        ~user_id
        ~graphs:core.public_state.snapshot.catalog
        ~selected_graph:core.cached_selected_graph
    in
    let cache = if core.resident_enabled then { cache with cache_resident_graphs = Some core.resident_order } else cache in
    let next, request =
      issue_request core (Save_catalog { account = account_scope core user_id; cache })
    in
    next, [ Run request ]
;;

(* Only operation state shared by graph/account replacement paths. Scope,
   pending-effect and teardown policies remain with each transition. *)
let reset_graph_operations core =
  { core with
    graph_key = None
  ; pending_graph_open = None
  ; pending_attachment = None
  ; unlock_preparation = No_unlock_preparation
  ; bootstrap = No_bootstrap
  ; sync_view = None
  ; pending_sync_inspection = None
  ; pending_outbox_transition = None
  ; submission_owner = None
  ; pull_owner = None
  ; pull_wanted = None; force_pull_pending = false
  ; pull_retry_delay = 1.
  ; active_authoritative_batch = None
  ; queued_authoritative_batch = None
  ; deferred_authoritative_owner = None
  }
;;

let authenticate_new_account core user_id =
  let startup =
    { initial_startup with
      authenticated = true
    ; network_phase = core.public_state.snapshot.startup.network_phase
    ; catalog_loading = true
    ; account_generation = core.public_state.snapshot.startup.account_generation + 1
    ; presentation_generation =
        core.public_state.snapshot.startup.presentation_generation + 1
    }
  in
  let snapshot =
    { local_deletion = None
    ; sync_phase = Offline
    ; catalog = []
    ; selected_graph = None
    ; resident_graphs = []
    ; applied_server_t = None
    ; timeline_presentation_pending = false
    ; unlock = Unlock_inactive
    ; startup
    ; last_error = None
    ; last_error_attention = None
    }
  in
  let core =
    set_snapshot
      { (reset_graph_operations core) with
        user_id = Some user_id
      ; pending_effects = []
      ; catalog_cache_loading = false
      ; deferred_catalog_reconciliation = false
      ; deletion_scope = None
      ; cached_selected_graph = None
      ; selected_graph_value = None
      ; current_graph_scope = None
      ; pending_selected_download = None
      ; pending_mirror_inspection = None
      ; websocket_live = false
      }
      snapshot
  in
  let next, request = issue_request core (Fetch_catalog (account_scope core user_id)) in
  { next; effects = [ publish next; Run request ] }
;;

let clear_reconciliation_failure (snapshot : snapshot) =
  match snapshot.startup.failure with
  | Some (During_local_restore | During_e2ee | During_bootstrap) -> snapshot
  | None | Some _ ->
    { snapshot with
      startup = { snapshot.startup with failure = None }
    ; last_error = None
    }
;;

let is_catalog_fetch (Pending_effect ticket) =
  match ticket.kind with Fetch_catalog_kind -> true | _ -> false
;;

let request_catalog_reconciliation ?(coalesce = false) core =
  let core = { core with deferred_catalog_reconciliation = false } in
  match core.user_id with
  | Some user_id when network_allowed core ->
    let scope = account_scope core user_id in
    let fetches, other_pending = List.partition is_catalog_fetch core.pending_effects in
    if coalesce
       && List.exists (fun (Pending_effect ticket) -> ticket.scope = effect_scope_of_account scope) fetches
    then unchanged core
    else
      let snapshot = clear_reconciliation_failure core.public_state.snapshot in
      let startup = { snapshot.startup with catalog_loading = true } in
      (* An explicit refresh supersedes earlier catalog scopes. Authentication
         reconciliation may share a token flight with an earlier request. *)
      let core = if coalesce then { core with pending_effects = other_pending } else core in
      let core = set_snapshot core { snapshot with startup } in
      let next, request = issue_request core (Fetch_catalog scope) in
      { next; effects = [ publish next; Run request ] }
  | Some _ | None -> unchanged core
;;

let authenticate core user_id =
  match core.user_id with
  | Some current_user_id when String.equal current_user_id user_id ->
    let snapshot = clear_reconciliation_failure core.public_state.snapshot in
    let startup = { snapshot.startup with authenticated = true } in
    let core = set_snapshot core { snapshot with startup } in
    if core.catalog_cache_loading
    then (
      let next = { core with deferred_catalog_reconciliation = true } in
      { next; effects = [ publish next ] })
    else request_catalog_reconciliation core
  | None | Some _ -> authenticate_new_account core user_id
;;

let restore_local core user_id =
  let startup =
    { initial_startup with
      restoring_local = true
    ; presentation_generation = core.public_state.snapshot.startup.presentation_generation + 1
    ; account_generation = core.public_state.snapshot.startup.account_generation + 1
    }
  in
  let core =
    set_snapshot
      { (reset_graph_operations core) with
        user_id = Some user_id
      ; pending_effects = []
      ; catalog_cache_loading = true
      ; deferred_catalog_reconciliation = false
      ; deletion_scope = None
      ; cached_selected_graph = None
      ; selected_graph_value = None
      ; current_graph_scope = None
      ; pending_selected_download = None
      ; pending_mirror_inspection = None
      ; websocket_live = false
      }
      { core.public_state.snapshot with local_deletion = None; startup }
  in
  let next, request = issue_request core (Load_catalog (account_scope core user_id)) in
  { next; effects = [ publish next; Run request ] }
;;

let sign_out core =
  let old_account = Option.map (account_scope core) core.user_id in
  let generation_increment = if Option.is_some old_account then 1 else 0 in
  let current_startup = core.public_state.snapshot.startup in
  let snapshot =
    { core.public_state.snapshot with
      local_deletion = None
    ; sync_phase = Offline
    ; catalog = []
    ; selected_graph = None
    ; applied_server_t = None
    ; startup =
        { initial_startup with
          account_generation = current_startup.account_generation + generation_increment
        ; graph_generation = current_startup.graph_generation
        ; presentation_generation =
            current_startup.presentation_generation + generation_increment
        }
    }
  in
  let next =
    set_snapshot
      { (reset_graph_operations core) with
        user_id = None
      ; pending_effects = []
      ; catalog_cache_loading = false
      ; deferred_catalog_reconciliation = false
      ; deletion_scope = None
      ; cached_selected_graph = None
      ; current_graph_scope = None
      ; pending_selected_download = None
      ; pending_mirror_inspection = None
      ; websocket_live = false
      }
      snapshot
  in
  match old_account with
  | None -> { next; effects = [ publish next ] }
  | Some account ->
    let next, deletion = issue_request next (Delete_account_secrets account) in
    { next
    ; effects =
        [ Run (Cancel_effects (effect_scope_of_account account))
        ; Delegate (Reset_managed_account account)
        ; Run deletion
        ; publish next
        ]
    }
;;

let graph_in_catalog graphs graph_id =
  List.find_opt
    (fun (graph : graph) ->
       Logseq_db_types.Graph_types.Uuid.equal graph.graph_id graph_id)
    graphs
;;

let is_graph_key_access (Pending_effect ticket) =
  match ticket.kind with
  | Load_and_unlock_graph_key_kind
  | Fetch_e2ee_graph_key_kind
  | Fetch_e2ee_user_keys_kind
  | Unlock_private_key_kind
  | Fetch_and_unlock_graph_key_kind -> true
  | _ -> false
;;

let host_fence_blocks core graph_id=match core.host_fence with
  |None->false|Some fence->match fence.target with All_graphs->true|One_graph id->id=graph_id
;;
let select_graph_transition core ~persist graph_id =
  if host_fence_blocks core graph_id then unchanged core else
  match core.user_id, graph_in_catalog core.public_state.snapshot.catalog graph_id with
  | Some user_id, Some graph ->
    let graph_generation = max core.resident_next_generation core.public_state.snapshot.startup.graph_generation + 1 in
    let startup =
      { core.public_state.snapshot.startup with
        awaiting_selection = false
      ; local_access = Local_pending
      ; presentation_generation = core.public_state.snapshot.startup.presentation_generation + 1
      ; network_phase = (match core.public_state.snapshot.startup.network_phase with
          | Online_by_user -> Online_by_user | _ -> Local_only)
      ; restoring_local = true
      ; bootstrapping = false
      ; awaiting_e2ee_password = false
      ; failure = None
      ; graph_generation
      }
    in
    let snapshot =
      { core.public_state.snapshot with
        selected_graph = Some graph_id
      ; applied_server_t = None
      ; sync_phase = Offline
      ; last_error = None
      ; startup
      }
    in
    let scope = { account = { (account_scope core user_id) with presentation_generation=startup.presentation_generation }; graph_id; graph_generation } in
    let mirror_request = { graph; scope } in
    let core =
      set_snapshot
        { (reset_graph_operations core) with
          cached_selected_graph = Some graph_id
        ; resident_next_generation = graph_generation
        ; websocket_live = false
        ; pending_effects = List.filter (fun pending -> not (is_graph_key_access pending)) core.pending_effects
        ; selected_graph_value = Some graph
        ; current_graph_scope = Some scope
        ; pending_selected_download = (if persist then Some scope else None)
        ; pending_mirror_inspection = Some mirror_request
        }
        snapshot
    in
    let next, cache = if persist then save_cache core else core, [] in
    { next; effects = Delegate (Inspect_mirror mirror_request) :: publish next :: cache }
  | _ -> unchanged core
;;

let select_graph core graph_id = select_graph_transition core ~persist:true graph_id

let begin_missing_mirror_bootstrap core scope =
  let startup =
    { core.public_state.snapshot.startup with restoring_local = false; bootstrapping = true }
  in
  let core = set_snapshot { core with pending_selected_download = None }
      { core.public_state.snapshot with startup } in
  let requested = begin_snapshot_bootstrap core scope in
  { requested with effects = publish requested.next :: requested.effects }
;;

let mirror_inspected core = function
  | Mirror_available request
    when graph_scope_is_current core request.scope
         && core.pending_mirror_inspection = Some request ->
    let core = { core with pending_mirror_inspection = None; pending_selected_download = None } in
    (match core.selected_graph_value, core.graph_key with
     | Some graph, Some key
       when graph.encrypted && graph_key_handle_scope key = request.scope ->
       { next = { core with pending_attachment = Some request }
       ; effects = [ Delegate (Attach_graph request) ]
       }
     | Some graph, _ when graph.encrypted ->
       let next, key_request =
         issue_request core (Load_and_unlock_graph_key request.scope)
       in
       { next = { next with pending_graph_open = Some request }
       ; effects = [ Run key_request ]
       }
     | Some _, _ | None, _ ->
       { next = { core with pending_attachment = Some request }
       ; effects = [ Delegate (Attach_graph request) ]
       })
  | Mirror_absent scope
    when graph_scope_is_current core scope
         && Option.fold
              ~none:false
              ~some:(fun (request : mirror_request) -> request.scope = scope)
              core.pending_mirror_inspection ->
    let core = { core with pending_mirror_inspection = None } in
    if not (network_allowed core) then
      if core.pending_selected_download = Some scope then
        (* Only the user's current selection may request online admission. Native
           permission and verified identity still precede any remote effect. *)
        let core = network_phase core Online_by_user in
        let snapshot = core.public_state.snapshot in
        let startup = { snapshot.startup with authenticated = false;
          restoring_local = false; bootstrapping = true } in
        let next = set_snapshot { core with bootstrap = Preparing_snapshot scope }
            { snapshot with startup } in
        { next; effects = [publish next] }
      else
        local_unavailable core Local_mirror_unavailable "This graph is not downloaded. Download it to open it on this device."
    else begin_missing_mirror_bootstrap core scope
  | _ -> unchanged core
;;

let graph_attached core (attachment : graph_attachment) =
  if
    (not (graph_scope_is_current core attachment.scope))
    || not
         (Option.fold
            ~none:false
            ~some:(fun (request : mirror_request) -> request.scope = attachment.scope)
            core.pending_attachment)
  then unchanged core
  else (
    let core = { core with pending_attachment = None } in
    let startup =
      { core.public_state.snapshot.startup with
        restoring_local = false
      ; local_access = Local_available
      ; bootstrapping = false
      ; failure = None
      }
    in
    let snapshot =
      { core.public_state.snapshot with
        sync_phase = Offline
      ; applied_server_t = Some (Overlay.sync_view_checkpoint attachment.sync)
      ; timeline_presentation_pending = true
      ; unlock = (match core.public_state.snapshot.unlock with
          | (Unlock_running submission | Unlock_bootstrapping submission)
            when submission.stage = Attachment
              && submission.challenge.challenge_scope = attachment.scope ->
            Unlock_presentable { submission; attached_scope = attachment.scope }
          | phase -> phase)
      ; startup
      ; last_error = None
      }
    in
    let core = set_snapshot { core with sync_view = Some attachment.sync } snapshot in
    let online=start_websocket core attachment.scope in
    if online.effects=[] then {next=core;effects=[publish core]} else online)
;;

let operation_name = function
  | Overlay.Save_block_operation -> "save-block"
  | Append_journal_operation -> "append-journal"
  | Insert_blocks_operation -> "insert-blocks"
  | Delete_blocks_operation -> "delete-blocks"
  | Create_journal_page_operation -> "create-journal-page"
  | Set_task_status_operation -> "set-task-status"
  | Clear_task_status_operation -> "clear-task-status"
  | Publish_asset_operation -> "publish-asset"
  | Set_asset_reference_operation -> "set-asset-reference"
;;

let submission_message batch =
  let txs =
    Overlay.submission_batch_wires batch
    |> List.map (fun wire ->
      Sync_protocol.Client.
        { tx = Overlay.submission_wire_protected_transaction wire
        ; tx_id = Some (Overlay.submission_wire_mutation_id wire)
        ; outliner_op = Some (operation_name (Overlay.submission_wire_operation wire))
        })
  in
  Sync_protocol.Client.Tx_batch
    { client_revision =
        Some (Overlay.Submission_batch_id.to_string (Overlay.submission_batch_id batch))
    ; t_before = Overlay.submission_batch_t_before batch
    ; txs
    }
;;

let pull_target_pending core graph cursor =
  match core.pull_wanted with
  | Some (scope, target) -> scope = graph && Server_cursor.compare target cursor > 0
  | None -> false
;;

let pull_in_progress core =
  match core.current_graph_scope, core.public_state.snapshot.applied_server_t with
  | Some graph, Some cursor ->
    core.force_pull_pending
    || Option.is_some core.pull_owner
    || Option.is_some core.active_authoritative_batch
    || pull_target_pending core graph cursor
  | _ -> false
;;

let settled_sync_phase ?(baseline = false) core =
  if core.execution = Suspended then Offline
  else if Option.is_some core.wanted_websocket then Connecting
  else if pull_in_progress core || (baseline && core.websocket_live) then Pulling
  else Current
;;

let phase_transition core sync_phase =
  let sync_phase = if sync_phase = Current then settled_sync_phase core else sync_phase in
  if core.public_state.snapshot.sync_phase = sync_phase
  then unchanged core
  else (
    let next = set_snapshot core { core.public_state.snapshot with sync_phase } in
    { next; effects = [ publish next ] })
;;

let has_blocked_submissions sync =
  List.exists
    (fun (item : Overlay.submission_descriptor) -> item.state = Overlay.Blocked)
    (Overlay.sync_view_submissions sync)
;;

let queued_submission_eligible (item : Overlay.submission_descriptor) =
  item.state = Overlay.Queued && item.dependency_eligible
;;

let blocked_changes_message =
  "Some local changes could not be synced and are not included in the journal. They \
   remain stored on this device. Do not delete the local graph copy."
;;

let rejection_message (rejection : Sync_protocol.rejection) =
  let reason =
    match rejection.reason with
    | Empty_tx_data -> "empty transaction"
    | Invalid_tx -> "invalid transaction"
    | Invalid_t_before -> "invalid sync version"
    | Db_transact_failed -> "the server could not apply the transaction"
    | Snapshot_upload_in_progress -> "a graph upload is in progress"
    | Stale -> "the graph changed before submission"
  in
  "The server rejected your changes: "
  ^ reason
  ^ ". "
  ^ blocked_changes_message
  ^ Option.fold
      ~none:""
      ~some:(fun detail -> " Details: " ^ detail)
      rejection.error_detail
;;

let pending_outbox_matches core (request : outbox_transition_request) =
  graph_scope_is_current core request.scope
  && Option.exists
       (fun (pending : outbox_transition_request) -> pending.attempt_id = request.attempt_id)
       core.pending_outbox_transition
;;

let pending_authoritative_matches core (request : authoritative_batch) =
  graph_scope_is_current core request.scope.graph
  && Option.is_none core.deferred_authoritative_owner
  && Option.exists
       (fun (pending : authoritative_batch) -> pending.attempt_id = request.attempt_id)
       core.active_authoritative_batch
;;

let plan_submission core =
  if not (websocket_allowed core) then unchanged core else
  match core.sync_view, core.current_graph_scope, core.websocket_live with
  | Some sync, Some scope, true ->
    let descriptors = Overlay.sync_view_submissions sync in
    let recovering =
      List.find_map
        (fun (item : Overlay.submission_descriptor) ->
           match item.state with
           | Overlay.Submitted batch_id
             when Option.fold
                    ~none:true
                    ~some:(Overlay.Submission_batch_id.equal batch_id)
                    core.deferred_authoritative_owner -> Some batch_id
           | Queued
           | Submitted _
           | Accepted_pending_authoritative _
           | Stale_rejected_pending_authoritative _
           | Blocked -> None)
        descriptors
    in
    let barrier_pending =
      List.exists
        (fun (item : Overlay.submission_descriptor) ->
           match item.state with
           | Overlay.Accepted_pending_authoritative _
           | Stale_rejected_pending_authoritative _ -> true
           | Queued | Submitted _ | Blocked -> false)
        descriptors
    in
    let request transition =
      let request =
        { attempt_id = core.next_effect_id
         ; expected = Overlay.sync_view_token sync
        ; key = core.graph_key
        ; scope
        ; transition
        }
      in
      let next =
        set_snapshot
          { core with pending_outbox_transition = Some request
          ; next_effect_id = core.next_effect_id + 1 }
          { core.public_state.snapshot with sync_phase = Submitting }
      in
      { next; effects = [ publish next; Delegate (Apply_outbox_transition request) ] }
    in
    (match core.pending_outbox_transition, core.submission_owner with
     | Some _, _ -> unchanged core
     | None, Some owner ->
       phase_transition
         core
         (if Option.is_some owner.accepted_through then Pulling else Submitting)
     | None, None ->
       if
         Option.is_some core.active_authoritative_batch
         && Option.is_none core.deferred_authoritative_owner
       then phase_transition core Pulling
       else (
         match recovering with
         | Some batch_id -> request (Overlay.Retry_group batch_id)
         | None when barrier_pending || Option.is_some core.active_authoritative_batch ->
           phase_transition core Pulling
         | None ->
           let rec take n acc = function
             | [] -> List.rev acc
             | _ when n = 0 -> List.rev acc
             | (item : Overlay.submission_descriptor) :: rest ->
               if item.operation = Overlay.Delete_blocks_operation
               then if acc = [] then [ item.mutation_id ] else List.rev acc
               else take (n - 1) (item.mutation_id :: acc) rest
           in
           let ids =
             descriptors
             |> List.filter queued_submission_eligible
             |> take core.config.limits.submission_batch_size []
           in
           if ids = []
           then
             if has_blocked_submissions sync
             then (
               let next =
                 set_snapshot
                   core
                   { core.public_state.snapshot with
                     sync_phase = Paused
                   ; last_error =
                       Some
                         (Option.value
                            core.public_state.snapshot.last_error
                            ~default:blocked_changes_message)
                   }
               in
               if next.public_state = core.public_state
               then unchanged core
               else { next; effects = [ publish next ] })
             else phase_transition core Current
           else request (Overlay.Submit_group ids)))
  | _ -> unchanged core
;;

(* Retained observation only; synchronization still uses its existing owners and targets. *)
let note_remote_cursor core graph through =
  let diagnostic_remote_cursor =
    match core.diagnostic_remote_cursor, through with
    | Some (scope, old), Some cursor when scope = graph ->
      Some (graph, if Server_cursor.compare old cursor >= 0 then old else cursor)
    | _, Some cursor -> Some (graph, cursor)
    | previous, None -> previous
  in
  { core with diagnostic_remote_cursor }
;;

let note_pull_target core graph through =
  let core = note_remote_cursor core graph through in
  let previous =
    match core.pull_wanted with
    | Some (scope, target) when scope = graph -> Some target
    | _ -> None
  in
  let target =
    match previous, through with
    | Some old, Some target ->
      Some (if Server_cursor.compare old target >= 0 then old else target)
    | None, target | target, None -> target
  in
  { core with pull_wanted = Option.map (fun target -> graph, target) target }
;;

(* The owner spans send, response, and authoritative COMMIT completion. Timers
   are policy facts: the runner never waits or retries a pull on its own. *)
let request_pull ?through ?(force = false) core =
  match core.current_graph_scope, core.public_state.snapshot.applied_server_t with
  | Some graph, Some cursor when core.websocket_live && websocket_allowed core ->
    let core = note_pull_target core graph through in
    let occupied =
      Option.fold
        ~none:false
        ~some:(fun owner -> connection_is_current core owner.pull_connection)
        core.pull_owner
    in
    if
      occupied
      || Option.is_some core.active_authoritative_batch
      || (core.force_pull_pending && not force
          && not (pull_target_pending core graph cursor)
          && (Option.is_some core.pending_outbox_transition
              || Option.is_some core.submission_owner))
      || not (force || core.force_pull_pending || pull_target_pending core graph cursor)
    then unchanged core
    else (
      let connection = { graph; connection_generation = core.connection_generation } in
      let timer = core.next_effect_id in
      let next =
        set_snapshot
          { core with
            next_effect_id = timer + 1
          ; force_pull_pending = false
          ; pull_owner =
              Some
                { pull_connection = connection
                ; issued_since = cursor
                ; pull_stage = Awaiting_pull_response timer
                }
          }
          { core.public_state.snapshot with sync_phase = Pulling }
      in
      { next
      ; effects =
          (if next.public_state = core.public_state then [] else [ publish next ])
          @ [ Run
                (Send_websocket
                   { scope = connection
                   ; message = Sync_protocol.Client.Pull { since = Some cursor }
                   })
            ; Run
                (Schedule_timer
                   { id = timer
                   ; scope = effect_scope_of_connection connection
                   ; delay_seconds = 30.
                   })
            ]
      })
  | _ -> unchanged core
;;

let record_background_catch_up core connection cursor =
  match core.execution, core.pull_owner with
  | Background lease, Some owner
    when owner.pull_connection = connection
         && not (pull_target_pending core connection.graph cursor) ->
    { core with execution = Background { lease with caught_up_on = Some connection } }
  | _ -> core
;;

let pull_no_progress core (connection : connection_scope) =
  let cursor =
    Option.value core.public_state.snapshot.applied_server_t ~default:Server_cursor.zero
  in
  let core = record_background_catch_up core connection cursor in
  let core = { core with pull_owner = None } in
  if not (pull_target_pending core connection.graph cursor)
  then unchanged { core with pull_retry_delay = 1. }
  else (
    let timer = core.next_effect_id in
    { next =
        { core with
          next_effect_id = timer + 1
        ; pull_owner =
            Some
              { pull_connection = connection
              ; issued_since = cursor
              ; pull_stage = Awaiting_pull_retry timer
              }
        ; pull_retry_delay = min 30. (core.pull_retry_delay *. 2.)
        }
    ; effects =
        [ Run
            (Schedule_timer
               { id = timer
               ; scope = effect_scope_of_connection connection
               ; delay_seconds = core.pull_retry_delay
               })
        ]
    })
;;

let outbox_transition_applied core (result : outbox_transition_result) =
  if
    not (pending_outbox_matches core result.request)
    || result.request.transition <> result.commit.transition
  then unchanged core
  else (
    let transition_batch_id =
      match result.commit.transition with
      | Overlay.Retry_group _ -> None
      | Accept_group { batch_id; _ } | Reject_group { batch_id; _ } -> Some batch_id
      | Submit_group _ -> None
    in
    let resumes_deferred =
      match core.deferred_authoritative_owner, transition_batch_id with
      | Some awaited, Some observed -> Overlay.Submission_batch_id.equal awaited observed
      | None, _ | Some _, None -> false
    in
    let submission_owner =
      match result.commit.transition, core.submission_owner with
      | (Overlay.Reject_group { batch_id; _ } | Accept_group { batch_id; _ }), Some owner
        when Overlay.Submission_batch_id.equal batch_id owner.batch_id -> None
      | (Submit_group _ | Retry_group _ | Accept_group _ | Reject_group _), owner -> owner
    in
    let core =
      { core with
        pending_outbox_transition = None
      ; sync_view = Some result.sync
      ; submission_owner
      ; deferred_authoritative_owner =
          (if resumes_deferred then None else core.deferred_authoritative_owner)
      }
    in
    let core, resume_effects =
      match resumes_deferred, core.active_authoritative_batch with
      | true, Some batch ->
        let batch = { batch with attempt_id = core.next_effect_id } in
        ( { core with active_authoritative_batch = Some batch
                    ; next_effect_id = core.next_effect_id + 1 }
        , [ Delegate (Apply_authoritative_batch batch) ] )
      | false, _ | true, None -> core, []
    in
    match result.commit.submission_batch, core.current_graph_scope with
    | Some _, Some _ when not core.websocket_live -> unchanged core
    | Some batch, Some graph ->
      let connection = { graph; connection_generation = core.connection_generation } in
      let mutation_ids =
        Overlay.submission_batch_wires batch
        |> List.map Overlay.submission_wire_mutation_id
      in
      let next =
        { core with
          next_effect_id = core.next_effect_id + 1
        ; submission_owner =
            Some
              { batch_id = Overlay.submission_batch_id batch
              ; mutation_ids
              ; connection
              ; accepted_through = None
              ; response_timer = Some core.next_effect_id
              }
        }
      in
      { next
      ; effects =
          resume_effects
          @ [ Run
                (Send_websocket { scope = connection; message = submission_message batch })
            ; Run
                (Schedule_timer
                   { id = core.next_effect_id
                   ; scope = effect_scope_of_connection connection
                   ; delay_seconds = 30.
                   })
            ]
      }
    | _ ->
      let next =
        let sync_phase =
          if core.execution = Suspended then Offline
          else if Option.is_some core.wanted_websocket then Connecting
          else Current
        in
        set_snapshot core { core.public_state.snapshot with sync_phase }
      in
      if resume_effects <> []
      then (
        let next =
          set_snapshot next { next.public_state.snapshot with sync_phase = Pulling }
        in
        { next; effects = resume_effects })
      else (
        match result.commit.transition with
        | Overlay.Accept_group _ | Reject_group _ ->
          let through =
            match result.commit.transition with
            | Overlay.Accept_group { barrier; _ } -> Some barrier.through
            | Reject_group { resolution = Stale { through }; _ } -> Some through
            | Reject_group { resolution = Definitive { partition; _ }; _ } ->
              Option.map
                (fun (barrier : Overlay.acceptance_barrier) -> barrier.through)
                partition.acceptance_barrier
            | Submit_group _ | Retry_group _ -> None
          in
          let demanded =
            match next.current_graph_scope with
            | Some graph -> note_pull_target next graph through
            | None -> next
          in
          let next =
            set_snapshot
              demanded
              { demanded.public_state.snapshot with
                sync_phase =
                  settled_sync_phase ~baseline:(Option.is_none through) demanded
              }
          in
          (match result.commit.transition with
           | Reject_group { resolution = Stale _; _ } when not (pull_in_progress next) ->
             (* The checkpoint already covers the rejection. No pull completion
                will arrive to replan the requeued writes. *)
             let planned = plan_submission next in
             if planned.effects = []
             then { planned with effects = [ publish planned.next ] }
             else planned
           | _ ->
             let pulled = request_pull ?through ~force:(Option.is_none through) next in
             { pulled with effects = publish pulled.next :: pulled.effects })
        | Submit_group _ | Retry_group _ ->
          let planned = plan_submission next in
          { next = planned.next; effects = publish next :: planned.effects }))
;;

let websocket_opened core connection =
  if (not (connection_is_current core connection)) || core.websocket_live
  then unchanged core
  else request_pull ~force:true { core with websocket_live = true }
;;

let authoritative_input core t checksum_value txs =
  let current = core.public_state.snapshot.applied_server_t in
  let ahead cursor =
    Option.fold
      ~none:true
      ~some:(fun current -> Server_cursor.compare cursor current > 0)
      current
  in
  let txs = List.filter (fun tx -> ahead tx.Sync_protocol.Server.t) txs in
  if
    txs = []
    && Option.fold
         ~none:true
         ~some:(fun current -> Server_cursor.compare t current >= 0)
         current
  then Ok None
  else (
    let rec encode acc = function
      | [] -> Ok (List.rev acc)
      | tx :: rest ->
        (match
           Overlay.encoded_transaction_of_string
             ~maximum_bytes:core.config.limits.maximum_websocket_downlink_bytes
             tx.Sync_protocol.Server.tx
         with
         | Error failure -> Error (authoritative_input_error_message failure)
         | Ok transaction ->
           encode
             (Overlay.authoritative_transaction ~cursor:tx.t ~transaction :: acc)
             rest)
    in
    Result.bind (encode [] txs) (fun transactions ->
      let checksum =
        match checksum_value with
        | None -> Ok None
        | Some value -> Result.map Option.some (checksum value)
      in
      Result.bind checksum (fun checksum ->
        Overlay.authoritative_batch
          ~maximum_count:4096
          ~maximum_bytes:core.config.limits.maximum_websocket_downlink_bytes
          ~transactions
          ~through:t
          ~checksum
        |> Result.map Option.some
        |> Result.map_error authoritative_input_error_message)))
;;

let enqueue_authoritative core batch =
  let core = { core with next_effect_id = core.next_effect_id + 1 } in
  match core.active_authoritative_batch with
  | None ->
    { next = { core with active_authoritative_batch = Some batch }
    ; effects = [ Delegate (Apply_authoritative_batch batch) ]
    }
  | Some _ ->
    { next = { core with queued_authoritative_batch = Some batch }; effects = [] }
;;

let apply_accept core owner t checksum_value =
  match core.sync_view, checksum_value with
  | Some sync, Some checksum_value ->
    let through = t in
    (match checksum checksum_value with
     | Error _ -> fail core During_catalog "invalid acceptance checksum"
     | Ok checksum ->
       let core = note_remote_cursor core owner.connection.graph (Some t) in
       let request =
         { attempt_id = core.next_effect_id
         ; expected = Overlay.sync_view_token sync
         ; key = core.graph_key
         ; scope = owner.connection.graph
         ; transition =
             Overlay.Accept_group
               { batch_id = owner.batch_id; barrier = Overlay.{ through; checksum } }
         }
       in
       { next =
           { core with
             pending_outbox_transition = Some request
          ; next_effect_id = core.next_effect_id + 1
           ; submission_owner =
               Some { owner with accepted_through = Some t; response_timer = None }
           }
       ; effects = [ Delegate (Apply_outbox_transition request) ]
       })
  | _ -> fail core During_catalog "invalid acceptance barrier"
;;

let apply_rejection core owner rejection =
  match core.sync_view with
  | None -> unchanged core
  | Some sync ->
    let uuid_equal = Logseq_db_types.Graph_types.Uuid.equal in
    let rec consume_prefix members prefix =
      match members, prefix with
      | rest, [] -> Ok rest
      | member :: members, item :: prefix when uuid_equal member item ->
        consume_prefix members prefix
      | [], _ :: _ | _ :: _, _ :: _ ->
        Error "rejection accepted IDs are not a batch prefix"
    in
    let partition () =
      Result.bind
        (consume_prefix owner.mutation_ids rejection.Sync_protocol.success_tx_ids)
        (fun remaining ->
           match rejection.failed_tx_id, remaining with
           | Some failed, expected :: suffix when uuid_equal failed expected ->
             Ok (Some failed, suffix)
           | None, expected :: suffix when rejection.success_tx_ids = [] ->
             Ok (Some expected, suffix)
           | Some _, _ -> Error "rejection failed ID is not the next submitted member"
           | None, _ -> Error "rejection omitted the failed submitted member")
    in
    let acceptance_barrier () =
      match rejection.success_tx_ids with
      | [] -> Ok None
      | _ :: _ ->
        (match rejection.t, rejection.checksum with
         | Some through, Some checksum_value ->
           Result.map
             (fun checksum -> Some Overlay.{ through; checksum })
             (checksum checksum_value)
         | _ -> Error "partial rejection omitted its acceptance barrier")
    in
    let reason =
      match rejection.Sync_protocol.reason with
      | Sync_protocol.Empty_tx_data | Invalid_tx | Invalid_t_before ->
        Overlay.Invalid_request
      | Db_transact_failed when rejection.missing_block_uuids <> [] ->
        Overlay.Missing_dependencies
      | Db_transact_failed | Snapshot_upload_in_progress -> Overlay.Operational_failure
      | Stale -> Overlay.Operational_failure
    in
    let resolution =
      match rejection.Sync_protocol.reason, rejection.t with
      | Sync_protocol.Stale, Some through -> Ok (Overlay.Stale { through })
      | Stale, None -> Error "stale rejection omitted cursor"
      | _, _ ->
        Result.bind (partition ()) (fun (failed_member, unexecuted_suffix) ->
          Result.map
            (fun acceptance_barrier ->
               Overlay.Definitive
                 { reason
                 ; partition =
                     { accepted_prefix = rejection.success_tx_ids
                     ; failed_member
                     ; unexecuted_suffix
                     ; acceptance_barrier
                     ; missing_uuids = rejection.missing_block_uuids
                     ; diagnostics = Option.to_list rejection.error_detail
                     }
                 })
            (acceptance_barrier ()))
    in
    (match resolution with
     | Error message -> fail core During_catalog message
     | Ok resolution ->
       let core = note_remote_cursor core owner.connection.graph rejection.t in
       let request =
         { attempt_id = core.next_effect_id
         ; expected = Overlay.sync_view_token sync
         ; key = core.graph_key
         ; scope = owner.connection.graph
         ; transition = Overlay.Reject_group { batch_id = owner.batch_id; resolution }
         }
       in
       let next =
         { core with
           pending_outbox_transition = Some request
          ; next_effect_id = core.next_effect_id + 1
         ; submission_owner = Some { owner with response_timer = None }
         }
       in
       let next, feedback =
         match resolution with
         | Overlay.Stale _ -> next, []
         | Definitive _ ->
           let next =
             set_snapshot
               next
               { next.public_state.snapshot with
                 last_error_attention = Some Requires_attention
               ; last_error = Some (rejection_message rejection)
               }
           in
           next, [ publish next ]
       in
       { next; effects = feedback @ [ Delegate (Apply_outbox_transition request) ] })
;;

let websocket_message core connection message =
  if (not (connection_is_current core connection)) || not core.websocket_live
  then unchanged core
  else (
    match message with
    | Sync_protocol.Server.Pull_ok { t; checksum; txs } ->
      let accepting =
        Option.fold
          ~none:(Option.is_none core.active_authoritative_batch)
          ~some:(fun owner ->
            owner.pull_connection = connection
            && Server_cursor.compare t owner.issued_since >= 0
            &&
            match owner.pull_stage with
            | Awaiting_pull_response _ -> true
            | _ -> false)
          core.pull_owner
      in
      if not accepting
      then unchanged core
      else (
        let core = note_pull_target core connection.graph (Some t) in
        match authoritative_input core t checksum txs with
        | Error message -> fail core During_catalog message
        | Ok None ->
          let completed = pull_no_progress core connection in
          let next =
            set_snapshot
              completed.next
              { core.public_state.snapshot with
                sync_phase = settled_sync_phase completed.next
              }
          in
          let planned = plan_submission next in
          { next = planned.next
          ; effects = (publish next :: completed.effects) @ planned.effects
          }
        | Ok (Some input) ->
          let core =
            { core with
              pull_owner =
                Option.map
                  (fun owner -> { owner with pull_stage = Applying_pull })
                  core.pull_owner
            }
          in
          enqueue_authoritative
            core
            { attempt_id = core.next_effect_id
            ; input
            ; key = core.graph_key
            ; scope = connection
            ; presentation_generation =
                core.public_state.snapshot.startup.presentation_generation
            ; lifecycle_generation = core.lifecycle_generation
            })
    | Tx_batch_ok { t; checksum } ->
      (match core.submission_owner with
       | Some owner when owner.connection = connection ->
         apply_accept core owner t checksum
       | _ -> unchanged core)
    | Tx_reject rejection ->
      (match core.submission_owner with
       | Some owner when owner.connection = connection ->
         apply_rejection core owner rejection
       | _ -> unchanged core)
    | Hello { t; _ } | Changed { t } -> request_pull ~through:t core
    | Error { message } -> fail core During_catalog ("sync server error: " ^ message)
    | Online_users _ | Presence _ | Pong -> unchanged core)
;;

let authoritative_applied core (result : authoritative_commit_result) =
  if
    not (pending_authoritative_matches core result.request)
  then unchanged core
  else (
    let applied_server_t = result.commit.checkpoint in
    let receipt_mutation_id (receipt : Overlay.mutation_receipt) =
      match receipt with
      | Applied_receipt { mutation_id; _ }
      | No_change_receipt { mutation_id; _ }
      | Discarded_receipt { mutation_id; _ } -> mutation_id
      | Remote_won_receipt receipt -> receipt.mutation_id
    in
    let owner =
      match core.submission_owner with
      | Some owner ->
        let retains =
          List.exists
            (fun (receipt : Overlay.terminal_receipt) ->
               match receipt.transport_disposition with
               | Overlay.Retain_terminal_owner_until_response batch_id ->
                 Overlay.Submission_batch_id.equal batch_id owner.batch_id
               | No_transport_owner | Clear_transport_owner -> false)
            result.commit.terminal_receipts
        in
        let clears =
          List.exists
            (fun (receipt : Overlay.terminal_receipt) ->
               receipt.transport_disposition = Overlay.Clear_transport_owner
               && List.exists
                    (Logseq_db_types.Graph_types.Uuid.equal
                       (receipt_mutation_id receipt.receipt))
                    owner.mutation_ids)
            result.commit.terminal_receipts
        in
        if retains
        then Some { owner with accepted_through = None }
        else if clears
        then None
        else (
          match owner.accepted_through with
          | Some through when Server_cursor.compare applied_server_t through >= 0 -> None
          | _ -> Some owner)
      | None -> None
    in
    let queued = core.queued_authoritative_batch in
    let core = record_background_catch_up core result.request.scope applied_server_t in
    let core =
      set_snapshot
        { core with
          sync_view = Some result.sync
        ; submission_owner = owner
        ; pull_owner = None
        ; pull_retry_delay = 1.
        ; active_authoritative_batch = None
        ; queued_authoritative_batch = None
        ; deferred_authoritative_owner = None
        }
        { core.public_state.snapshot with
          sync_phase = Current
        ; applied_server_t = Some applied_server_t
        ; last_error =
            (if has_blocked_submissions result.sync
             then core.public_state.snapshot.last_error
             else None)
        }
    in
    let core =
      set_snapshot
        core
        { core.public_state.snapshot with sync_phase = settled_sync_phase core }
    in
    let planned = plan_submission core in
    let next, queued_effects =
      match queued with
      | Some batch ->
        ( { planned.next with active_authoritative_batch = Some batch }
        , [ Delegate (Apply_authoritative_batch batch) ] )
      | None -> planned.next, []
    in
    let pulled = request_pull next in
    { pulled with
      effects = (publish core :: planned.effects) @ queued_effects @ pulled.effects
    })
;;

let authoritative_deferred core (result : authoritative_deferred_result) =
  if
    not (pending_authoritative_matches core result.request)
  then unchanged core
  else if core.execution = Suspended || Option.is_some core.wanted_websocket
  then unchanged { core with active_authoritative_batch = None }
  else (
    let (Overlay.Await_submission_outcome batch_id) = result.defer in
    match core.submission_owner with
    | Some owner when Overlay.Submission_batch_id.equal owner.batch_id batch_id ->
      unchanged { core with deferred_authoritative_owner = Some batch_id }
    | None ->
      let durable =
        Option.fold
          ~none:false
          ~some:(fun sync ->
            List.exists
              (fun (item : Overlay.submission_descriptor) ->
                 item.state = Overlay.Submitted batch_id)
              (Overlay.sync_view_submissions sync))
          core.sync_view
      in
      if durable || Option.is_some core.pending_outbox_transition
      then plan_submission { core with deferred_authoritative_owner = Some batch_id }
      else fail core During_catalog "authoritative defer owner mismatch"
    | Some _ -> fail core During_catalog "authoritative defer owner mismatch")
;;

let pending_is_network (Pending_effect ticket) =
  match ticket.kind with
  | Fetch_catalog_kind | Fetch_snapshot_baseline_kind | Fetch_snapshot_metadata_kind
  | Download_snapshot_kind | Fetch_e2ee_graph_key_kind | Fetch_e2ee_user_keys_kind -> true
  | Load_catalog_kind | Save_catalog_kind | Load_and_unlock_graph_key_kind
  | Fetch_and_unlock_graph_key_kind | Unlock_private_key_kind | Delete_account_secrets_kind
  | Encrypt_protected_values_kind | Decrypt_protected_values_kind -> false
;;

let consume_ticket : type a. t -> a effect_ticket -> t option =
  fun core ticket ->
  let rec loop kept = function
    | [] -> None
    | Pending_effect candidate :: rest when candidate.id = ticket.id ->
      Some { core with pending_effects = List.rev_append kept rest }
    | item :: rest -> loop (item :: kept) rest
  in
  loop [] core.pending_effects
;;

let snapshot_ticket_is_current : type a. t -> a effect_ticket -> bool =
  fun core ticket ->
  let current scope = graph_scope_is_current core scope
    && ticket.scope = effect_scope_of_graph scope in
  match ticket.kind with
  | Fetch_snapshot_metadata_kind ->
    (match core.bootstrap with
     | Awaiting_snapshot_metadata (scope, id) -> current scope && ticket.id = id
     | _ -> false)
  | Download_snapshot_kind ->
    (match core.bootstrap with
     | Downloading_snapshot request -> current request.scope && ticket.id = request.download_id
     | _ -> false)
  | Fetch_snapshot_baseline_kind ->
    Option.fold ~none:false ~some:current (bootstrap_scope core.bootstrap)
  | Fetch_e2ee_graph_key_kind ->
    (match core.unlock_preparation with
     | Fetching_graph_key (scope, id) -> current scope && id = ticket.id
     | _ -> false)
  | Fetch_e2ee_user_keys_kind ->
    (match core.unlock_preparation with
     | Fetching_user_keys (scope, _, id) -> current scope && id = ticket.id
     | _ -> false)
  | Unlock_private_key_kind | Fetch_and_unlock_graph_key_kind ->
    (match core.public_state.snapshot.unlock with
     | Unlock_running submission | Unlock_cancelled submission ->
       current submission.challenge.challenge_scope
       && (match submission.stage with
           | Private_key id | Graph_key id -> id = ticket.id
           | Attachment -> false)
     | _ -> false)
  | _ -> true
;;

let graph_key_loaded core key =
  match core.current_graph_scope with
  | Some scope when graph_key_handle_scope key = scope ->
    (match core.pending_graph_open with
     | Some request when request.scope = scope ->
       { next =
           { core with
             graph_key = Some key
           ; pending_graph_open = None
           ; pending_attachment = Some request
           }
       ; effects = [ Delegate (Attach_graph request) ]
       }
     | None ->
       let core = { core with graph_key = Some key } in
       (match core.bootstrap with
        | Awaiting_snapshot_key download -> begin_snapshot_download core download
        | _ -> begin_snapshot_bootstrap core scope)
     | Some _ -> unchanged core)
  | None | Some _ ->
    fail core During_e2ee "graph key handle is outside the selected graph scope"
;;

let clear_selected_graph_for_catalog core catalog =
  let previous_scope = core.current_graph_scope in
  let startup =
    { core.public_state.snapshot.startup with
      catalog_loading = false
    ; awaiting_selection = true
    ; restoring_local = false
    ; bootstrapping = false
    ; awaiting_e2ee_password = false
    ; failure = None
    ; graph_generation = core.public_state.snapshot.startup.graph_generation + 1
    }
  in
  let snapshot =
    { local_deletion = None
    ; sync_phase = Offline
    ; catalog
    ; resident_graphs = []
    ; selected_graph = None
    ; applied_server_t = None
    ; timeline_presentation_pending = false
    ; unlock = Unlock_inactive
    ; startup
    ; last_error = None
    ; last_error_attention = None
    }
  in
  let next =
    set_snapshot
      { (reset_graph_operations core) with
        pending_effects = []
      ; cached_selected_graph = None
      ; selected_graph_value = None
      ; current_graph_scope = None
      ; pending_selected_download = None
      ; pending_mirror_inspection = None
      ; websocket_live = false
      }
      snapshot
  in
  let teardown =
    Option.fold
      ~none:[]
      ~some:(fun scope ->
        [ Run (Cancel_effects (effect_scope_of_graph scope))
        ; Delegate (Detach_graph scope)
        ])
      previous_scope
  in
  { next; effects = teardown @ [ publish next ] }
;;

let catalog_refreshed core catalog =
  match core.public_state.snapshot.selected_graph with
  | Some selected_graph ->
    (match graph_in_catalog catalog selected_graph with
     | None -> clear_selected_graph_for_catalog core catalog
     | Some graph ->
       let snapshot = clear_reconciliation_failure core.public_state.snapshot in
       let startup =
         { snapshot.startup with catalog_loading = false; awaiting_selection = false }
       in
       let next =
         set_snapshot
           { core with
             cached_selected_graph = Some selected_graph
           ; selected_graph_value = Some graph
           }
           { snapshot with catalog; startup }
       in
       { next; effects = [ publish next ] })
  | None ->
    let cached_selected_graph =
      Option.bind core.cached_selected_graph (fun graph_id ->
        Option.map (fun _ -> graph_id) (graph_in_catalog catalog graph_id))
    in
    let startup =
      { core.public_state.snapshot.startup with
        catalog_loading = false
      ; awaiting_selection = true
      ; restoring_local = false
      ; failure = None
      }
    in
    let next =
      set_snapshot
        { core with cached_selected_graph }
        { core.public_state.snapshot with
          catalog
        ; selected_graph = None
        ; startup
        ; last_error = None
        }
    in
    { next; effects = [ publish next ] }
;;

let apply_fetched_catalog core catalog =
  let refreshed = catalog_refreshed core catalog in
  let next, save = save_cache refreshed.next in
  { next; effects = refreshed.effects @ save }
;;

let complete_catalog_load core cache =
  let catalog, cached_selected_graph =
    match core.user_id, cache with
    | Some user_id, Some cache when String.equal user_id cache.cache_user_id ->
      let catalog = cache.cache_graphs in
      let cached_selected_graph =
        Option.bind cache.cache_selected_graph (fun graph_id ->
          Option.map (fun _ -> graph_id) (graph_in_catalog catalog graph_id))
      in
      catalog, cached_selected_graph
    | None, _ | Some _, None | Some _, Some _ -> [], None
  in
  let startup =
    { core.public_state.snapshot.startup with
      restoring_local = false
    ; awaiting_selection = true
    }
  in
  let loaded =
    set_snapshot
      { core with catalog_cache_loading = false; cached_selected_graph
        ; restored_residents = Option.bind cache (fun cache -> cache.cache_resident_graphs) }
      { core.public_state.snapshot with catalog; selected_graph = None; startup }
  in
  let restored =
    match cached_selected_graph with
    | Some graph_id -> select_graph_transition loaded ~persist:false graph_id
    | None -> { next = loaded; effects = [ publish loaded ] }
  in
  if restored.next.deferred_catalog_reconciliation
  then (
    let requested = request_catalog_reconciliation restored.next in
    { next = requested.next; effects = restored.effects @ requested.effects })
  else if catalog=[] then
    local_unavailable restored.next Local_catalog_unavailable "No local graph catalog is available. Refresh graphs to connect."
  else restored
;;

let deletion_failed ?source core stage =
  let core = match source with
    | None -> core
    | Some source ->
      let operation, reason = match stage with
        | Closing_graph -> "closeDatabase", "closeFailed"
        | Deleting_mirror -> "deleteMirror", "deleteFailed"
        | Clearing_selection -> "saveCatalog", "persistenceFailed" in
      let diagnostic = Logseq_db_types.Failure_diagnostic.of_source
        ~operation ~reason source in
      let groups = core.public_state.diagnostics.groups in
      let entries = List.concat_map (fun group ->
        if group.title = "Sync errors" then group.entries else []) groups in
      let group = { title = "Sync errors"; entries =
        (operation, Logseq_db_types.Failure_diagnostic.message diagnostic)
        :: List.remove_assoc operation entries } in
      { core with public_state = { core.public_state with diagnostics =
        { groups = group :: List.filter (fun group -> group.title <> "Sync errors") groups } } }
  in
  let message =
    match stage with
    | Closing_graph -> "Local graph close failed."
    | Deleting_mirror -> "Local graph deletion failed. Try again."
    | Clearing_selection -> "Clearing the saved graph selection failed."
  in
  let next =
    set_snapshot
      { core with deletion_scope = None }
      { core.public_state.snapshot with
        local_deletion = None
      ; last_error_attention = Some Requires_attention
      ; last_error = Some message
      }
  in
  { next; effects = [ publish next ] }
;;

let deletion_selection_saved core =
  match core.public_state.snapshot.local_deletion with
  | Some (Deletion_in_progress Clearing_selection) ->
    let snapshot = core.public_state.snapshot in
    let next =
      set_snapshot
        { core with deletion_scope = None }
        { snapshot with
          local_deletion = None
        ; startup = { snapshot.startup with awaiting_selection = true }
        }
    in
    { next; effects = [ publish next ] }
  | None | Some _ -> unchanged core
;;

let complete_runner : type a. t -> a effect_ticket -> a -> transition =
  fun core ticket value ->
  match ticket.kind with
  | Load_catalog_kind -> complete_catalog_load core value
  | Save_catalog_kind -> deletion_selection_saved core
  | Fetch_catalog_kind -> apply_fetched_catalog core value
  | Fetch_snapshot_baseline_kind ->
    (match bootstrap_scope core.bootstrap with
     | Some scope when graph_scope_is_current core scope -> begin_snapshot_bootstrap core scope
     | _ -> unchanged core)
  | Fetch_snapshot_metadata_kind ->
    (match core.bootstrap with
     | Awaiting_snapshot_metadata (scope, attempt_id) ->
       let { uri; cursor = metadata_cursor } = value in
       let core = note_remote_cursor core scope (Some metadata_cursor) in
       let request =
         { scope; uri; metadata_cursor; attempt_id; download_id = core.next_effect_id
         ; expected_bytes = None
         ; maximum_bytes = core.config.limits.maximum_artifact_bytes }
       in
       (match core.selected_graph_value with
        | Some graph when graph.encrypted ->
          (match core.graph_key with
           | Some key when graph_key_handle_scope key = scope ->
             begin_snapshot_download core request
           | None | Some _ ->
             let core = { core with bootstrap = Awaiting_snapshot_key request } in
             let next, key_request = issue_request core (Load_and_unlock_graph_key scope) in
             { next; effects = [ Run key_request ] })
        | Some _ | None -> begin_snapshot_download core request)
     | _ -> unchanged core)
  | Download_snapshot_kind ->
    (match core.bootstrap, core.selected_graph_value with
     | Downloading_snapshot request, Some graph
       when graph_scope_is_current core request.scope
            && value.download.attempt_id = request.attempt_id
            && value.download = request ->
       let key = if graph.encrypted then core.graph_key else None in
       (match key with
        | None when graph.encrypted ->
          fail core During_bootstrap "encrypted snapshot requires a graph key handle"
        | Some key when graph_key_handle_scope key <> request.scope ->
          fail core During_bootstrap "graph key handle is outside the selected graph scope"
        | _ ->
          let activation =
            { artifact = value; scope = request.scope
            ; applied_server_t = request.metadata_cursor; key }
          in
          { next = { core with bootstrap = Activating_snapshot activation }
          ; effects = [ Delegate (Activate_snapshot activation) ] })
     | Downloading_snapshot _, _ ->
       fail core During_bootstrap "snapshot artifact is outside the active attempt"
     | _ -> unchanged core)
  | Load_and_unlock_graph_key_kind -> graph_key_loaded core value
  | Fetch_e2ee_graph_key_kind ->
    (match core.unlock_preparation with
     | Fetching_graph_key (scope, _) ->
       let core = { core with unlock_preparation =
         Fetching_user_keys (scope, value, core.next_effect_id) } in
       let next, request = issue_request core (Fetch_e2ee_user_keys scope.account) in
       { next; effects = [ Run request ] }
     | _ -> unchanged core)
  | Fetch_e2ee_user_keys_kind ->
    (match core.unlock_preparation with
     | Fetching_user_keys (scope, encrypted_graph_key, _) ->
       let challenge = { challenge_scope = scope; challenge_id = ticket.id
         ; encrypted_graph_key; private_key_package = value } in
       let next = set_snapshot { core with unlock_preparation = No_unlock_preparation }
         { core.public_state.snapshot with unlock = Unlock_challenge challenge; last_error = None
           ; startup = { core.public_state.snapshot.startup with failure = None } } in
       { next; effects = [ publish next ] }
     | _ -> unchanged core)
  | Unlock_private_key_kind ->
    (match core.public_state.snapshot.unlock with
     | (Unlock_running submission | Unlock_cancelled submission) as phase ->
       let scope = submission.challenge.challenge_scope in
       let submission = { submission with stage = Graph_key core.next_effect_id } in
       let unlock = match phase with Unlock_cancelled _ -> Unlock_cancelled submission
         | _ -> Unlock_running submission in
       let core = set_snapshot core { core.public_state.snapshot with unlock } in
       let next, request = issue_request core (Fetch_and_unlock_graph_key
         { scope; encrypted_graph_key = submission.challenge.encrypted_graph_key }) in
       { next; effects = [ Run request ] }
     | _ -> unchanged core)
  | Fetch_and_unlock_graph_key_kind ->
    let unlock = match core.public_state.snapshot.unlock with
      | Unlock_running submission -> Unlock_running { submission with stage = Attachment }
      | Unlock_cancelled submission -> Unlock_cancelled { submission with stage = Attachment }
      | phase -> phase in
    let core = set_snapshot core { core.public_state.snapshot with unlock } in
    graph_key_loaded core value
  | Delete_account_secrets_kind -> unchanged core
  | Encrypt_protected_values_kind -> unchanged core
  | Decrypt_protected_values_kind -> unchanged core
;;

let consume_completion core = function
  | Asset_completion _ | Asset_cleanup_completion _ | Protected_completion _ -> unchanged core
  | Completion (ticket, result) ->
    (match consume_ticket core ticket with
     | None -> unchanged core
     | Some core when not (snapshot_ticket_is_current core ticket) -> unchanged core
     | Some core ->
       (match result with
        | Ok value -> complete_runner core ticket value
        | Error (Effect_failed message | Crypto_failed (_, message)) ->
          let source = message in
          let message = match Logseq_db_types.Failure_diagnostic.decode source with
            | Some diagnostic -> Logseq_db_types.Failure_diagnostic.message diagnostic
            | None -> message in
          (match ticket.kind with
           | Save_catalog_kind ->
             (* Keep the existing advisory/deletion outcome. Only the safe
                diagnostics projection retains the producer's specific cause. *)
             let diagnostic = Logseq_db_types.Failure_diagnostic.of_source
               ~operation:"saveCatalog" ~reason:"persistenceFailed" source in
             let group =
               { title = "Sync errors"
               ; entries =
                   [ "saveCatalog",
                     "saveCatalog · phase=catalog · code=catalog.save.failed · " ^
                     "Local graph selection could not be saved. Retry by " ^
                     "refreshing or selecting the graph again. " ^
                     Logseq_db_types.Failure_diagnostic.message diagnostic
                   ]
               } in
             let next = { core with public_state =
               { core.public_state with diagnostics =
                 { groups = group :: List.filter
                   (fun g -> g.title <> group.title) core.public_state.diagnostics.groups } } } in
             (match core.public_state.snapshot.local_deletion with
              | Some (Deletion_in_progress Clearing_selection) ->
                deletion_failed next Clearing_selection
              | None | Some _ -> { next; effects = [ publish next ] })
           | Load_catalog_kind ->
             fail
               { core with
                 catalog_cache_loading = false
               ; deferred_catalog_reconciliation = false
               }
               During_catalog
               message
           | Load_and_unlock_graph_key_kind ->
             (match core.current_graph_scope with
              | Some scope when network_allowed core ->
                (match core.pending_graph_open, core.bootstrap with
                 | None, No_bootstrap -> begin_snapshot_bootstrap core scope
                 | _ -> begin_e2ee_key_access core scope)
              | Some _ -> local_unavailable core Local_key_unavailable "The local encryption key is unavailable. Connect to recover access."
              | None -> unchanged core)
           | Unlock_private_key_kind when core.public_state.snapshot.startup.network_phase = Local_only ->
             fail core During_e2ee message
           | Unlock_private_key_kind ->
             (match core.public_state.snapshot.unlock with
              | Unlock_running submission ->
                let failed = fail core During_e2ee message in
                (* Reuse the key material with a fresh challenge identity.
                   The manager can coalesce running and failure snapshots. *)
                let challenge = { submission.challenge with challenge_id = submission.operation_id } in
                let next = set_snapshot { failed.next with bootstrap = core.bootstrap }
                  { failed.next.public_state.snapshot with
                    unlock = Unlock_failed (Retry_password (challenge, message)) } in
                { next; effects = [ publish next ] }
              | _ -> fail core During_e2ee message)
           | Fetch_e2ee_graph_key_kind
           | Fetch_e2ee_user_keys_kind
           | Fetch_and_unlock_graph_key_kind -> fail core During_e2ee message
           | Delete_account_secrets_kind ->
             cleanup_failed core "account secret cleanup failed"
           | Fetch_snapshot_baseline_kind
           | Fetch_snapshot_metadata_kind
           | Download_snapshot_kind -> fail core During_bootstrap message
           | _ -> fail core During_catalog message)))
;;

let websocket_closed core connection termination =
  let message, last_error_attention =
    match termination with
    | Recoverable_close { message; attention } -> message, Option.map (fun _ -> attention) message
    | Local_close -> None, None
    | Authentication_failure message | Protocol_failure message -> Some message, Some Requires_attention
  in
  if not (connection_is_current core connection)
  then unchanged core
  else (
    let next =
      set_snapshot
        { core with
          websocket_live = false
        ; pull_owner = None
        ; submission_owner = None
        ; pull_retry_delay = 1.
        ; active_authoritative_batch = admitted_authoritative_write core
        ; queued_authoritative_batch = None
        ; deferred_authoritative_owner = None
        }
        { core.public_state.snapshot with sync_phase = Offline; last_error = message; last_error_attention }
    in
    { next; effects = [ publish next ] })
;;

let return_to_graph_picker core =
  let detach =
    Option.fold
      ~none:[]
      ~some:(fun scope -> [ Delegate (Detach_graph scope) ])
      core.current_graph_scope
  in
  let startup =
    { core.public_state.snapshot.startup with
      awaiting_selection = true
    ; catalog_loading = false
    ; restoring_local = false
    ; bootstrapping = false
    ; awaiting_e2ee_password = false
    ; failure = None
    ; graph_generation = core.public_state.snapshot.startup.graph_generation + 1
    ; presentation_generation =
        core.public_state.snapshot.startup.presentation_generation + 1
    }
  in
  let next =
    set_snapshot
      { (reset_graph_operations core) with
        selected_graph_value = None
      ; current_graph_scope = None
      ; pending_selected_download = None
      ; pending_mirror_inspection = None
      ; pending_effects = []
      ; websocket_live = false
      }
      { core.public_state.snapshot with
        sync_phase = Offline
      ; selected_graph = None
      ; applied_server_t = None
      ; timeline_presentation_pending = false
      ; startup
      ; last_error = None
      }
  in
  let cancel =
    Option.fold
      ~none:[]
      ~some:(fun scope -> [ Run (Cancel_effects (effect_scope_of_graph scope)) ])
      core.current_graph_scope
  in
  { next; effects = cancel @ detach @ [ publish next ] }
;;

let scoped_error_is_current core (error : scoped_error) =
  Option.fold
    ~none:false
    ~some:(fun (scope : graph_scope) -> effect_scope_of_graph scope = error.scope)
    core.current_graph_scope
;;

let inspect_sync core scope =
  match core.pending_sync_inspection with
  | None ->
    { next = { core with pending_sync_inspection = Some scope }
    ; effects = [ Delegate (Inspect_sync scope) ]
    }
  | Some _ -> unchanged core
;;

let begin_local_deletion core graph_id =
  let snapshot = core.public_state.snapshot in
  match core.user_id, graph_in_catalog snapshot.catalog graph_id with
  | Some user_id, Some _
    when snapshot.startup.authenticated
      && snapshot.selected_graph <> Some graph_id
      && snapshot.local_deletion = None
      && not snapshot.startup.restoring_local
      && not snapshot.startup.bootstrapping
      && not snapshot.startup.awaiting_e2ee_password
      && core.pending_attachment = None
      && not (bootstrap_downloading core.bootstrap) ->
    let account = account_scope core user_id in
    (* A private flight identity leaves the live graph's generations untouched. *)
    let account = { account with lifecycle_generation = Int64.of_int core.next_effect_id } in
    let scope = { account; graph_id; graph_generation = snapshot.startup.graph_generation } in
    let next = set_snapshot
        { core with deletion_scope = Some scope
          ; next_effect_id = core.next_effect_id + 1
 }
        { snapshot with local_deletion = Some (Deletion_in_progress Deleting_mirror); last_error = None } in
    { next; effects = [publish next; Delegate (Delete_mirror
        { account; graph_id; scope = effect_scope_of_graph scope })] }
  | _ -> unchanged core
;;

let graph_detached core scope result =
  match core.deletion_scope, core.public_state.snapshot.local_deletion with
  | Some captured, Some (Deletion_in_progress Closing_graph) when captured = scope ->
    (match result with
     | Error source -> deletion_failed ~source core Closing_graph
     | Ok () ->
       let next =
         set_snapshot
           core
           { core.public_state.snapshot with
             local_deletion = Some (Deletion_in_progress Deleting_mirror)
           }
       in
       { next
       ; effects =
           [ publish next
           ; Delegate
               (Delete_mirror
                  { account = scope.account
                  ; graph_id = scope.graph_id
                  ; scope = effect_scope_of_graph scope
                  })
           ]
       })
  | _ -> unchanged core
;;

let mirror_deleted core (request : mirror_deletion) result =
  match core.deletion_scope, core.public_state.snapshot.local_deletion with
  | Some scope, Some (Deletion_in_progress Deleting_mirror)
    when request.account = scope.account && request.graph_id = scope.graph_id
      && request.scope = effect_scope_of_graph scope ->
    (match result with
     | Error message ->
       let failed = deletion_failed ~source:message core Deleting_mirror in
       if List.mem message
         [ "Switch to another graph before deleting."
         ; "The local copy is still in use. Close attachment previews and try again." ]
       then
         let next = set_snapshot failed.next { failed.next.public_state.snapshot with last_error = Some message; last_error_attention = Some Requires_attention } in
         { next; effects = [publish next] }
       else failed
     | Ok () ->
       let next = set_snapshot { core with deletion_scope = None }
           { core.public_state.snapshot with local_deletion = None; last_error = None } in
       { next; effects = [publish next] })
  | _ -> unchanged core
;;

let deletion_blocks_event core event =
  match core.public_state.snapshot.local_deletion, event with
  | Some (Deletion_in_progress _),
    (Local_cache_deletion_requested _ | Graph_selected _ | Graph_picker_requested) -> true
  | _ -> false
;;

let step_graph core event =
  if core.closed || deletion_blocks_event core event
  then unchanged core
  else (
    match event with
    | Host_fence_started _ | Host_fence_released _
    | IO_fence_requested _ | IO_fence_completed _ -> unchanged core
    | Sign_in_requested scope when startup_scope_is_current core scope ->
      let next=network_phase core Online_by_user in {next;effects=[publish next]}
    | Online_cancelled scope when startup_scope_is_current core scope ->
      let next = network_phase core Local_only in
      let snapshot = next.public_state.snapshot in
      let local_pending = List.filter (fun pending -> not (pending_is_network pending)) next.pending_effects in
      let local_restore_pending =
        next.catalog_cache_loading
        || Option.is_some next.pending_mirror_inspection
        || Option.is_some next.pending_attachment
        || Option.is_some next.pending_sync_inspection
        || List.exists (fun (Pending_effect ticket) -> match ticket.kind with
             | Load_and_unlock_graph_key_kind | Fetch_and_unlock_graph_key_kind
             | Unlock_private_key_kind -> true | _ -> false) local_pending
        || bootstrap_activating next.bootstrap
      in
      let local_access = match snapshot.startup.local_access with
        | Local_pending when not local_restore_pending ->
          Local_unavailable (if Option.is_some next.pending_graph_open
            then Local_key_unavailable else if Option.is_some (bootstrap_scope next.bootstrap)
            then Local_mirror_unavailable else Local_restore_failed)
        | access -> access
      in
      (* Presentation tickets retire independently of the retained DB/key scope. *)
      let startup = { snapshot.startup with
        authenticated = false;
        presentation_generation = snapshot.startup.presentation_generation + 1;
        restoring_local = snapshot.startup.restoring_local && local_restore_pending;
        bootstrapping = false; catalog_loading = next.catalog_cache_loading;
        awaiting_e2ee_password = false; local_access;
        failure = (if Option.is_some next.pending_selected_download
          || (Option.is_some (bootstrap_scope next.bootstrap)
              && not (bootstrap_activating next.bootstrap))
          then Some During_local_restore else snapshot.startup.failure) } in
      let next = set_snapshot { next with
        pending_selected_download = None;
        pending_effects = local_pending; websocket_live = false; deferred_catalog_reconciliation = false;
        unlock_preparation = No_unlock_preparation;
        bootstrap = (match next.bootstrap with
          | Activating_snapshot _ as activation -> activation
          | No_bootstrap | Preparing_snapshot _ | Awaiting_snapshot_metadata _
          | Awaiting_snapshot_key _ | Downloading_snapshot _ -> No_bootstrap);
        pull_wanted = None; force_pull_pending = false;
        pull_owner = (match next.pull_owner with
          | Some {pull_stage=Applying_pull; _} as owner -> owner | _ -> None)
      } { snapshot with timeline_presentation_pending = false; startup; sync_phase = Offline
        ; unlock = (match snapshot.unlock with
            | Unlock_running submission | Unlock_bootstrapping submission -> Unlock_cancelled submission
            | Unlock_cancelled _ as phase -> phase
            | _ -> Unlock_inactive) } in
      let scope = { account_generation = Some snapshot.startup.account_generation;
        graph_generation = None; connection_generation = None;
        presentation_generation = None; lifecycle_generation = None } in
      { next; effects = [Run (Cancel_network_effects scope); publish next] }
    | Local_account_unavailable (scope,reason) when startup_scope_is_current core scope ->
      local_unavailable core reason "No local account is available. Sign in to connect."
    | Sign_in_requested _ | Online_cancelled _ | Local_account_unavailable _ -> unchanged core
    | Restore_local_account { user_id } -> restore_local core user_id
    | Account_authenticated { user_id = Some user_id } ->
      if core.public_state.snapshot.startup.network_phase=Local_only then unchanged core else
      let authenticated=authenticate core user_id in
      let next=authenticated.next in
      let resumed = match next.current_graph_scope,next.sync_view,core.public_state.snapshot.startup.local_access with
        | Some scope,None,_ when next.pending_selected_download = Some scope
            && next.public_state.snapshot.startup.bootstrapping ->
          begin_missing_mirror_bootstrap next scope
        | Some scope,Some _,_ when not next.websocket_live && (match next.websocket_owner with
            | None | Some {phase=Retiring;_} -> true | Some _ -> false) -> start_websocket next scope
        | Some scope,None,Local_unavailable Local_key_unavailable
          when core.public_state.snapshot.startup.failure=Some During_local_restore ->
          (match next.pending_graph_open with
           | Some _ -> begin_e2ee_key_access next scope
           | None -> begin_snapshot_bootstrap next scope)
        | Some scope,None,Local_unavailable Local_mirror_unavailable
          when Option.is_some next.graph_key
               && next.public_state.snapshot.startup.network_phase=Online_by_user
               && core.public_state.snapshot.startup.failure=Some During_local_restore ->
          begin_snapshot_bootstrap next scope
        | Some scope,None,Local_unavailable _
          when next.public_state.snapshot.startup.network_phase=Online_by_user
               && core.public_state.snapshot.startup.failure=Some During_local_restore ->
          select_graph_transition next ~persist:false scope.graph_id
        | _ -> unchanged next in
      {next=resumed.next;effects=authenticated.effects @ resumed.effects}
    | Account_authenticated { user_id = None } -> sign_out core
    | Local_outbox_changed ->
      (match core.current_graph_scope with
       | Some scope when Option.is_some core.sync_view || network_allowed core ->
         inspect_sync core scope
       | Some _ | None -> unchanged core)
    | Runner_completed completion -> consume_completion core completion
    | Graph_selected graph_id -> select_graph core graph_id
    | Graph_detached (scope, result) -> graph_detached core scope result
    | Mirror_deleted (request, result) -> mirror_deleted core request result
    | Mirror_inspected inspection -> mirror_inspected core inspection
    | Graph_attached attachment -> graph_attached core attachment
    | Sync_inspected inspection ->
      if
        graph_scope_is_current core inspection.scope
        && core.pending_sync_inspection = Some inspection.scope
      then
        plan_submission
          { core with pending_sync_inspection = None; sync_view = Some inspection.sync }
      else unchanged core
    | Outbox_transition_applied result -> outbox_transition_applied core result
    | Websocket_opened connection -> websocket_opened core connection
    | Websocket_message (connection, message) -> websocket_message core connection message
    | Websocket_protocol_error (connection, error)
      when connection_is_current core connection ->
      fail core During_catalog (Sync_protocol.error_to_string error)
    | Websocket_protocol_error _ -> unchanged core
    | Websocket_closed (connection, message) -> websocket_closed core connection message
    | Websocket_retired _ -> unchanged core
    | Authoritative_batch_applied result -> authoritative_applied core result
    | Authoritative_batch_deferred result -> authoritative_deferred core result
    | Snapshot_activated activation ->
      (match core.bootstrap, core.selected_graph_value with
       | Activating_snapshot pending, Some graph
         when pending = activation && graph_scope_is_current core activation.scope ->
         let request = { graph; scope = activation.scope } in
         { next = { core with pending_mirror_inspection = Some request; bootstrap = Preparing_snapshot activation.scope }
         ; effects = [ Delegate (Inspect_mirror request) ]
         }
       | _ -> unchanged core)
    | Snapshot_download_progress progress ->
      (match core.bootstrap with
       | Downloading_snapshot { scope; _ }
         when graph_scope_is_current core scope
              && Logseq_db_types.Graph_types.Uuid.equal scope.graph_id progress.graph_id
         -> { next = core; effects = [ Publish (Bootstrap_progressed progress) ] }
       | _ -> unchanged core)
    | Graph_picker_requested -> return_to_graph_picker core
    | Catalog_refresh_requested scope when not (startup_scope_is_current core scope) -> unchanged core
    | Catalog_refresh_requested _ ->
      let needs_permission = core.public_state.snapshot.startup.network_phase = Local_only in
      let core=network_phase core Online_by_user in
      let core = if needs_permission then
        let snapshot=core.public_state.snapshot in
        set_snapshot core {snapshot with startup={snapshot.startup with authenticated=false}}
        else core in
      (* Publishing opens the native gate; its verified identity round-trip owns
         catalog admission when this request resumes a local-only session. *)
      if needs_permission || not core.public_state.snapshot.startup.authenticated
      then {next=core;effects=[publish core]}
      else request_catalog_reconciliation ~coalesce:true core
    | Online_recovery_requested scope when not (timeline_scope_is_current core scope) -> unchanged core
    | Online_recovery_requested _ ->
      let core=network_phase core Online_by_user in
      if not core.public_state.snapshot.startup.authenticated then {next=core;effects=[publish core]} else
      (match core.current_graph_scope, core.public_state.snapshot.startup.failure with
       | Some scope, Some During_bootstrap when core.sync_view = None ->
         select_graph_transition core ~persist:false scope.graph_id
       | Some _, _
         when core.public_state.snapshot.startup.awaiting_e2ee_password
              || List.exists is_graph_key_access core.pending_effects -> unchanged core
       | Some scope, Some During_local_restore
         when core.public_state.snapshot.startup.local_access <> Local_unavailable Local_key_unavailable ->
         select_graph_transition core ~persist:false scope.graph_id
       | Some scope, Some (During_local_restore | During_e2ee)
         when not core.public_state.snapshot.startup.awaiting_e2ee_password ->
         let startup =
           { core.public_state.snapshot.startup with
             awaiting_e2ee_password = false
           ; failure = None
           }
         in
         let core =
           set_snapshot
             core
             { core.public_state.snapshot with
               sync_phase = Offline
             ; startup
             ; last_error = None
             }
         in
         let requested = begin_e2ee_key_access core scope in
         { requested with effects = publish requested.next :: requested.effects }
       | Some scope, _ ->
         (* The existing explicit-online entry owns manual freshness demand.
            Busy work keeps a single intent until its response/commit retires. *)
         let inspected = inspect_sync { core with force_pull_pending = true } scope in
         let pulled = request_pull inspected.next in
         { pulled with effects = inspected.effects @ pulled.effects }
       | None, _ -> unchanged core)
    | Local_cache_deletion_requested graph_id -> begin_local_deletion core graph_id
    | Foreground_changed { foreground = false; lifecycle_generation } ->
      let snapshot = core.public_state.snapshot in
      let next_snapshot =
        match snapshot.sync_phase with
        | Connecting | Pulling | Submitting | Current -> { snapshot with sync_phase = Offline }
        | Offline | Paused | Failed -> snapshot
      in
      let core =
        set_snapshot
          { core with
            lifecycle_generation
          ; websocket_live = false
          ; pull_owner = None
          ; submission_owner = None
          ; pull_retry_delay = 1.
          ; active_authoritative_batch = admitted_authoritative_write core
          ; queued_authoritative_batch = None
          ; deferred_authoritative_owner = None
          }
          next_snapshot
      in
      let updates = if next_snapshot = snapshot then [] else [ publish core ] in
      let close =
        match core.current_graph_scope with
        | None -> []
        | Some graph ->
          [ Run (Close_websocket { graph; connection_generation = core.connection_generation }) ]
      in
      { next = core; effects = updates @ close }
    | Foreground_changed { foreground = true; lifecycle_generation } ->
      let core = { core with lifecycle_generation } in
      (match core.current_graph_scope with
       | None -> unchanged core
       | Some graph -> start_websocket core graph)
    | Background_granted _ | Background_expired _ -> unchanged core
    | Timeline_presented scope ->
      if not (timeline_scope_is_current core scope)
        || core.public_state.snapshot.startup.local_access<>Local_available
        || not core.public_state.snapshot.timeline_presentation_pending
      then unchanged core else
      let core=network_phase core Online_after_timeline in
      let next=set_snapshot core {core.public_state.snapshot with timeline_presentation_pending=false} in
      {next;effects=[publish next]}
    | Snapshot_activation_failed error ->
      (match core.bootstrap with
       | Activating_snapshot pending
         when pending = error.activation && graph_scope_is_current core pending.scope ->
         fail core During_bootstrap error.message
       | _ -> unchanged core)
    | Authoritative_batch_failed { request; message }
      when pending_authoritative_matches core request ->
      fail { core with active_authoritative_batch = None; queued_authoritative_batch = None }
        (if core.public_state.snapshot.startup.restoring_local then During_local_restore else During_bootstrap) message
    | Graph_attachment_failed error
      when scoped_error_is_current core error ->
      fail core (if core.public_state.snapshot.startup.restoring_local then During_local_restore else During_bootstrap) error.message
    | Graph_attachment_failed _
    | Authoritative_batch_failed _ -> unchanged core
    | E2ee_password_submitted (challenge, password) ->
      (match unlock_challenge core.public_state.snapshot.unlock with
       | Some current when equal_unlock_challenge current challenge
           && graph_scope_is_current core challenge.challenge_scope ->
         let submission = { challenge; operation_id = core.next_effect_id
           ; stage = Private_key core.next_effect_id } in
         let core = set_snapshot core
           { core.public_state.snapshot with unlock = Unlock_running submission
             ; sync_phase = Offline; last_error = None
             ; startup = { core.public_state.snapshot.startup with failure = None } } in
         let next, request = issue_request core (Unlock_private_key
           { scope = challenge.challenge_scope.account; password
             ; private_key_package = challenge.private_key_package }) in
         { next; effects = [ publish next; Run request ] }
       | _ -> unchanged core)
    | Outbox_transition_superseded {request;sync} ->
      (match core.pending_outbox_transition with
       | Some _ when pending_outbox_matches core request
           && not(Overlay.sync_token_equal request.expected(Overlay.sync_view_token sync))->
         (* An independently completed inspection may already have replaced the
            preparation's view. Tokens are opaque: retain that observation
            rather than guessing that the superseded result is newer. *)
         let sync=match core.sync_view with
           | Some observed when not(Overlay.sync_token_equal request.expected(Overlay.sync_view_token observed))->observed
           | Some _ | None -> sync in
         let core={core with sync_view=Some sync;pending_outbox_transition=None} in
         (match request.transition with
          | Overlay.Submit_group _ | Retry_group _ -> plan_submission core
          | Accept_group _ | Reject_group _ ->
            (* Keep the exact server outcome. Replanning submission here could
               discard an accepted prefix or repeat already executed work. *)
            let request = { request with attempt_id = core.next_effect_id
                                        ; expected = Overlay.sync_view_token sync } in
            {next={core with pending_outbox_transition=Some request
                           ; next_effect_id = core.next_effect_id + 1};
             effects=[Delegate(Apply_outbox_transition request)]})
       | Some _ | None -> unchanged core)
    | Outbox_transition_failed { request; message } ->
      (match core.pending_outbox_transition with
       | Some _ when pending_outbox_matches core request ->
         let close =
           match core.current_graph_scope with
           | Some graph when core.websocket_live ->
             [ Run
                 (Close_websocket
                    { graph; connection_generation = core.connection_generation })
             ]
           | Some _ | None -> []
         in
         let failed =
           fail
             { core with
               websocket_live = false
             ; submission_owner = None
             ; pending_outbox_transition = None
             ; connection_generation = core.connection_generation + 1
             }
             During_catalog
             message
         in
         { failed with effects = close @ failed.effects }
       | Some _ | None -> unchanged core)
    | Timer_elapsed id ->
      let restart (connection : connection_scope) =
        let restarted = start_websocket core connection.graph in
        { restarted with effects = Run (Close_websocket connection) :: restarted.effects }
      in
      let submission_timeout () =
        match core.submission_owner with
        | Some owner
          when owner.response_timer = Some id
               && connection_is_current core owner.connection
               && core.websocket_live -> restart owner.connection
        | _ -> unchanged core
      in
      (match core.pull_owner with
       | Some owner
         when core.websocket_live && connection_is_current core owner.pull_connection ->
         (match owner.pull_stage with
          | Awaiting_pull_response timer when timer = id -> restart owner.pull_connection
          | Awaiting_pull_retry timer when timer = id ->
            request_pull { core with pull_owner = None }
          | _ -> submission_timeout ())
       | _ -> submission_timeout ())
    | Asset_requested _ | Protected_requested _ -> unchanged core
    | Resident_graphs_changed _ | Visible_graph_changed _ | Local_graph_outbox_changed _
    | Local_feed_acknowledged -> unchanged core
    | Shutdown ->
      let scope =
        { account_generation = None
        ; graph_generation = None
        ; connection_generation = None
        ; presentation_generation = None
        ; lifecycle_generation = None
        }
      in
      { next =
          { core with
            closed = true
          ; pending_effects = []
          ; pending_graph_open = None
          ; pending_mirror_inspection = None
          ; pending_attachment = None
          ; bootstrap = No_bootstrap
          ; pending_sync_inspection = None
          ; pending_outbox_transition = None
          ; submission_owner = None
          ; pull_owner = None
          ; pull_wanted = None; force_pull_pending = false
          ; pull_retry_delay = 1.
          ; active_authoritative_batch = None
          ; queued_authoritative_batch = None
          ; deferred_authoritative_owner = None
          }
      ; effects = [ Run (Cancel_effects scope) ]
      })
;;

(* Asset execution is a separate identity/acceptance owner. Download demand and
   durable import publication remain in their respective policy reducers. *)
let asset_public_request (request : asset_io_request) : asset_request =
  { scope = request.context.scope
  ; operation = request.operation
  ; action = request.action
  }
;;

let asset_output request result = Publish (Asset_finished { request; result })

let issue_asset ?(notify = true) core (request : asset_io_request) =
  let ticket = { asset_serial = core.next_effect_id; asset_request = request } in
  { next =
      { core with
        next_effect_id = core.next_effect_id + 1
      ; assets_pending =
          { asset_ticket = ticket; asset_cancelled = false; asset_notify = notify }
          :: core.assets_pending
      }
  ; effects =
      [ Run
          (match request.action with
           | Release_asset_file handle -> Asset_cleanup_io { cleanup_ticket = ticket; cleanup_io = Release_file handle }
           | Release_staged_file file -> Asset_cleanup_io { cleanup_ticket = ticket; cleanup_io = Release_stage file }
           | Close_asset_scope -> Asset_cleanup_io { cleanup_ticket = ticket; cleanup_io = Close_scope }
           | Await_asset_operations -> Asset_cleanup_io { cleanup_ticket = ticket; cleanup_io = Await_operations }
           | _ -> Asset_io (ticket, request))
      ]
  }
;;

let asset_cleanup_action = function
  | Release_asset_file _
  | Release_staged_file _
  | Close_asset_scope
  | Await_asset_operations
  | Prepare_graph_asset_deletion _
  | Commit_graph_asset_deletion _
  | Cancel_graph_asset_deletion _
  | Delete_account_assets
  | Cancel_asset_operation _ -> true
  | Check_asset_cache _
  | Fetch_asset _
  | Stage_asset_file _
  | Put_asset_file _
  | Publish_staged_asset _
  | Retain_asset_file _
  | Retain_staged_file _
  | Prune_asset_staging _
  | Asset_retry_after _ -> false
;;

let asset_cleanup core (request : asset_io_request) result =
  let action =
    match result with
    | Ok (Asset_cached (Some handle) | Asset_downloaded handle) ->
      Some (Release_asset_file handle)
    | Ok (Asset_retained (Some (lease, _))) -> Some (Release_asset_file lease)
    | Ok (Asset_staged { file; _ }) -> Some (Release_staged_file file)
    | Ok (Asset_deletion_prepared deletion) -> Some (Cancel_graph_asset_deletion deletion)
    | Ok
        ( Asset_cached None
        | Asset_retained None
        | Asset_unit | Asset_pruned _ | Asset_retry_elapsed )
    | Error _ -> None
  in
  match action with
  | None -> unchanged core
  | Some action ->
    issue_asset
      ~notify:false
      core
      { request with operation = "cleanup:" ^ string_of_int core.next_effect_id; action }
;;

let asset_result_matches (request : asset_io_request) = function
  | Error _ -> true
  | Ok value ->
    (match request.action, value with
     | Check_asset_cache _, Asset_cached _
     | Fetch_asset _, Asset_downloaded _
     | Stage_asset_file _, Asset_staged _
     | Put_asset_file _, Asset_unit
     | Publish_staged_asset _, Asset_unit
     | Retain_asset_file _, Asset_retained _
     | Retain_staged_file _, Asset_retained _
     | Release_asset_file _, Asset_unit
     | Release_staged_file _, Asset_unit
     | Prune_asset_staging _, Asset_pruned _
     | Close_asset_scope, Asset_unit
     | Await_asset_operations, Asset_unit
     -> true
     | Prepare_graph_asset_deletion retirement, Asset_deletion_prepared deletion ->
       retirement = deletion.retirement && request.context.scope = deletion.deletion_scope
     | Commit_graph_asset_deletion _, Asset_unit
     | Cancel_graph_asset_deletion _, Asset_unit
     | Delete_account_assets, Asset_unit
     | Asset_retry_after _, Asset_retry_elapsed
     | Cancel_asset_operation _, Asset_unit -> true
     | _ -> false)
;;

let complete_asset core ticket result =
  match
    List.find_opt (fun pending -> pending.asset_ticket = ticket) core.assets_pending
  with
  | None -> unchanged core
  | Some pending ->
    let core =
      { core with
        assets_pending =
          List.filter (fun item -> item.asset_ticket <> ticket) core.assets_pending
      }
    in
    let request = ticket.asset_request in
    let core = match request.action, result with
      | (Commit_graph_asset_deletion deletion | Cancel_graph_asset_deletion deletion), Ok Asset_unit ->
        {core with asset_retirement_observed=Asset_retirement_set.add
          (asset_retirement_key (asset_deletion_scope deletion) (asset_deletion_retirement deletion)) ()
          core.asset_retirement_observed}
      | _ -> core in
    if pending.asset_cancelled
    then asset_cleanup core request result
    else if not (asset_result_matches request result)
    then (
      let cleaned = asset_cleanup core request result in
      { cleaned with
        effects =
          (if pending.asset_notify
           then
             [ asset_output
                 (asset_public_request request)
                 (Error (Asset_invalid_content "Asset completion kind mismatch"))
             ]
           else [])
          @ cleaned.effects
      })
    else
      { next = core
      ; effects =
          (if pending.asset_notify
           then [ asset_output (asset_public_request request) result ]
           else [])
      }
;;

let cancel_asset_pending core matches =
  let assets_pending, outputs =
    List.fold_right
      (fun pending (retained, outputs) ->
         if pending.asset_cancelled || not (matches pending.asset_ticket.asset_request)
         then pending :: retained, outputs
         else
           ( { pending with asset_cancelled = true } :: retained
           , if pending.asset_notify
             then
               asset_output
                 (asset_public_request pending.asset_ticket.asset_request)
                 (Error Asset_cancelled)
               :: outputs
             else outputs ))
      core.assets_pending
      ([], [])
  in
  { core with assets_pending }, outputs
;;

let same_asset_account (left : account_scope) (right : account_scope) =
  Uri.equal left.managed_sync_origin right.managed_sync_origin
  && String.equal left.user_id right.user_id
;;

let request_asset core (request : asset_request) =
  if (match request.action with Fetch_asset _ | Put_asset_file _ -> true | _ -> false)
    && not (network_allowed core)
  then {next=core;effects=[asset_output request (Error Asset_network)]} else
  let cleanup = asset_cleanup_action request.action in
  let context =
    match asset_context core with
    | Some context when context.scope = request.scope -> Some context
    | _ when cleanup ->
      let known =
        match request.action with
        | Delete_account_assets ->
          List.exists
            (fun (scope : graph_scope) -> scope.account = request.scope.account)
            core.asset_known_scopes
        | Commit_graph_asset_deletion deletion | Cancel_graph_asset_deletion deletion ->
          asset_deletion_scope deletion = request.scope
          && (List.mem request.scope core.asset_known_scopes
              || Option.fold ~none:false ~some:(fun user -> request.scope.account = account_scope core user) core.user_id)
        | Prepare_graph_asset_deletion _ ->
          let same_target (scope : graph_scope) = scope.account = request.scope.account
            && scope.graph_id = request.scope.graph_id in
          Option.fold ~none:false ~some:same_target core.deletion_scope
          || Option.fold ~none:false ~some:same_target core.current_graph_scope
        | Close_asset_scope|Await_asset_operations->List.mem request.scope core.asset_known_scopes
          || Host_cleanup_scopes.mem request.scope core.host_cleanup_scopes
        | _ -> List.mem request.scope core.asset_known_scopes
      in
      if known
      then Some { scope = request.scope; encrypted = false; key = None }
      else None
    | _ -> None
  in
  let duplicate =
    List.exists
      (fun pending ->
         let previous = pending.asset_ticket.asset_request in
         (not pending.asset_cancelled)
         && previous.context.scope = request.scope
         && previous.operation = request.operation)
      core.assets_pending
  in
  let valid =
    request.operation <> ""
    &&
    match request.action with
    | Fetch_asset { maximum_plaintext_bytes; _ }
    | Put_asset_file { maximum_plaintext_bytes; _ } ->
      maximum_plaintext_bytes >= 0 && maximum_plaintext_bytes <= 200 * 1024 * 1024
    | Asset_retry_after seconds -> Float.is_finite seconds && seconds >= 0.
    | Commit_graph_asset_deletion deletion | Cancel_graph_asset_deletion deletion ->
      asset_deletion_scope deletion = request.scope
    | _ -> true
  in
  if duplicate
  then unchanged core
  else if (core.closed && not cleanup)
       || (match request.action with Prepare_graph_asset_deletion _ -> core.closed || core.user_id=None | _ -> false)
       || context = None || not valid
  then { next = core; effects = [ asset_output request (Error Asset_cancelled) ] }
  else (
    let core, cancelled =
      match request.action with
      | Cancel_asset_operation operation ->
        cancel_asset_pending core (fun previous ->
          previous.context.scope = request.scope && previous.operation = operation)
      | Close_asset_scope ->
        cancel_asset_pending core (fun previous -> previous.context.scope = request.scope
          && not(asset_cleanup_action previous.action))
      | Prepare_graph_asset_deletion retirement
        when not (Asset_retirement_set.mem (asset_retirement_key request.scope retirement) core.asset_retirement_observed) ->
        cancel_asset_pending core (fun previous ->
          same_asset_account previous.context.scope.account request.scope.account
          && previous.context.scope.graph_id = request.scope.graph_id)
      | Delete_account_assets ->
        cancel_asset_pending core (fun previous ->
          same_asset_account previous.context.scope.account request.scope.account)
      | _ -> core, []
    in
    let core = match request.action with
      | Prepare_graph_asset_deletion retirement ->
        {core with
          asset_retirement_observed=Asset_retirement_set.add (asset_retirement_key request.scope retirement) ()
            core.asset_retirement_observed
        ; asset_known_scopes=if List.mem request.scope core.asset_known_scopes then core.asset_known_scopes
            else request.scope :: core.asset_known_scopes}
      | _ -> core in
    let issued =
      issue_asset
        core
        { context = Option.get context
        ; operation = request.operation
        ; action = request.action
        }
    in
    { issued with effects = cancelled @ issued.effects })
;;

let step_assets core event =
  let transition =
    match event with
    | Asset_requested request -> request_asset core request
    | Runner_completed (Asset_completion (ticket, result)) ->
      complete_asset core ticket result
    | Runner_completed (Asset_cleanup_completion (ticket, result)) ->
      complete_asset core ticket.cleanup_ticket (Result.map (fun _ -> Asset_unit) result)
    | _ -> step_graph core event
  in
  let current = if transition.next.closed then None else asset_context transition.next in
  let transition =
    match current with
    | Some context when not (List.mem context.scope transition.next.asset_known_scopes) ->
      { transition with
        next =
          { transition.next with
            asset_known_scopes = context.scope :: transition.next.asset_known_scopes
          }
      }
    | Some _ | None -> transition
  in
  let retired =
    transition.next.assets_pending
    |> List.filter_map (fun pending ->
      let context = pending.asset_ticket.asset_request.context in
      if
        pending.asset_cancelled
        || asset_cleanup_action pending.asset_ticket.asset_request.action
        ||
        match current with
        | Some active -> active.scope = context.scope
        | None -> false
      then None
      else Some context)
    |> List.sort_uniq compare
  in
  List.fold_left
    (fun transition (context : asset_context) ->
       let next, cancelled =
         cancel_asset_pending transition.next (fun request ->
           request.context.scope = context.scope
           && not (asset_cleanup_action request.action))
       in
       let closed =
         issue_asset
           ~notify:false
           next
           { context
           ; operation = "close:" ^ string_of_int next.next_effect_id
           ; action = Close_asset_scope
           }
       in
       { closed with effects = transition.effects @ cancelled @ closed.effects })
    transition
    retired
;;

let protected_output request result =
  Publish (Protected_finished { protected_request = request; protected_result = result })
;;

let protected_current core request =
  (not core.closed)
  && core.current_graph_scope = Some request.protected_scope
  &&
  match request.protected_action with
  | Encrypt_values (key, _) | Decrypt_value (key, _) ->
    graph_key_handle_scope key = request.protected_scope
;;

let step_protected core event =
  let transition =
    match event with
    | Protected_requested request ->
      if
        List.exists
          (fun ticket ->
             ticket.protected_input.protected_operation = request.protected_operation
             && ticket.protected_input.protected_scope = request.protected_scope)
          core.protected_pending
      then unchanged core
      else if not (protected_current core request)
      then
        { next = core
        ; effects =
            [ protected_output
                request
                (Error (Effect_failed "Protected-value request expired"))
            ]
        }
      else (
        let ticket =
          { protected_serial = core.next_effect_id; protected_input = request }
        in
        { next =
            { core with
              next_effect_id = core.next_effect_id + 1
            ; protected_pending = ticket :: core.protected_pending
            }
        ; effects = [ Run (Protected_io (ticket, request)) ]
        })
    | Runner_completed (Protected_completion (ticket, result)) ->
      if not (List.mem ticket core.protected_pending)
      then unchanged core
      else (
        let next =
          { core with
            protected_pending =
              List.filter (fun pending -> pending <> ticket) core.protected_pending
          }
        in
        let valid =
          match ticket.protected_input.protected_action, result with
          | _, Error _
          | Encrypt_values _, Ok (Encrypted_values _)
          | Decrypt_value _, Ok (Decrypted_value _) -> true
          | _ -> false
        in
        let result =
          if not valid
          then Error (Effect_failed "Protected completion kind mismatch")
          else result
        in
        { next; effects = [ protected_output ticket.protected_input result ] })
    | _ -> step_assets core event
  in
  let active, retired =
    List.partition
      (fun ticket -> protected_current transition.next ticket.protected_input)
      transition.next.protected_pending
  in
  { next = { transition.next with protected_pending = active }
  ; effects =
      transition.effects
      @ List.map
          (fun ticket ->
             protected_output
               ticket.protected_input
               (Error (Effect_failed "Protected-value request expired")))
          retired
  }
;;

let cancel_reconnect core =
  match core.reconnect_timer with
  | None -> core, []
  | Some (_, scope) ->
    ( { core with reconnect_timer = None }
    , [ Run (Cancel_effects (effect_scope_of_connection scope)) ] )
;;

let enforce_websocket_owner before (transition : transition) =
  let next = transition.next in
  let next =
    match next.websocket_owner with
    | Some owner
      when owner.phase = Open
           && next.websocket_live
           && connection_is_current next owner.physical_scope
           && next.public_state.snapshot.sync_phase = Current ->
      { next with reconnect_delay = 1. }
    | _ -> next
  in
  let target_changed = before.current_graph_scope <> next.current_graph_scope in
  let next, cancelled =
    if target_changed
       || before.connection_generation <> next.connection_generation
       || not (websocket_allowed next)
    then cancel_reconnect next
    else next, []
  in
  let wanted =
    List.fold_left
      (fun wanted -> function
         | Run (Start_websocket request) -> Some request
         | _ -> wanted)
      (if target_changed then None else next.wanted_websocket)
      transition.effects
  in
  let wanted =
    match wanted with
    | Some request
      when websocket_allowed next
           && next.current_graph_scope = Some request.scope.graph -> wanted
    | Some _ | None -> None
  in
  let close_requested =
    List.exists
      (function
        | Run (Close_websocket _) -> true
        | _ -> false)
      transition.effects
  in
  let effects =
    List.filter
      (function
        | Run (Start_websocket _ | Close_websocket _) -> false
        | _ -> true)
      transition.effects
  in
  let next =
    { next with
      wanted_websocket = wanted
    ; reconnect_pending =
        next.reconnect_pending
        && (not target_changed)
        && websocket_allowed next
    }
  in
  match next.websocket_owner with
  | Some owner ->
    let replace =
      Option.fold
        ~none:false
        ~some:(fun (request : websocket_request) -> request.scope <> owner.physical_scope)
        wanted
    in
    if
      owner.phase <> Retiring
      && (close_requested
          || replace
          || target_changed
          || not (websocket_allowed next))
    then
      { next =
          { next with
            websocket_live = false
          ; websocket_owner = Some { owner with phase = Retiring }
          }
      ; effects = cancelled @ effects @ [ Run (Close_websocket owner.physical_scope) ]
      }
    else { next; effects = cancelled @ effects }
  | None ->
    (match wanted with
     | Some request
       when Option.is_none next.pending_outbox_transition
            && Option.is_none next.active_authoritative_batch ->
       { next =
           { next with
             websocket_owner = Some { physical_scope = request.scope; phase = Opening }
           ; wanted_websocket = None
           }
       ; effects = cancelled @ effects @ [ Run (Start_websocket request) ]
       }
     | Some _ | None -> { next; effects = cancelled @ effects })
;;

let websocket_retired core scope =
  match core.websocket_owner with
  | Some owner when owner.physical_scope = scope && owner.phase = Retiring ->
    let next = { core with websocket_owner = None } in
    let cancelled = Run (Cancel_effects (effect_scope_of_connection scope)) in
    if
      next.reconnect_pending
      && websocket_allowed next
      && next.current_graph_scope = Some scope.graph
      && next.wanted_websocket = None
    then (
      let timer = next.next_effect_id in
      let timer_scope =
        { scope with connection_generation = next.connection_generation }
      in
      { next =
          { next with
            next_effect_id = timer + 1
          ; reconnect_timer = Some (timer, timer_scope)
          ; reconnect_pending = false
          ; reconnect_delay = min 30. (next.reconnect_delay *. 2.)
          }
      ; effects =
          [ cancelled
          ; Run
              (Schedule_timer
                 { id = timer
                 ; scope = effect_scope_of_connection timer_scope
                 ; delay_seconds = next.reconnect_delay
                 })
          ]
      })
    else
      enforce_websocket_owner
        core
        { next = { next with reconnect_pending = false }; effects = [ cancelled ] }
  | _ -> unchanged core
;;

(* Physical ownership is distinct from the current graph. A scope change may
   invalidate business events while the old socket still requires retirement. *)
let step_websocket core event =
  match event with
  | Websocket_retired scope -> websocket_retired core scope
  | Websocket_closed (scope, termination) ->
    (match core.websocket_owner with
     | Some owner
       when owner.physical_scope = scope && owner.phase <> Retiring && not core.closed ->
       let transition = step_protected core event in
       let retry =
         match termination with
         | Recoverable_close _ -> true
         | Local_close | Authentication_failure _ | Protocol_failure _ -> false
       in
       let next =
         { transition.next with
           connection_generation = core.connection_generation + 1
         ; reconnect_pending =
             retry && websocket_allowed core && core.current_graph_scope = Some scope.graph
         ; wanted_websocket = None
         ; websocket_owner = Some { owner with phase = Retiring }
         }
       in
       { next; effects = transition.effects @ [ Run (Close_websocket scope) ] }
     | _ -> unchanged core)
  | Websocket_opened scope
  | Websocket_message (scope, _)
  | Websocket_protocol_error (scope, _) ->
    (match core.websocket_owner with
     | Some owner
       when owner.physical_scope = scope
            && owner.phase <> Retiring
            && connection_is_current core scope
            && websocket_allowed core ->
       let core =
         match event with
         | Websocket_opened _ ->
           { core with websocket_owner = Some { owner with phase = Open } }
         | _ -> core
       in
       let transition = step_protected core event in
       let transition =
         match event with
         | Websocket_protocol_error _ ->
           { transition with
             effects = transition.effects @ [ Run (Close_websocket scope) ]
           }
         | _ -> transition
       in
       enforce_websocket_owner core transition
     | _ -> unchanged core)
  | Timer_elapsed id
    when Option.fold ~none:false ~some:(fun (timer, _) -> timer = id) core.reconnect_timer
    ->
    let _, scope = Option.get core.reconnect_timer in
    let next = { core with reconnect_timer = None } in
    if
      websocket_allowed core
      && connection_is_current core scope
      && core.websocket_owner = None
    then enforce_websocket_owner core (start_websocket next scope.graph)
    else unchanged next
  | _ -> enforce_websocket_owner core (step_protected core event)
;;

let with_sync_cursor_diagnostics core (state : state) =
  let title = "Sync transactions" in
  let other_groups = List.filter (fun group -> group.title <> title) state.diagnostics.groups in
  let groups =
    match state.snapshot.selected_graph with
    | None -> other_groups
    | Some graph_id ->
      let remote =
        match core.diagnostic_remote_cursor with
        | Some (scope, cursor)
          when scope.graph_id = graph_id
               && scope.account.account_generation = state.snapshot.startup.account_generation
               && scope.graph_generation = state.snapshot.startup.graph_generation -> Some cursor
        | _ -> None
      in
      let format = Option.fold ~none:"Not available"
        ~some:(fun cursor -> Int64.to_string (Server_cursor.to_int64 cursor)) in
      { title
      ; entries =
          [ "Local tx", format state.snapshot.applied_server_t
          ; "Remote tx", format remote
          ]
      } :: other_groups
  in
  { state with diagnostics = { groups } }
;;

let step_graph_policy core event =
  let transition = step_websocket core event in
  let transition =
    if transition.next.force_pull_pending && websocket_allowed transition.next
    then
      let pulled = request_pull transition.next in
      { pulled with effects = transition.effects @ pulled.effects }
    else transition
  in
  let public_state = with_sync_cursor_diagnostics transition.next transition.next.public_state in
  let next = { transition.next with public_state } in
  let effects = List.map (function
    | Publish (State_changed state) -> Publish (State_changed (with_sync_cursor_diagnostics next state))
    | instruction -> instruction) transition.effects in
  let effects =
    if public_state.diagnostics <> core.public_state.diagnostics
       && not (List.exists (function Publish (State_changed _) -> true | _ -> false) effects)
    then effects @ [ publish next ]
    else effects
  in
  { next; effects }
;;


(* Resident sessions use the existing graph policy as a lens. Account/catalog
   fields and the global effect serial are never stored in graph_session. *)
let graph_pending (Pending_effect ticket) = ticket.scope.graph_generation <> None
let freeze_session identity core =
  { saved_identity = identity
  ; saved_snapshot = core.public_state.snapshot
  ; saved_diagnostics = core.public_state.diagnostics
  ; saved_pending_effects = List.filter graph_pending core.pending_effects
  ; saved_asset_retirement_observed = core.asset_retirement_observed
  ; saved_asset_known_scopes = core.asset_known_scopes
  ; saved_protected_pending = core.protected_pending
  ; saved_assets_pending = core.assets_pending
  ; saved_selected_graph_value = core.selected_graph_value
  ; saved_current_graph_scope = core.current_graph_scope
  ; saved_connection_generation = core.connection_generation
  ; saved_graph_key = core.graph_key
  ; saved_pending_graph_open = core.pending_graph_open
  ; saved_pending_mirror_inspection = core.pending_mirror_inspection
  ; saved_pending_selected_download = core.pending_selected_download
  ; saved_pending_attachment = core.pending_attachment
  ; saved_unlock_preparation = core.unlock_preparation
  ; saved_bootstrap = core.bootstrap
  ; saved_sync_view = core.sync_view
  ; saved_pending_sync_inspection = core.pending_sync_inspection
  ; saved_pending_outbox_transition = core.pending_outbox_transition
  ; saved_submission_owner = core.submission_owner
  ; saved_pull_owner = core.pull_owner
  ; saved_pull_wanted = core.pull_wanted
  ; saved_force_pull_pending = core.force_pull_pending
  ; saved_diagnostic_remote_cursor = core.diagnostic_remote_cursor
  ; saved_pull_retry_delay = core.pull_retry_delay
  ; saved_active_authoritative_batch = core.active_authoritative_batch
  ; saved_queued_authoritative_batch = core.queued_authoritative_batch
  ; saved_deferred_authoritative_owner = core.deferred_authoritative_owner
  ; saved_websocket_live = core.websocket_live
  ; saved_websocket_owner = core.websocket_owner
  ; saved_wanted_websocket = core.wanted_websocket
  ; saved_reconnect_timer = core.reconnect_timer
  ; saved_reconnect_pending = core.reconnect_pending
  ; saved_reconnect_delay = core.reconnect_delay
  ; saved_closed = core.closed
  }
let restore_session core session =
  let shared = core.public_state.snapshot in
  let snapshot = session.saved_snapshot in
  let snapshot = {snapshot with catalog=shared.catalog;resident_graphs=core.resident_order;
    startup={snapshot.startup with authenticated=shared.startup.authenticated;
      account_generation=shared.startup.account_generation;catalog_loading=shared.startup.catalog_loading;
      presentation_generation=max shared.startup.presentation_generation snapshot.startup.presentation_generation}} in
  {core with public_state={snapshot;diagnostics=session.saved_diagnostics};
    pending_effects = List.filter (fun p -> not (graph_pending p)) core.pending_effects @ session.saved_pending_effects
  ; asset_retirement_observed = session.saved_asset_retirement_observed
  ; asset_known_scopes = session.saved_asset_known_scopes
  ; protected_pending = session.saved_protected_pending
  ; assets_pending = session.saved_assets_pending
  ; selected_graph_value = session.saved_selected_graph_value
  ; current_graph_scope = session.saved_current_graph_scope
  ; connection_generation = session.saved_connection_generation
  ; graph_key = session.saved_graph_key
  ; pending_graph_open = session.saved_pending_graph_open
  ; pending_mirror_inspection = session.saved_pending_mirror_inspection
  ; pending_selected_download = session.saved_pending_selected_download
  ; pending_attachment = session.saved_pending_attachment
  ; unlock_preparation = session.saved_unlock_preparation
  ; bootstrap = session.saved_bootstrap
  ; sync_view = session.saved_sync_view
  ; pending_sync_inspection = session.saved_pending_sync_inspection
  ; pending_outbox_transition = session.saved_pending_outbox_transition
  ; submission_owner = session.saved_submission_owner
  ; pull_owner = session.saved_pull_owner
  ; pull_wanted = session.saved_pull_wanted
  ; force_pull_pending = session.saved_force_pull_pending
  ; diagnostic_remote_cursor = session.saved_diagnostic_remote_cursor
  ; pull_retry_delay = session.saved_pull_retry_delay
  ; active_authoritative_batch = session.saved_active_authoritative_batch
  ; queued_authoritative_batch = session.saved_queued_authoritative_batch
  ; deferred_authoritative_owner = session.saved_deferred_authoritative_owner
  ; websocket_live = session.saved_websocket_live
  ; websocket_owner = session.saved_websocket_owner
  ; wanted_websocket = session.saved_wanted_websocket
  ; reconnect_timer = session.saved_reconnect_timer
  ; reconnect_pending = session.saved_reconnect_pending
  ; reconnect_delay = session.saved_reconnect_delay
  ; closed = session.saved_closed
  }
let remember_session identity core =
  let saved = freeze_session identity core in
  {core with resident_sessions=saved :: List.filter (fun s -> s.saved_identity <> identity) core.resident_sessions}
let remember_current core =
  match core.current_graph_scope with None -> core | Some identity -> remember_session identity core
let resident_graphs core =
  if core.resident_enabled then core.resident_order else Option.to_list core.public_state.snapshot.selected_graph
let scope_for_graph core ~graph_id =
  if not core.resident_enabled then Option.bind core.current_graph_scope
    (fun scope -> if scope.graph_id=graph_id then Some scope else None)
  else if not (List.mem graph_id core.resident_order) then None
  else List.find_map (fun session ->
    if session.saved_identity.graph_id=graph_id && session.saved_current_graph_scope=Some session.saved_identity
    then Some session.saved_identity else None) (remember_current core).resident_sessions
let state_for_scope core (scope : graph_scope) =
  if scope_for_graph core ~graph_id:scope.graph_id <> Some scope then None
  else if core.current_graph_scope=Some scope then Some core.public_state
  else Option.map (fun session -> (restore_session core session).public_state)
    (List.find_opt (fun s -> s.saved_identity=scope) core.resident_sessions)
type coordination_state =
  { account : account_scope option
  ; desired_residents : graph_id list
  ; residents : (graph_scope * state) list
  ; selected : timeline_scope option
  ; deletion : (graph_scope * local_deletion) option
  }
let coordination_state core =
  let desired_residents=resident_graphs core in
  let saved=(remember_current core).resident_sessions in
  let residents=List.filter_map (fun id ->
    Option.map (fun session -> session.saved_identity,
      (restore_session core session).public_state)
      (List.find_opt (fun session -> session.saved_identity.graph_id=id
        && session.saved_identity.account.account_generation=
           core.public_state.snapshot.startup.account_generation) saved)) desired_residents in
  let snapshot=core.public_state.snapshot in
  let selected=Option.bind snapshot.selected_graph (fun id ->
    List.find_map (fun ((scope:graph_scope),_) ->
      if scope.graph_id<>id then None else Some
        {startup={account_generation=scope.account.account_generation;
          presentation_generation=snapshot.startup.presentation_generation};
         graph_id=id;graph_generation=scope.graph_generation}) residents) in
  {account=Option.map (account_scope core) core.user_id;desired_residents;residents;selected;
   deletion=(match core.deletion_scope,snapshot.local_deletion with
     | Some scope,Some phase -> Some(scope,phase) | _ -> None)}
let asset_context_for_scope core (scope : graph_scope) =
  if scope_for_graph core ~graph_id:scope.graph_id <> Some scope then None
  else if core.current_graph_scope=Some scope then asset_context core
  else Option.bind (List.find_opt (fun s -> s.saved_identity=scope) core.resident_sessions)
    (fun session -> asset_context (restore_session core session))
let session_for_effect core (scope : effect_scope) =
  List.find_opt (fun session ->
    let s=session.saved_identity in
    (scope.graph_generation=Some s.graph_generation && scope.account_generation=Some s.account.account_generation)
    || List.exists (fun (Pending_effect ticket)->ticket.scope=scope) session.saved_pending_effects)
    (remember_current core).resident_sessions
let private_deletion_asset_scope core (scope:graph_scope)=
  Option.exists(fun (owner:graph_scope)->owner.graph_id=scope.graph_id && owner.account=scope.account)core.deletion_scope
;;
let rec event_graph_scope core = function
  | Runner_completed (Asset_cleanup_completion (ticket, _)) ->
    event_graph_scope core (Runner_completed (Asset_completion (ticket.cleanup_ticket, Error Asset_cancelled)))
  |Asset_requested {scope;action=(Prepare_graph_asset_deletion _|Commit_graph_asset_deletion _|Cancel_graph_asset_deletion _);_}
    when private_deletion_asset_scope core scope->None
  |Runner_completed(Asset_completion(ticket,_))
    when private_deletion_asset_scope core ticket.asset_request.context.scope->None
  | Asset_requested ({scope;action;_} as request) when asset_cleanup_action action ->
    (match List.find_opt (fun session->List.mem scope session.saved_asset_known_scopes)
      (remember_current core).resident_sessions with
     | Some session->Some session.saved_identity | None->Some request.scope)
  | Local_graph_outbox_changed scope | Asset_requested {scope;_}
  | Protected_requested {protected_scope=scope;_} | Graph_detached (scope,_)
  | Mirror_inspected (Mirror_absent scope) -> Some scope
  | Mirror_inspected (Mirror_available {scope;_}) | Graph_attached {scope;_}
  | Sync_inspected {scope;_}
  | Outbox_transition_applied {request={scope;_};_}
  | Outbox_transition_superseded {request={scope;_};_}
  | Outbox_transition_failed {request={scope;_};_} -> Some scope
  | Authoritative_batch_applied {request;_}
  | Authoritative_batch_deferred {request;_}
  | Authoritative_batch_failed {request;_} -> Some request.scope.graph
  | Snapshot_activated activation -> Some activation.scope
  | Snapshot_activation_failed error -> Some error.activation.scope
  | Websocket_opened {graph;_} | Websocket_message ({graph;_},_)
  | Websocket_protocol_error ({graph;_},_) | Websocket_closed ({graph;_},_) -> Some graph
  | Websocket_retired connection ->
    (match List.find_opt (fun session->Option.fold ~none:false
      ~some:(fun owner->owner.physical_scope=connection) session.saved_websocket_owner)
      (remember_current core).resident_sessions with
     | Some session->Some session.saved_identity | None->Some connection.graph)
  | E2ee_password_submitted (challenge,_) -> Some challenge.challenge_scope
  | Graph_attachment_failed {scope;_} ->
    Option.map (fun s -> s.saved_identity) (session_for_effect core scope)
  | Runner_completed (Completion (ticket,_)) ->
    List.find_map (fun session->if List.exists (fun (Pending_effect pending)->
      pending.id=ticket.id && pending.scope=ticket.scope) session.saved_pending_effects
      then Some session.saved_identity else None) (remember_current core).resident_sessions
  | Runner_completed (Asset_completion (ticket,_)) ->
    List.find_map (fun session->if List.exists (fun pending->pending.asset_ticket=ticket) session.saved_assets_pending
      then Some session.saved_identity else None) (remember_current core).resident_sessions
  | Runner_completed (Protected_completion (ticket,_)) ->
    List.find_map (fun session->if List.mem ticket session.saved_protected_pending
      then Some session.saved_identity else None) (remember_current core).resident_sessions
  | Timeline_presented scope | Online_recovery_requested scope -> scope_for_graph core ~graph_id:scope.graph_id
  | Timer_elapsed id ->
    List.find_map (fun s ->
      let timer = Option.fold ~none:false ~some:(fun (timer,_) -> timer=id) s.saved_reconnect_timer
        || Option.fold ~none:false ~some:(fun owner -> owner.response_timer=Some id) s.saved_submission_owner
        || Option.fold ~none:false ~some:(fun owner -> match owner.pull_stage with
          | Awaiting_pull_response timer | Awaiting_pull_retry timer -> timer=id | Applying_pull -> false) s.saved_pull_owner in
      if timer then Some s.saved_identity else None) (remember_current core).resident_sessions
  | _ -> None
let scoped_publications (scope : graph_scope) effects = List.map (function
  | Publish (State_changed state) -> Publish (Session_state_changed (scope,state))
  | instruction -> instruction) effects
let visible_identity core = core.public_state.snapshot.selected_graph
let restore_visible core id =
  match id with
  | Some id -> (match List.find_opt (fun s -> s.saved_identity.graph_id=id
      && List.mem id core.resident_order && s.saved_current_graph_scope=Some s.saved_identity) core.resident_sessions with
    | Some session -> restore_session core session | None -> core)
  | None -> core
let run_session core (identity : graph_scope) event =
  let core=remember_current core in
  match List.find_opt (fun s -> s.saved_identity=identity) core.resident_sessions with
  | None ->
    (match event with
     | Asset_requested request ->
       {next=core;effects=[asset_output request (Error Asset_cancelled)]}
     | Protected_requested request ->
       {next=core;effects=[protected_output request (Error(Effect_failed "Protected-value request expired"))]}
     | _->unchanged core)
  | Some session ->
    let visible=visible_identity core in
    let shared=core.public_state.snapshot in
    let transition=step_graph_policy (restore_session core session) event in
    let snapshot=transition.next.public_state.snapshot in
    let snapshot={snapshot with catalog=shared.catalog;
      startup={snapshot.startup with authenticated=shared.startup.authenticated;
        catalog_loading=shared.startup.catalog_loading;account_generation=shared.startup.account_generation}} in
    let _,account_pending=List.fold_left (fun (ids,pending) (Pending_effect ticket as obligation)->
      if graph_pending obligation || Pending_id_set.mem ticket.id ids then ids,pending
      else Pending_id_set.add ticket.id ids,obligation::pending)
      (Pending_id_set.empty,[]) (core.pending_effects @ transition.next.pending_effects) in
    let updated={transition.next with public_state={transition.next.public_state with snapshot};
      pending_effects=List.rev account_pending @ List.filter graph_pending transition.next.pending_effects} in
    let fresh=Option.value updated.current_graph_scope ~default:identity in
    let updated=if fresh=identity then updated else {updated with
      resident_sessions=List.filter(fun session->session.saved_identity<>identity) updated.resident_sessions} in
    let next=remember_session fresh updated |> fun core -> restore_visible core visible in
    (* A cleanup-only lens must not replace the account's picker or startup
       authority when no graph is visible. Its tickets still advance above. *)
    let next=if visible=None then {next with public_state=core.public_state} else next in
    {next;effects=if visible=Some fresh.graph_id then transition.effects
      else scoped_publications fresh transition.effects}
let empty_session core =
  let blank=initialize core.config |> Result.get_ok in
  let identity=Option.get core.current_graph_scope in
  let empty=freeze_session identity blank in
  let next=restore_session core empty in
  {next with public_state={next.public_state with snapshot={next.public_state.snapshot with
    startup={next.public_state.snapshot.startup with
      graph_generation=core.resident_next_generation;network_phase=core.public_state.snapshot.startup.network_phase}}}}
let valid_residents core ids =
  List.length ids<=3 && List.length (List.sort_uniq compare ids)=List.length ids
  && List.for_all (fun id -> Option.is_some (graph_in_catalog core.public_state.snapshot.catalog id)) ids
let configure_residents core ids =
  let ids=List.filter(fun id->not(host_fence_blocks core id))ids in
  if not (valid_residents core ids) then unchanged core else
  let old_visible=visible_identity core in
  let core=remember_current {core with resident_enabled=true} in
  let removed=List.filter (fun s -> List.mem s.saved_identity.graph_id core.resident_order
    && not (List.mem s.saved_identity.graph_id ids)) core.resident_sessions in
  let core={core with resident_order=ids} in
  let core,effects=List.fold_left (fun (core,effects) session ->
    let closed=step_graph_policy (restore_session core session) Graph_picker_requested in
    let next=remember_session session.saved_identity closed.next in
    next,effects @ scoped_publications session.saved_identity closed.effects) (core,[]) removed in
  let core,effects=List.fold_left (fun (core,effects) id ->
    if Option.is_some (scope_for_graph core ~graph_id:id) then core,effects else
    let base = match core.current_graph_scope with
      | Some _ -> empty_session core
      | None -> let blank=initialize core.config |> Result.get_ok in
        let base={blank with host_fence=core.host_fence;host_cleanup_scopes=core.host_cleanup_scopes;
          host_assets_pending=core.host_assets_pending;user_id=core.user_id;next_effect_id=core.next_effect_id;
          pending_effects=List.filter is_catalog_fetch core.pending_effects;
          resident_order=core.resident_order;resident_enabled=true;resident_sessions=core.resident_sessions;
          resident_next_generation=core.resident_next_generation;execution=core.execution;
          execution_generation=core.execution_generation;last_background_task=core.last_background_task;
          lifecycle_generation=core.lifecycle_generation;public_state=core.public_state} in
        {base with public_state={base.public_state with snapshot={base.public_state.snapshot with
          startup={base.public_state.snapshot.startup with graph_generation=core.resident_next_generation}}}} in
    let opened=select_graph_transition base ~persist:false id in
    let snapshot=opened.next.public_state.snapshot in
    let opened={opened with next={opened.next with public_state={opened.next.public_state with
      snapshot={snapshot with startup={snapshot.startup with network_phase=base.public_state.snapshot.startup.network_phase}}}}} in
    let scope=Option.get opened.next.current_graph_scope in
    let next=remember_current {opened.next with resident_next_generation=scope.graph_generation} in
    next,effects @ scoped_publications scope opened.effects) (core,effects) ids in
  let visible=match old_visible with Some id when List.mem id ids -> Some id | _ -> List.nth_opt ids 0 in
  let next=restore_visible core visible in
  let snapshot={next.public_state.snapshot with selected_graph=visible;resident_graphs=ids} in
  let next={next with cached_selected_graph=visible;public_state={next.public_state with snapshot}} in
  let next,saved=save_cache next in
  {next;effects=effects @ [publish next] @ saved}
let resume_resident_network core =
  let shared=core.public_state.snapshot in
  if shared.startup.network_phase=Local_only then unchanged core else
  let original=visible_identity core in
  let sessions=(remember_current core).resident_sessions in
  let next,effects=List.fold_left (fun (core,effects) session ->
    if not (List.mem session.saved_identity.graph_id core.resident_order) then core,effects else
    let loaded=restore_session core session |> fun c -> network_phase c shared.startup.network_phase in
    let resumed = if not shared.startup.authenticated then unchanged loaded else
      match loaded.current_graph_scope,loaded.sync_view with
      | Some scope,Some _ when not loaded.websocket_live && (match loaded.websocket_owner with
          | None | Some {phase=Retiring;_} -> true | Some _ -> false) -> enforce_websocket_owner loaded (start_websocket loaded scope)
      | Some scope,None when loaded.pending_selected_download=Some scope && loaded.public_state.snapshot.startup.bootstrapping ->
        begin_missing_mirror_bootstrap loaded scope
      | Some scope,None when loaded.public_state.snapshot.startup.local_access=Local_unavailable Local_key_unavailable
          && loaded.public_state.snapshot.startup.failure=Some During_local_restore -> begin_e2ee_key_access loaded scope
      | _ -> unchanged loaded in
    let next=remember_session session.saved_identity resumed.next in
    next,effects @ (if original=Some session.saved_identity.graph_id then resumed.effects
      else scoped_publications session.saved_identity resumed.effects)) (remember_current core,[]) sessions in
  {next=restore_visible next original;effects}
let cleanup_session core session =
  let empty=freeze_session session.saved_identity (initialize core.config |> Result.get_ok) in
  {empty with saved_asset_known_scopes=session.saved_asset_known_scopes;
    saved_asset_retirement_observed=session.saved_asset_retirement_observed;
    saved_assets_pending=session.saved_assets_pending;
    saved_protected_pending=session.saved_protected_pending}
let prune_sessions core =
  {core with resident_sessions=List.filter_map (fun session ->
    if List.mem session.saved_identity.graph_id core.resident_order
       || session.saved_current_graph_scope<>None || session.saved_websocket_owner<>None
       || session.saved_pending_effects<>[] || session.saved_assets_pending<>[]
       || session.saved_protected_pending<>[]
    then Some session
    else if session.saved_asset_known_scopes=[]
    then None
    else (
      (* Original native leases retain cleanup authority across graph/account
         retirement. This tombstone cannot acquire/read: it has no live snapshot,
         key, or execution owner. Keep it for idempotent release even after a
         checked cache close, including a lost per-handle ACK. *)
      Some(cleanup_session core session))) core.resident_sessions}
let step_residents core event =
  match event with
  | Resident_graphs_changed ids -> configure_residents core ids
  | Graph_selected id when core.resident_enabled && List.mem id core.resident_order ->
    let focused=restore_visible (remember_current core) (Some id) in
    (match scope_for_graph focused ~graph_id:id with
     | Some identity->run_session focused identity event | None->unchanged core)
  | Visible_graph_changed id when List.mem id (resident_graphs core) ->
    let core=remember_current core in
    let next=restore_visible core (Some id) in
    let next={next with cached_selected_graph=Some id} in
    let next,effects=save_cache next in
    {next;effects=publish next :: effects}
  | Visible_graph_changed _ -> unchanged core
  | Local_cache_deletion_requested id when List.mem id (resident_graphs core) -> unchanged core
  | _ when not core.resident_enabled ->
    let event = match event with
      | Local_graph_outbox_changed scope when graph_scope_is_current core scope ->
        Local_outbox_changed
      | event -> event in
    let transition=step_graph_policy core event in
    let next={transition.next with resident_next_generation=max core.resident_next_generation transition.next.public_state.snapshot.startup.graph_generation} in
    (match next.restored_residents with
     | Some ids when ids<>[] ->
       let restored=configure_residents {next with restored_residents=None} ids in
       {restored with effects=transition.effects @ restored.effects}
     | _ -> {transition with next})
  | Local_graph_outbox_changed scope -> run_session core scope Local_outbox_changed
  | Account_authenticated {user_id} when user_id=None || user_id<>core.user_id ->
    let retired=(remember_current core).resident_sessions in
    let closed,closes=List.fold_left(fun(sessions,effects) session ->
      if not(List.mem session.saved_identity.graph_id core.resident_order) then session::sessions,effects
      else let part=step_graph_policy (restore_session core session) Graph_picker_requested in
        freeze_session session.saved_identity part.next::sessions,
        effects @ scoped_publications session.saved_identity part.effects) ([],[]) retired in
    let signed_out=step_graph_policy core event in
    (* Account cleanup owns the old physical files. Already admitted requests
       must still receive their completion while their native owners retire. *)
    let cleanup=List.filter_map(fun session ->
      if session.saved_assets_pending=[] && session.saved_protected_pending=[]
         && session.saved_asset_known_scopes=[] then None
      else Some(cleanup_session signed_out.next session)) closed in
    {next={signed_out.next with resident_order=[];resident_sessions=cleanup;
      public_state={signed_out.next.public_state with snapshot={signed_out.next.public_state.snapshot with resident_graphs=[]}}};
      effects=closes @ signed_out.effects}
  | Online_cancelled scope when startup_scope_is_current core scope ->
    let visible=visible_identity core in
    let sessions=(remember_current core).resident_sessions in
    let next,effects=List.fold_left(fun(core,effects) session->
      let loaded=restore_session core session in
      let startup=loaded.public_state.snapshot.startup in
      let part=step_graph_policy loaded (Online_cancelled
        {account_generation=startup.account_generation;presentation_generation=startup.presentation_generation}) in
      remember_session session.saved_identity part.next,
        effects @ (if visible=Some session.saved_identity.graph_id then part.effects
          else scoped_publications session.saved_identity part.effects)) (remember_current core,[]) sessions in
    let next=restore_visible next visible in
    let effects=List.filter (function Publish(State_changed _)->false | _->true) effects in
    {next;effects=effects @ [publish next]}
  | Foreground_changed _ | Shutdown ->
    let sessions=(remember_current core).resident_sessions in
    let transition=List.fold_left (fun transition s ->
      let part=run_session transition.next s.saved_identity event in
      {next=part.next;effects=transition.effects @ part.effects}) (unchanged core) sessions in
    if event=Shutdown then {transition with next={transition.next with resident_order=[];
      public_state={transition.next.public_state with snapshot={transition.next.public_state.snapshot with resident_graphs=[];selected_graph=None}}}}
    else transition
  | _ ->
    match event_graph_scope core event with
    | Some identity -> run_session core identity event
    | None ->
      let transition=step_graph_policy core event in
      let next=match core.current_graph_scope,transition.next.current_graph_scope with
        | Some old,Some fresh when old<>fresh && old.graph_id=fresh.graph_id ->
          remember_current {transition.next with resident_sessions=List.filter
            (fun session->session.saved_identity<>old) transition.next.resident_sessions}
        | _->remember_current transition.next in
      (* Only a new network grant or explicit reauthentication may wake all
         residents. An unowned event must respect terminal failures and backoff. *)
      let resumed =
        match event with
        | Account_authenticated { user_id = Some _ } -> resume_resident_network next
        | _ when core.public_state.snapshot.startup.network_phase = Local_only ->
          resume_resident_network next
        | _ -> unchanged next
      in
      let transition={next=resumed.next;effects=transition.effects @ resumed.effects} in
      let next=transition.next in
      (* Catalog/authentication have one authority. Revoke removed sessions. *)
      let ids=List.filter (fun id -> Option.is_some (graph_in_catalog next.public_state.snapshot.catalog id)) next.resident_order in
      if ids<>next.resident_order then
        let reconciled=configure_residents next ids in
        {reconciled with effects=transition.effects @ reconciled.effects}
      else {transition with next}
;;

let step_resident_policy core event =
  let { next; effects } = step_residents core event in
  let next = prune_sessions next in
  let scopes core =
    List.filter_map (fun graph_id -> scope_for_graph core ~graph_id) (resident_graphs core)
  in
  let effects =
    if next.resident_enabled && scopes core <> scopes next
    then effects @ [ Publish (Resident_scopes_changed (scopes next)) ]
    else effects
  in
  { next; effects }
;;

(* Physical host settlement outlives the selected graph lens. Keep its tickets
   outside resident snapshots, including captured scopes without a saved session. *)
let step_host_assets core event =
  let transition = step_assets { core with assets_pending = core.host_assets_pending } event in
  { transition with next =
      { transition.next with
        host_assets_pending = transition.next.assets_pending
      ; assets_pending = core.assets_pending
      } }
;;

let step_host core = function
  | (Asset_requested {scope; action = (Close_asset_scope | Await_asset_operations); _}) as event
    when Host_cleanup_scopes.mem scope core.host_cleanup_scopes ->
    step_host_assets core event
  | (Runner_completed (Asset_cleanup_completion ({cleanup_ticket = ticket; _}, _))
    | Runner_completed (Asset_completion (ticket, _))) as event
    when List.exists (fun pending -> pending.asset_ticket = ticket) core.host_assets_pending ->
    step_host_assets core event
  | IO_fence_requested (id, scope) -> { next = core; effects = [ Run (Await_io (id, scope)) ] }
  | IO_fence_completed _ -> unchanged core
  |Host_fence_started fence->
    let current=Option.map(account_scope core)core.user_id in
    let owner_matches=Option.exists(fun (owner:account_scope)->
      Uri.equal owner.managed_sync_origin fence.owner.managed_sync_origin
      && owner.user_id=fence.owner.user_id && owner.account_generation=fence.owner.account_generation
      && owner.lifecycle_generation=fence.owner.lifecycle_generation)current in
    let replace_matches=match core.host_fence,fence.previous with
      |None,None->true
      |Some old,Some previous->old.id=previous && old.target=fence.target
      |Some old,None->old.id=fence.id && old.target=fence.target
      |_->false in
    if not owner_matches || not replace_matches || Rrbvec.length fence.captured_scopes>8192 then unchanged core else
    let residents=resident_graphs core in
    let core=remember_current{core with host_fence=Some fence;
      host_cleanup_scopes=Rrbvec.fold_left(fun scopes scope->Host_cleanup_scopes.add scope scopes)Host_cleanup_scopes.empty fence.captured_scopes;
      resident_enabled=true;resident_order=residents} in
    let closed=configure_residents core(List.filter(fun id->not(host_fence_blocks core id))residents) in
    (match fence.target with
    |One_graph _->closed
    |All_graphs->
      let scope={ (effect_scope_of_account fence.owner) with
        presentation_generation=None;lifecycle_generation=None } in
      {closed with effects=Run(Cancel_effects scope)::closed.effects})
  |Host_fence_released id->
    (match core.host_fence with
     |Some fence when fence.id=id->let next={core with host_fence=None;host_cleanup_scopes=Host_cleanup_scopes.empty} in {next;effects=[publish next]}
     |_->unchanged core)
  |Account_authenticated{user_id=Some user} when core.user_id=Some user
      && Option.exists(fun fence->fence.target=All_graphs)core.host_fence->unchanged core
  |(Catalog_refresh_requested _|Sign_in_requested _|Online_recovery_requested _)
    when Option.exists(fun fence->fence.target=All_graphs)core.host_fence->unchanged core
  |event->step_resident_policy core event
;;

let finish_background core (lease : lease) result =
  let core = { core with execution = Suspended } in
  let event = Foreground_changed { foreground = false; lifecycle_generation = core.lifecycle_generation } in
  let stopped =
    if core.current_graph_scope = Some lease.task.graph
    then step_graph_policy core event
    else if core.resident_enabled
    then run_session core lease.task.graph event
    else unchanged core
  in
  { stopped with effects = stopped.effects @ [ Publish (Background_finished (lease.task, result)) ] }
;;

let background_idle core lease =
  let sync_phase = core.public_state.snapshot.sync_phase in
  (sync_phase = Current || sync_phase = Paused)
  && core.websocket_live
  && (match core.websocket_owner with
      | Some { phase = Open; physical_scope } ->
        lease.caught_up_on = Some physical_scope && connection_is_current core physical_scope
      | _ -> false)
  && not (pull_in_progress core)
  && Option.is_none core.queued_authoritative_batch
  && Option.is_none core.pending_sync_inspection
  && Option.is_none core.pending_outbox_transition
  && Option.is_none core.submission_owner
  && Option.exists
       (fun sync ->
         List.for_all
           (fun (item : Overlay.submission_descriptor) ->
              match item.state with
              | Queued -> not (queued_submission_eligible item)
              | Submitted _ | Accepted_pending_authoritative _ | Stale_rejected_pending_authoritative _ ->
                false
              | Blocked -> true)
           (Overlay.sync_view_submissions sync))
       core.sync_view
;;

let new_background_task core (task : background_task) =
  Option.for_all (fun previous -> task.task_id > previous) core.last_background_task
  && background_target_current core task
;;

let continue transition step =
  let subsequent = step transition.next in
  { subsequent with effects = transition.effects @ subsequent.effects }
;;

let step_execution core event =
  match core.execution, event with
  | _, Foreground_changed { foreground; lifecycle_generation } ->
    if Option.exists (fun previous -> lifecycle_generation <= previous) core.execution_generation
    then unchanged core
    else
      let execution = if foreground then Foreground else Suspended in
      let revoked =
        match core.execution with
        | Background lease -> finish_background core lease Revoked
        | Foreground | Suspended -> unchanged core
      in
      continue revoked (fun core ->
        let next =
          { core with execution
          ; execution_generation = Some lifecycle_generation
          ; lifecycle_generation
          }
        in
        if execution = core.execution then unchanged next else step_host next event)
  | Suspended, Background_granted { task; now; soft_deadline } when new_background_task core task ->
    let delay_seconds = soft_deadline -. now in
    let core = { core with last_background_task = Some task.task_id } in
    if not (Float.is_finite delay_seconds) || delay_seconds <= 0.
    then unchanged core
    else
      let deadline_timer = core.next_effect_id in
      let core =
        { core with execution = Background { task; deadline_timer; caught_up_on = None }
        ; next_effect_id = deadline_timer + 1
        }
      in
      let timer = { id = deadline_timer; scope = effect_scope_of_graph task.graph; delay_seconds } in
      let opening = enforce_websocket_owner core (start_websocket core task.graph) in
      { opening with effects = Run (Schedule_timer timer) :: opening.effects }
  | Background lease, Background_expired task when task = lease.task ->
    finish_background core lease System_expired
  | Background lease, Timer_elapsed id when id = lease.deadline_timer ->
    finish_background core lease Soft_deadline_elapsed
  | (Suspended | Background _), Background_expired task when new_background_task core task ->
    unchanged { core with last_background_task = Some task.task_id }
  | Background _, Background_granted { task; _ } when new_background_task core task ->
    unchanged { core with last_background_task = Some task.task_id }
  | _, (Background_granted _ | Background_expired _) ->
    unchanged core
  | Background lease, (Shutdown | Restore_local_account _ | Account_authenticated { user_id = None }) ->
    continue (finish_background core lease Revoked) (fun core -> step_host core event)
  | Background lease, Account_authenticated { user_id } when user_id <> core.user_id ->
    continue (finish_background core lease Revoked) (fun core -> step_host core event)
  | Background lease, Online_cancelled scope when startup_scope_is_current core scope ->
    continue (finish_background core lease Revoked) (fun core -> step_host core event)
  | Background _, _ ->
    let transition = step_host core event in
    (match transition.next.execution with
     | Background lease when not (background_target_current transition.next lease.task) ->
       continue transition (fun core -> finish_background core lease Revoked)
     | Background lease when background_idle transition.next lease ->
       continue transition (fun core -> finish_background core lease Completed)
     | _ -> transition)
  | (Foreground | Suspended), _ -> step_host core event
;;

let host_fence_active core=core.host_fence

module Machine : Stm_spec.S
  with type t = t
   and type input_event = input_event
   and type output_instruction = output_instruction
   and type config = config
   and type init_error = init_error
   and type transition = transition = struct
  type nonrec t = t
  type nonrec input_event = input_event
  type nonrec output_instruction = output_instruction
  type nonrec config = config
  type nonrec init_error = init_error

  type nonrec transition = transition =
    { next : t
    ; effects : output_instruction list
    }

  let initial = initialize
  let step = step_execution

  let show_input_event = function
    | Host_fence_started _ -> "Host_fence_started"
    | Host_fence_released _ -> "Host_fence_released"
    | IO_fence_requested _ -> "IO_fence_requested"
    | IO_fence_completed _ -> "IO_fence_completed"
    | Asset_requested _ -> "Asset_requested"
    | Protected_requested _ -> "Protected_requested"
    | Restore_local_account _ -> "Restore_local_account"
    | Account_authenticated _ -> "Account_authenticated"
    | Local_feed_acknowledged -> "Local_feed_acknowledged"
    | Local_outbox_changed -> "Local_outbox_changed"
    | Resident_graphs_changed _ -> "Resident_graphs_changed"
    | Visible_graph_changed _ -> "Visible_graph_changed"
    | Local_graph_outbox_changed _ -> "Local_graph_outbox_changed"
    | Timeline_presented _ -> "Timeline_presented"
    | Graph_selected _ -> "Graph_selected"
    | Graph_picker_requested -> "Graph_picker_requested"
    | Sign_in_requested _ -> "Sign_in_requested"
    | Catalog_refresh_requested _ -> "Catalog_refresh_requested"
    | Online_recovery_requested _ -> "Online_recovery_requested"
    | Online_cancelled _ -> "Online_cancelled"
    | Local_account_unavailable _ -> "Local_account_unavailable"
    | E2ee_password_submitted _ -> "E2ee_password_submitted"
    | Local_cache_deletion_requested _ -> "Local_cache_deletion_requested"
    | Foreground_changed _ -> "Foreground_changed"
    | Background_granted _ -> "Background_granted"
    | Background_expired _ -> "Background_expired"
    | Graph_detached _ -> "Graph_detached"
    | Mirror_deleted _ -> "Mirror_deleted"
    | Mirror_inspected _ -> "Mirror_inspected"
    | Graph_attached _ -> "Graph_attached"
    | Graph_attachment_failed _ -> "Graph_attachment_failed"
    | Sync_inspected _ -> "Sync_inspected"
    | Outbox_transition_applied _ -> "Outbox_transition_applied"
    | Outbox_transition_superseded _ -> "Outbox_transition_superseded"
    | Outbox_transition_failed _ -> "Outbox_transition_failed"
    | Authoritative_batch_applied _ -> "Authoritative_batch_applied"
    | Authoritative_batch_deferred _ -> "Authoritative_batch_deferred"
    | Authoritative_batch_failed _ -> "Authoritative_batch_failed"
    | Snapshot_activated _ -> "Snapshot_activated"
    | Snapshot_activation_failed _ -> "Snapshot_activation_failed"
    | Runner_completed _ -> "Runner_completed"
    | Snapshot_download_progress _ -> "Snapshot_download_progress"
    | Websocket_opened _ -> "Websocket_opened"
    | Websocket_message _ -> "Websocket_message"
    | Websocket_protocol_error _ -> "Websocket_protocol_error"
    | Websocket_closed _ -> "Websocket_closed"
    | Websocket_retired _ -> "Websocket_retired"
    | Timer_elapsed _ -> "Timer_elapsed"
    | Shutdown -> "Shutdown"

  let show core =
    let { sync_phase; startup; _ } = (state core).snapshot in
    let phase =
      match sync_phase with
      | Offline -> "Offline"
      | Connecting -> "Connecting"
      | Pulling -> "Pulling"
      | Submitting -> "Submitting"
      | Current -> "Current"
      | Paused -> "Paused"
      | Failed -> "Failed"
    in
    Printf.sprintf
      "Sync(phase=%s, authenticated=%b, account=%d, presentation=%d, graph=%d, residents=%d, closed=%b)"
      phase
      startup.authenticated
      startup.account_generation
      startup.presentation_generation
      startup.graph_generation
      (List.length (resident_graphs core))
      core.closed
  ;;
end

let initial = Machine.initial
let step = Machine.step
let show_input_event = Machine.show_input_event
let show = Machine.show

module Test : Stm_spec.TEST
  with type t = t
   and type input_event = input_event
   and type output_instruction = output_instruction
   and type config = config
   and type init_error = init_error
   and type transition = transition = struct
  include Machine

  let global_scope : effect_scope =
    { account_generation = None
    ; graph_generation = None
    ; connection_generation = None
    ; presentation_generation = None
    ; lifecycle_generation = None
    }
  ;;

  let io_scope core =
    match admitted_graph_scope core with
    | Some graph -> effect_scope_of_graph graph
    | None ->
      Option.fold ~none:global_scope
        ~some:(fun user -> effect_scope_of_account (account_scope core user))
        core.user_id
  ;;

  (* Account/connection properties below observe the single-graph protocol.
     Resident routing can independently publish work for other graph owners. *)
  let single_graph_turn core =
    not (core.resident_enabled || core.closed || core.force_pull_pending)
  ;;

  let precond core = function
    | IO_fence_requested (id, scope) -> id >= 0L && scope = io_scope core
    | IO_fence_completed (id, _, _) -> id >= 0L
    | Sign_in_requested _ | Online_cancelled _ ->
      single_graph_turn core && Option.is_none core.host_fence
    | Websocket_opened scope ->
      single_graph_turn core
      && Option.for_all
           (fun owner -> owner.phase = Retiring || owner.physical_scope <> scope
                         || not (connection_is_current core scope))
           core.websocket_owner
    | Websocket_closed (scope, _) ->
      single_graph_turn core
      && Option.for_all
           (fun owner -> owner.phase = Retiring || owner.physical_scope <> scope
                         || connection_is_current core scope)
           core.websocket_owner
    | Websocket_retired _ -> single_graph_turn core
    | _ -> false
  ;;

  let preserves_graph before next =
    admitted_graph_scope next = admitted_graph_scope before
    && (state next).snapshot.selected_graph = (state before).snapshot.selected_graph
  ;;

  let same_observation before next =
    state next = state before
    && preserves_graph before next
    && next.websocket_owner = before.websocket_owner
    && next.reconnect_timer = before.reconnect_timer
    && next.pending_effects = before.pending_effects
    && next.next_effect_id = before.next_effect_id
  ;;

  let inert before { next; effects } =
    effects = [] && same_observation before next
  ;;

  let postcond before event ({ next; effects } as transition) =
    let prior = (state before).snapshot.startup in
    let after = (state next).snapshot.startup in
    let current (scope : startup_scope) =
      scope.account_generation = prior.account_generation
      && scope.presentation_generation = prior.presentation_generation
    in
    let same_graph = preserves_graph before next in
    let socket_effects =
      List.filter (function
        | Run (Start_websocket _ | Close_websocket _ | Schedule_timer _) -> true
        | _ -> false) effects
    in
    match event with
    | IO_fence_requested (id, scope) ->
      effects = [ Run (Await_io (id, scope)) ]
      && same_observation before next
    | IO_fence_completed _ -> inert before transition
    | Sign_in_requested scope when current scope ->
      same_graph
      && after = { prior with network_phase = Online_by_user }
      && List.mem (Publish (State_changed (state next))) effects
    | Online_cancelled scope when current scope ->
      same_graph
      && after.account_generation = prior.account_generation
      && after.presentation_generation = prior.presentation_generation + 1
      && after.network_phase = Local_only
      && not (after.authenticated || after.bootstrapping)
      && (state next).snapshot.sync_phase = Offline
      && not (state next).snapshot.timeline_presentation_pending
      && List.filter (function
           | Run (Cancel_network_effects _) | Publish (State_changed _) -> true
           | _ -> false) effects
         = [ Run (Cancel_network_effects
                   { global_scope with account_generation = Some prior.account_generation })
           ; Publish (State_changed (state next))
           ]
      && List.for_all (function Run (Close_websocket _) -> true | _ -> false) socket_effects
    | Sign_in_requested _ | Online_cancelled _ -> inert before transition
    | Websocket_closed (scope, _) ->
      (match before.websocket_owner with
       | Some owner when owner.physical_scope = scope && owner.phase <> Retiring ->
         same_graph
         && not next.websocket_live
         && next.websocket_owner = Some { physical_scope = scope; phase = Retiring }
         && next.connection_generation = before.connection_generation + 1
         && next.reconnect_timer = None
         && socket_effects = [ Run (Close_websocket scope) ]
         && (state next).snapshot.sync_phase = Offline
         && List.filter (function
              | Publish (State_changed _) | Run (Close_websocket _) -> true
              | _ -> false) effects
            = [ Publish (State_changed (state next)); Run (Close_websocket scope) ]
       | _ -> inert before transition)
    | Websocket_retired scope ->
      (match before.websocket_owner with
       | Some owner when owner.physical_scope = scope && owner.phase = Retiring ->
         let cancel = Run (Cancel_effects (effect_scope_of_connection scope)) in
         let retired = Option.for_all
             (fun owner -> owner.physical_scope <> scope) next.websocket_owner in
         let retry_expected =
           before.reconnect_pending && websocket_allowed before
           && admitted_graph_scope before = Some scope.graph
           && Option.is_none before.wanted_websocket
         in
         same_graph && retired && next.connection_generation = before.connection_generation
         && (match effects, socket_effects with
             | first :: _, [ Run (Schedule_timer timer) ] ->
               retry_expected && first = cancel && timer.delay_seconds > 0.
               && timer.scope = { (effect_scope_of_connection scope) with
                                   connection_generation = Some next.connection_generation }
             | first :: _, _ ->
               not retry_expected && first = cancel
             | [], _ -> false)
       | _ -> inert before transition)
    | Websocket_opened _ -> inert before transition
    | _ -> false
  ;;

  let arb_input_event core =
    let startup = (state core).snapshot.startup in
    let scope : startup_scope =
      { account_generation = startup.account_generation
      ; presentation_generation = startup.presentation_generation
      }
    in
    let stale = { scope with presentation_generation = scope.presentation_generation - 1 } in
    let startup_events =
      [ Sign_in_requested scope; Online_cancelled scope
      ; Sign_in_requested stale; Online_cancelled stale
      ]
    in
    let socket_events =
      let close scope =
        Websocket_closed (scope, Recoverable_close { message = None; attention = Transient_connection })
      in
      let stale_events (scope : connection_scope) =
        let stale = { scope with connection_generation = scope.connection_generation - 1 } in
        [ Websocket_opened stale; close stale; Websocket_retired stale ]
      in
      match core.websocket_owner, admitted_graph_scope core with
      | Some owner, _ ->
        let scope = owner.physical_scope in
        let live_events =
          if owner.phase = Retiring
          then [ Websocket_retired scope; Websocket_opened scope; close scope ]
          else if connection_is_current core scope
          then [ close scope; Websocket_retired scope ]
          else []
        in
        live_events @ stale_events scope
      | None, Some graph ->
        stale_events { graph; connection_generation = core.connection_generation }
      | None, None -> []
    in
    let scope = io_scope core in
    let io_events =
      QCheck.Gen.map
        (fun (id, completed) ->
          let id = Int64.of_int id in
          if completed then IO_fence_completed (id, scope, Ok ())
          else IO_fence_requested (id, scope))
        QCheck.Gen.(pair nat bool)
    in
    (startup_events @ socket_events)
    |> List.filter (precond core)
    |> List.map QCheck.Gen.return
    |> (fun events -> QCheck.Gen.oneof (io_events :: events))
    |> QCheck.make ~print:show_input_event
  ;;
end
