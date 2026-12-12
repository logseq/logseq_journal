type t
type dependency_error = Invalid_dependency of string
type create_error = Invalid_create of string

(** Keep the switch, pump and callbacks alive through retirement. [submit]
    returning does not acknowledge completion. *)

type runtime

val runtime
  :  fork:(sw:Eio.Switch.t -> (unit -> unit) -> unit)
  -> sleep:(float -> unit)
  -> (runtime, dependency_error) result

type transport
type tls_authenticator
type id_token_provider

val id_token_provider
  :  acquire:(Logseq_sync_pure_reducer.Core.account_scope -> (string, string) result)
  -> invalidate:(Logseq_sync_pure_reducer.Core.account_scope -> token:string -> unit)
  -> id_token_provider

type authenticated_failure =
  | Unauthorized
  | Forbidden
  | Request_failed of string

val tls_authenticator : X509.Authenticator.t -> tls_authenticator
val system_tls_authenticator : unit -> (tls_authenticator, dependency_error) result

(** Bounded HTTPS request to the caller's OAuth endpoint. Redirects are
    returned as status responses and never followed. *)
val oauth_http_request
  :  tls_authenticator:tls_authenticator
  -> network:_ Eio.Net.t
  -> clock:_ Eio.Time.clock
  -> uri:Uri.t
  -> form:(string * string) list option
  -> maximum_response_bytes:int
  -> (int * string, [ `Response_too_large | `Transport ]) result

type websocket_liveness =
  | Disabled
  | Ping_pong of
      { interval_seconds : float
      ; timeout_seconds : float
      }

val transport
  :  tls_authenticator:tls_authenticator
  -> network:_ Eio.Net.t
  -> clock:_ Eio.Time.clock
  -> websocket_liveness:websocket_liveness
  -> (transport, dependency_error) result

type local_store

val local_store
  :  ?asset_cache_budget_bytes:int64
  -> ?asset_maximum_file_bytes:int
  -> ?asset_pending_budget_bytes:int64
  -> application_support_directory:string
  -> unit
  -> (local_store, dependency_error) result

type artifact_store

val artifact_store : staging_directory:string -> (artifact_store, dependency_error) result

type wrapped_key_load_error =
  | Wrapped_graph_key_unavailable of string
  | Local_private_key_unavailable of string

type secrets

val secrets
  :  unlock_private_key:
       (managed_sync_origin:Uri.t
        -> user_id:string
        -> password:string
        -> private_key_package:string
        -> (unit, string) result)
  -> unlock_graph_key:
       (managed_sync_origin:Uri.t
        -> user_id:string
        -> encrypted_graph_key:string
        -> (string, string) result)
  -> load_wrapped_graph_key:
       (managed_sync_origin:Uri.t
        -> user_id:string
        -> graph_id:Logseq_sync_pure_reducer.Core.graph_id
        -> (string, wrapped_key_load_error) result)
  -> verify_and_save_wrapped_graph_key:
       (managed_sync_origin:Uri.t
        -> user_id:string
        -> graph_id:Logseq_sync_pure_reducer.Core.graph_id
        -> encrypted_graph_key:string
        -> (unit, string) result)
  -> delete_account_secrets:
       (managed_sync_origin:Uri.t -> user_id:string -> (unit, string) result)
  -> (secrets, dependency_error) result

type crypto

val crypto
  :  encrypt_aes_gcm:(key:string -> plaintext:string -> (string * string, string) result)
  -> decrypt_aes_gcm:
       (key:string -> iv:string -> ciphertext:string -> (string, string) result)
  -> (crypto, dependency_error) result

val apple_secrets : unit -> (secrets, dependency_error) result
val apple_crypto : unit -> (crypto, dependency_error) result

type dependencies

val dependencies
  :  runtime:runtime
  -> transport:transport
  -> local_store:local_store
  -> artifact_store:artifact_store
  -> secrets:secrets
  -> crypto:crypto
  -> id_token_provider:id_token_provider
  -> (dependencies, dependency_error) result

(** [on_asset_progress] observes intermediate HTTP body byte counts for live
    asset operations, at most once per second per transfer. It has no bearing
    on completion. A transfer may finish without an intermediate sample. *)
val create
  :  ?on_asset_diagnostic:(scope:Logseq_sync_pure_reducer.Core.graph_scope
       -> operation:string
       -> request_operation:string
       -> Logseq_db_types.Failure_diagnostic.t
       -> unit)
  -> ?on_asset_progress:(scope:Logseq_sync_pure_reducer.Core.graph_scope
       -> Logseq_db_types.Asset_transfer_progress.t
       -> unit)
  -> sw:Eio.Switch.t
  -> dependencies
  -> post:(Logseq_sync_pure_reducer.Core.event -> unit)
  -> (t, create_error) result

(** The runner deduplicates I/O and completions for asset and protected-value
    tickets in memory. After shutdown, repeated [Await_operations] or
    [Prepare_graph_asset_deletion] submissions may still post cancellation. *)
val submit : t -> Logseq_sync_pure_reducer.Core.runner_effect -> unit

(** Checked physical cleanup for the original retired logical account. The
    caller must hold its lifecycle fence and join admitted IO first. Retained
    native leases preserve their cache and return Error; this issues no authority. *)
val retire_account:t -> account:Logseq_sync_pure_reducer.Core.account_scope -> (unit,string)result

(** Stop this runner's admission and cancel owned work. The enclosing switch and
    lifecycle owner still own actual I/O/callback joining; this unit return is not
    a checked per-account cleanup receipt. *)
val shutdown : t -> unit
