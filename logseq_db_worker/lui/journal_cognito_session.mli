(** The shared credential owner is called from system threads. Native storage
    preserves the Apple Keychain record and verifies RSA signatures. *)
type tokens =
  { id_token : string
  ; access_token : string
  ; refresh_token : string
  ; user_id : string
  ; issuer : string
  ; client_id : string
  ; expires_at : float
  }

type configuration = { issuer : string; client_id : string; redirect_uri : string }
type endpoint = Token | Jwks | Revoke
type response = { status : int; redirected : bool; body : string }
type error = Authentication_required | Cancelled | Failure of Yojson.Safe.t

type backend =
  { configuration : unit -> (configuration, error) result
  (** Opaque bytes from the existing Keychain item. *)
  ; load : unit -> (string option, error) result
  ; save : string -> (unit, error) result
  ; clear : unit -> (unit, error) result
  ; retire_legacy : unit -> (unit, error) result
  ; request : endpoint -> (string * string) list -> (response, error) result
  ; verify_rs256 :
      modulus:string -> exponent:string -> message:string -> signature:string -> (unit, error) result
  ; changed : unit -> unit
  }

type t

val create : now:(unit -> float) -> backend -> t
val current_user : t -> (string option, error) result

(** Fences a background verification on sign-out or credential replacement.
    There is one headless subscriber. Its wakeup must only schedule its pump
    and must not call back into the credential owner. *)
val authority_generation : t -> int64
val set_authority_wakeup : t -> (unit -> unit) -> unit

(** Read the existing native local account binding without invoking UI or
    accepting an uncommitted account proposal. Returns user and sync origin. *)
val load_background_binding : unit -> ((string * string) option, error) result

(** A worker can only acquire credentials belonging to its reconciled account.
    The browser adapter passes [None] to use the currently installed account. *)
val id_token : t -> user_id:string option -> (string, error) result
val invalidate : t -> user_id:string -> token:string -> unit
val begin_sign_in : t -> ticket:string -> (unit, error) result
val cancel_sign_in : t -> ticket:string -> unit

val finish_sign_in
  :  t -> ticket:string -> code:string -> verifier:string -> nonce:string -> (unit, error) result

val sign_out : t -> (unit, error) result

(** Both the Apple authentication adapter and the production worker use this owner. *)
val production : t

(** Register the Apple authentication adapter after OCaml runtime startup. *)
val register_native_entry : unit -> unit
