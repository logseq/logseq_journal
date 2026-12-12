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
  ; load : unit -> (string option, error) result
  ; save : string -> (unit, error) result
  ; clear : unit -> (unit, error) result
  ; retire_legacy : unit -> (unit, error) result
  ; request : endpoint -> (string * string) list -> (response, error) result
  ; verify_rs256 :
      modulus:string -> exponent:string -> message:string -> signature:string -> (unit, error) result
  ; changed : unit -> unit
  }

type flight = { mutable outcome : (tokens option, error) result option }
type sign_in = { ticket : string; started : float }

type t =
  { backend : backend
  ; now : unit -> float
  ; lock : Mutex.t
  ; changed : Condition.t
  ; mutable loaded : bool
  ; mutable tokens : tokens option
  ; mutable force_refresh : bool
  ; mutable flight : flight option
  ; mutable signing_out : bool
  ; sign_in : sign_in option Atomic.t
  ; authority_generation : int64 Atomic.t
  ; authority_changed : (unit -> unit) Atomic.t
  }

let create ~now backend =
  { backend; now; lock = Mutex.create (); changed = Condition.create ()
  ; loaded = false; tokens = None; force_refresh = false; flight = None
  ; signing_out = false; sign_in = Atomic.make None
  ; authority_generation = Atomic.make 0L; authority_changed = Atomic.make ignore
  }
;;

let ( let* ) = Result.bind
let str value = `String value

let failure ?http_status ?oauth category source reason =
  let optional key convert = function None -> [] | Some value -> [key, convert value] in
  Failure
    (`Assoc
      ([ "category", str category; "source", str source; "reason", str reason ]
       @ optional "httpStatus" (fun value -> `Int value) http_status
       @ optional "oauth" str oauth))
;;

let unavailable = failure "unavailable" "native" "status"
let shape source = failure "invalidToken" source "responseShape"

module Json = struct
  let object_ = function `Assoc fields -> fields | _ -> raise Exit
  let list = function `List values -> values | _ -> raise Exit
  let field key fields = match List.assoc_opt key fields with Some value -> value | None -> raise Exit
  let string = function `String value -> value | _ -> raise Exit
  let str key fields = string (field key fields)
  let number = function
    | `Float value -> value
    | `Int value -> float_of_int value
    | `Intlit value -> float_of_string value
    | _ -> raise Exit
  let optional_string key fields =
    match List.assoc_opt key fields with None | Some `Null -> None | Some value -> Some (string value)

  let parse ?http_status source body decode =
    try
      if not (String.is_valid_utf_8 body) then raise Exit;
      let json = Yojson.Safe.from_string body in
      Ok (decode (object_ json))
    with Exit | Yojson.Json_error _ | Failure _ ->
      Error (failure ?http_status "invalidToken" source "responseShape")
end

type token_response =
  { id : string; access : string; refresh : string option; expires_in : float; token_type : string }

let decode_token_response body =
  Json.parse ~http_status:200 "token" body (fun fields ->
    let lifetime =
      match Json.field "expires_in" fields with
      | `Int seconds -> float_of_int seconds
      | `Intlit seconds -> Int64.of_string seconds |> Int64.to_float
      | `Float seconds
        when Float.is_finite seconds && Float.is_integer seconds
             && seconds >= -0x1p63 && seconds < 0x1p63 -> seconds
      | _ -> raise Exit
    in
    { id = Json.str "id_token" fields; access = Json.str "access_token" fields
    ; refresh = Json.optional_string "refresh_token" fields; expires_in = lifetime
    ; token_type = Json.str "token_type" fields })
;;

type key =
  { kid : string; kty : string; alg : string option; use : string option
  ; modulus : string; exponent : string }

let decode_jwks body =
  Json.parse ~http_status:200 "jwks" body (fun fields ->
    Json.list (Json.field "keys" fields)
    |> List.map (fun value ->
      let fields = Json.object_ value in
      { kid = Json.str "kid" fields; kty = Json.str "kty" fields
      ; alg = Json.optional_string "alg" fields; use = Json.optional_string "use" fields
      ; modulus = Json.str "n" fields; exponent = Json.str "e" fields }))
;;

type claims =
  { iss : string; token_use : string; exp : float; iat : float; sub : string
  ; aud : string option; client : string option; nonce : string option }

let reject reason = Error (failure "invalidToken" "tokenValidation" reason)
let require predicate reason = if predicate then Ok () else reject reason

let base64url value =
  let allowed = function 'a'..'z' | 'A'..'Z' | '0'..'9' | '-' | '_' -> true | _ -> false in
  let* () = require (value <> "" && String.for_all allowed value) "base64Invalid" in
  match Base64.decode ~pad:false ~alphabet:Base64.uri_safe_alphabet value with
  | Ok decoded -> Ok decoded
  | Error _ -> reject "base64Invalid"
;;

let signing_key keys kid =
  match List.filter (fun key -> key.kid = kid) keys with
  | [] -> reject "signingKeyMissing"
  | [key] ->
    let* () = require (key.kty = "RSA") "signingKeyTypeInvalid" in
    let* () = require (key.alg = None || key.alg = Some "RS256") "signingKeyAlgorithmInvalid" in
    let* () = require (key.use = None || key.use = Some "sig") "signingKeyUseInvalid" in
    let* modulus = base64url key.modulus in
    let* exponent = base64url key.exponent in
    let n = String.length modulus and e = String.length exponent in
    let* () = require (256 <= n && n <= 1024 && 1 <= e && e <= 8) "signingKeySizeInvalid" in
    Ok (modulus, exponent)
  | _ -> reject "signingKeyAmbiguous"
;;

let verified_claims backend keys token =
  let* () = require (String.length token <= 32_768) "tokenTooLarge" in
  match String.split_on_char '.' token with
  | [header; payload; signature] ->
    let* header_json = base64url header in
    let* fields = Json.parse "tokenHeader" header_json Fun.id in
    let* () = require (not (List.mem_assoc "crit" fields)) "criticalHeaderUnsupported" in
    let* algorithm, kid =
      try Ok (Json.str "alg" fields, Json.str "kid" fields)
      with Exit -> Error (shape "tokenHeader")
    in
    let* () = require (algorithm = "RS256") "algorithmUnsupported" in
    let* modulus, exponent = signing_key keys kid in
    let* signature = base64url signature in
    let* () = backend.verify_rs256 ~modulus ~exponent ~message:(header ^ "." ^ payload) ~signature in
    let* payload = base64url payload in
    Json.parse "tokenClaims" payload (fun fields ->
      { iss = Json.str "iss" fields; token_use = Json.str "token_use" fields
      ; exp = Json.number (Json.field "exp" fields); iat = Json.number (Json.field "iat" fields)
      ; sub = Json.str "sub" fields; aud = Json.optional_string "aud" fields
      ; client = Json.optional_string "client_id" fields; nonce = Json.optional_string "nonce" fields })
  | _ -> reject "tokenSegmentsInvalid"
;;

let validate backend (config : configuration) ~nonce ~previous ~now keys response =
  let* id = verified_claims backend keys response.id in
  let* access = verified_claims backend keys response.access in
  let validate_claims claims use =
    let* () = require (claims.iss = config.issuer) "issuerMismatch" in
    let* () = require (Float.is_finite claims.exp && claims.exp > now) "tokenExpired" in
    let* () = require (claims.token_use = use) "tokenUseMismatch" in
    require (Float.is_finite claims.iat && claims.iat <= now +. 60.) "issuedAtInvalid"
  in
  let* () = validate_claims id "id" in
  let* () = validate_claims access "access" in
  let* () = require (id.aud = Some config.client_id && access.client = Some config.client_id)
      "audienceMismatch" in
  let* () = require (nonce = None || id.nonce = nonce) "nonceMismatch" in
  let refresh =
    match response.refresh with
    | Some token -> token
    | None -> Option.fold ~none:"" ~some:(fun (tokens : tokens) -> tokens.refresh_token) previous
  in
  let* () = require (refresh <> "") "refreshTokenMissing" in
  let* () = require (id.sub <> "" && String.length id.sub <= 512) "subjectInvalid" in
  let* () = require (access.sub = id.sub) "subjectMismatch" in
  let* () = require (Option.for_all (fun (tokens : tokens) -> tokens.user_id = id.sub) previous)
      "accountMismatch" in
  let* () = require (String.lowercase_ascii response.token_type = "bearer") "tokenTypeInvalid" in
  let* () = require (response.expires_in > 0.) "expiresInInvalid" in
  let* () = require (String.length refresh <= 32_768) "refreshTokenTooLarge" in
  Ok
    { id_token = response.id; access_token = response.access; refresh_token = refresh
    ; user_id = id.sub; issuer = config.issuer; client_id = config.client_id
    ; expires_at = min id.exp (min access.exp (now +. response.expires_in)) }
;;

(* Preserve Foundation's original default Codable Date epoch, 2001-01-01 UTC. *)
let keychain_epoch = 978_307_200.

let decode_record record =
  try
    if not (String.is_valid_utf_8 record) then raise Exit;
    let fields = Yojson.Safe.from_string record |> Json.object_ in
    let expires_at = Json.number (Json.field "expiresAt" fields) +. keychain_epoch in
    if not (Float.is_finite expires_at) then raise Exit;
    Ok
      { id_token = Json.str "idToken" fields
      ; access_token = Json.str "accessToken" fields
      ; refresh_token = Json.str "refreshToken" fields
      ; user_id = Json.str "userID" fields
      ; issuer = Json.str "issuer" fields
      ; client_id = Json.str "clientID" fields
      ; expires_at
      }
  with Exit | Not_found | Yojson.Json_error _ | Failure _ ->
    Error (failure "storage" "keychainLoad" "invalidRecord")
;;

let encode_record tokens =
  `Assoc
    [ "idToken", str tokens.id_token; "accessToken", str tokens.access_token
    ; "refreshToken", str tokens.refresh_token; "userID", str tokens.user_id
    ; "issuer", str tokens.issuer; "clientID", str tokens.client_id
    ; "expiresAt", `Float (tokens.expires_at -. keychain_epoch) ]
  |> Yojson.Safe.to_string
;;

let load_record t =
  let* record = t.backend.load () in
  match record with
  | None -> Ok None
  | Some record -> decode_record record |> Result.map Option.some
;;

let save_record t tokens = t.backend.save (encode_record tokens)

let restore_record (config : configuration) (tokens : tokens) =
  let reject reason = Error (failure "invalidToken" "sessionRestore" reason) in
  if tokens.issuer <> config.issuer then reject "issuerMismatch"
  else if tokens.client_id <> config.client_id then reject "audienceMismatch"
  else if tokens.user_id = "" then reject "subjectInvalid"
  else if tokens.id_token = "" then reject "idTokenMissing"
  else if tokens.access_token = "" then reject "accessTokenMissing"
  else if tokens.refresh_token = "" then reject "refreshTokenMissing"
  else Ok ()
;;

(* Hold the lock through Keychain operations so a late write cannot follow a
   sign-out clear. Network requests and signature validation run outside it. *)
let restore t =
  if t.loaded then Ok ()
  else (
    let* stored = load_record t in
    let* () =
      match stored with
      | None -> Ok ()
      | Some tokens ->
        let* config = t.backend.configuration () in
        restore_record config tokens
    in
    t.tokens <- stored;
    t.loaded <- true;
    Ok ())
;;

let publish t tokens =
  let user = Option.map (fun (token : tokens) -> token.user_id) in
  let revoked = tokens = None || user t.tokens <> user tokens in
  t.loaded <- true;
  t.force_refresh <- false;
  t.tokens <- tokens;
  if revoked then (
    Atomic.set t.authority_generation (Int64.succ (Atomic.get t.authority_generation));
    (Atomic.get t.authority_changed) ())
;;

let authority_generation t = Atomic.get t.authority_generation
let set_authority_wakeup t wake = Atomic.set t.authority_changed wake

let settle t flight outcome =
  flight.outcome <- Some outcome;
  t.flight <- None;
  Condition.broadcast t.changed
;;

let fence_refresh t =
  Option.iter (fun flight -> settle t flight (Error Cancelled)) t.flight
;;

let oauth_error body =
  match if String.is_valid_utf_8 body then Yojson.Safe.from_string body else `Null with
  | `Assoc fields -> (match List.assoc_opt "error" fields with Some (`String s) -> Some s | _ -> None)
  | _ | exception Yojson.Json_error _ -> None
;;

let token_response t form =
  let* response = t.backend.request Token form in
  let fail ?oauth category reason =
    Error (failure ~http_status:response.status ?oauth category "token" reason)
  in
  if response.redirected then fail "request" "redirect"
  else if String.length response.body > 131_072 then fail "request" "responseTooLarge"
  else if response.status = 200 then Ok response.body
  else (
    let oauth = oauth_error response.body in
    let category =
      if response.status = 400 && oauth = Some "invalid_grant" then "invalidGrant" else "request"
    in
    let oauth = Option.map (function
      | ("invalid_request" | "invalid_client" | "invalid_grant" | "unauthorized_client"
        | "unsupported_grant_type" | "invalid_scope" | "access_denied" | "server_error"
        | "temporarily_unavailable") as code -> code
      | _ -> "unknown") oauth
    in
    fail ?oauth category "httpStatus")
;;

let validated_response t config ~admitted ~nonce ~previous form =
  let* response = token_response t form in
  let* response = decode_token_response response in
  let* () = admitted () in
  let* jwks = t.backend.request Jwks [] in
  let fail category reason =
    Error (failure ~http_status:jwks.status category "jwks" reason)
  in
  if jwks.status <> 200 then fail "request" "httpStatus"
  else if jwks.redirected then fail "request" "redirect"
  else if String.length jwks.body > 262_144 then fail "invalidToken" "responseTooLarge"
  else (
    let* () = admitted () in
    let* keys = decode_jwks jwks.body in
    validate t.backend config ~nonce ~previous ~now:(t.now ()) keys response)
;;

let invalid_grant = function
  | Failure (`Assoc fields) -> List.assoc_opt "category" fields = Some (str "invalidGrant")
  | _ -> false
;;

let notify t = try t.backend.changed () with _ -> ()

let refresh t flight previous =
  let admitted () =
    Mutex.protect t.lock (fun () ->
      if flight.outcome = None then Ok () else Error Cancelled)
  in
  let response =
    try
      let* config = t.backend.configuration () in
      validated_response t config ~admitted ~nonce:None ~previous:(Some previous)
        [ "grant_type", "refresh_token"; "client_id", config.client_id
        ; "refresh_token", previous.refresh_token ]
    with _ -> Error unavailable
  in
  let result, changed =
    Mutex.protect t.lock (fun () ->
      match flight.outcome with
      | Some outcome -> outcome, false
      | None ->
        let changed = ref false in
        let result =
          try match response with
          | Ok tokens ->
            let* () = save_record t tokens in
            publish t (Some tokens);
            Ok (Some tokens)
          | Error error when invalid_grant error ->
            publish t None;
            let* () = t.backend.clear () in
            changed := true;
            Error Authentication_required
          | Error error -> Error error
          with _ -> Error unavailable
        in
        settle t flight result;
        result, !changed)
  in
  if changed then notify t;
  result
;;

type acquisition =
  | Resolved of (tokens option, error) result
  | Refresh of flight * tokens

let acquire t ~user_id =
  let acquisition =
    Mutex.protect t.lock (fun () ->
      let decide () =
        if t.signing_out then Error Cancelled
        else (
          let* () = restore t in
          match t.tokens with
          | None -> Ok (Resolved (Ok None))
          | Some tokens when Option.is_some user_id && user_id <> Some tokens.user_id ->
            Error Authentication_required
          | Some tokens when not t.force_refresh && tokens.expires_at -. t.now () > 60. ->
            Ok (Resolved (Ok (Some tokens)))
          | Some tokens ->
            (match t.flight with
             | None ->
               let flight = { outcome = None } in
               t.flight <- Some flight;
               Ok (Refresh (flight, tokens))
             | Some flight ->
               while flight.outcome = None do Condition.wait t.changed t.lock done;
               let outcome = Option.get flight.outcome in
               (* A sign-out or replacement can win the lock after refresh
                  publishes and before this waiter resumes. *)
               let current =
                 match outcome with
                 | Ok (Some updated) ->
                   (match t.tokens with Some active -> active == updated | None -> false)
                 | Ok None | Error _ -> true
               in
               Ok (Resolved (if current then outcome else Error Cancelled))))
      in
      match decide () with Ok acquisition -> acquisition | Error error -> Resolved (Error error))
  in
  match acquisition with
  | Resolved result -> result
  | Refresh (flight, previous) -> refresh t flight previous
;;

let current_user t =
  Result.map (Option.map (fun (tokens : tokens) -> tokens.user_id)) (acquire t ~user_id:None)
;;

let id_token t ~user_id =
  let* tokens = acquire t ~user_id in
  match tokens with Some tokens -> Ok tokens.id_token | None -> Error Authentication_required
;;

let invalidate t ~user_id ~token =
  Mutex.protect t.lock (fun () ->
    match t.tokens with
    | Some current when current.user_id = user_id && current.id_token = token ->
      t.force_refresh <- true
    | None | Some _ -> ())
;;

let begin_sign_in t ~ticket =
  Mutex.protect t.lock (fun () ->
    if t.signing_out then Error Cancelled
    else (
      let* () = restore t in
      Atomic.set t.sign_in (Some { ticket; started = t.now () });
      Ok ()))
;;

let cancel_sign_in t ~ticket =
  let current = Atomic.get t.sign_in in
  match current with
  | Some active when active.ticket = ticket -> ignore (Atomic.compare_and_set t.sign_in current None : bool)
  | _ -> ()
;;

let finish_sign_in t ~ticket ~code ~verifier ~nonce =
  let attempt = Atomic.get t.sign_in in
  let admitted () =
    match attempt with
    | Some active when active.ticket = ticket && Atomic.get t.sign_in == attempt ->
      if t.now () -. active.started <= 300. then Ok ()
      else Error (failure "expired" "browser" "status")
    | _ -> Error Cancelled
  in
  let* () = admitted () in
  let* config = t.backend.configuration () in
  let* tokens = validated_response t config ~admitted ~nonce:(Some nonce) ~previous:None
      [ "grant_type", "authorization_code"; "client_id", config.client_id
      ; "redirect_uri", config.redirect_uri; "code", code; "code_verifier", verifier ] in
  let* () = Mutex.protect t.lock (fun () ->
    let* () = admitted () in
    fence_refresh t;
    let previous = t.tokens in
    let* () = save_record t tokens in
    if Atomic.compare_and_set t.sign_in attempt None then (
      publish t (Some tokens);
      Ok ())
    else (
      (* The browser was cancelled during the Keychain write. Restore the old
         record while still holding the credential authority. *)
      publish t None;
      let* () =
        match previous with Some tokens -> save_record t tokens | None -> t.backend.clear ()
      in
      publish t previous;
      Error Cancelled))
  in
  ignore (t.backend.retire_legacy () : (unit, error) result);
  notify t;
  Ok ()
;;

let sign_out t =
  let clear () =
    if t.signing_out then Error Cancelled
    else (
      t.signing_out <- true;
      Atomic.set t.sign_in None;
      fence_refresh t;
      let previous =
        match t.tokens with
        | Some _ as current -> current
        | None -> Result.value (load_record t) ~default:None
      in
      publish t None;
      match t.backend.clear () with
      | Ok () -> Ok previous
      | Error error ->
        t.signing_out <- false;
        Error error)
  in
  let* previous = Mutex.protect t.lock clear in
  Fun.protect
    ~finally:(fun () -> Mutex.protect t.lock (fun () -> t.signing_out <- false))
    (fun () ->
      let* () = t.backend.retire_legacy () in
      notify t;
      Option.iter (fun (tokens : tokens) ->
        let result =
          let* config = t.backend.configuration () in
          t.backend.request Revoke [ "client_id", config.client_id; "token", tokens.refresh_token ]
        in
        ignore (result : (response, error) result))
        previous;
      Ok ())
;;

(* Swift moves opaque bytes into and out of the existing Keychain item. *)
external call_native : string -> string = "journal_cognito_native_call"

let fields = function `Assoc fields -> fields | _ -> raise Exit
let field key json = List.assoc key (fields json)
let string = function `String value -> value | _ -> raise Exit
let optional convert = function `Null -> None | value -> Some (convert value)
let option convert = function None -> `Null | Some value -> convert value
let utf8 key json = string (field key json)
let binary s = str (Base64.encode_exn s)

let invoke operation args decode =
  try
    let result =
      `Assoc (("operation", str operation) :: args)
      |> Yojson.Safe.to_string |> call_native |> Yojson.Safe.from_string
    in
    match List.assoc_opt "failure" (fields result) with
    | Some failure -> Error (Failure failure)
    | None -> Ok (decode (field "value" result))
  with _ -> Error unavailable
;;

let unit _ = ()

let load_background_binding () =
  invoke "loadBackgroundBinding" [] (optional (fun value ->
    utf8 "userId" value, utf8 "managedSyncOrigin" value))
;;

let production_config =
  { issuer = "https://cognito-idp.us-east-1.amazonaws.com/us-east-1_dtagLnju8"
  ; client_id = "69cs1lgme7p8kbgld8n5kseii6"
  ; redirect_uri = "logseqjournal://auth/callback"
  }
;;

let oauth_origin = "https://logseq-prod.auth.us-east-1.amazoncognito.com"

module Transport = Logseq_sync_effect_runner.Effect_runner

let request endpoint form =
  let uri, form, source, maximum_response_bytes =
    match endpoint with
    | Token -> oauth_origin ^ "/oauth2/token", Some form, "token", 131_072
    | Jwks -> production_config.issuer ^ "/.well-known/jwks.json", None, "jwks", 262_144
    | Revoke -> oauth_origin ^ "/oauth2/revoke", Some form, "revoke", 131_072
  in
  let transport_error = failure "request" source "transport" in
  try
    let* tls_authenticator =
      Transport.system_tls_authenticator () |> Result.map_error (fun _ -> transport_error)
    in
    let mask = Unix.sigprocmask Unix.SIG_BLOCK [] in
    Fun.protect ~finally:(fun () -> ignore (Unix.sigprocmask Unix.SIG_SETMASK mask : int list))
      (fun () ->
        Journal_worker_eio_backend.run (fun env ->
          Transport.oauth_http_request ~tls_authenticator ~network:env#net ~clock:env#clock
            ~uri:(Uri.of_string uri) ~form ~maximum_response_bytes))
    |> Result.map (fun (status, body) ->
      let redirected = List.mem status [301; 302; 303; 307; 308] in
      { status; body; redirected })
    |> Result.map_error (function
      | `Transport -> transport_error
      | `Response_too_large ->
        let category = if endpoint = Jwks then "invalidToken" else "request" in
        failure category source "responseTooLarge")
  with _ -> Error transport_error
;;

let production =
  create ~now:Unix.gettimeofday
    { configuration = (fun () -> Ok production_config)
    ; load = (fun () -> invoke "load" [] (optional (fun json -> Base64.decode_exn (string json))))
    ; save = (fun record -> invoke "save" ["record", binary record] unit)
    ; clear = (fun () -> invoke "clear" [] unit)
    ; retire_legacy = (fun () -> invoke "retireLegacy" [] unit)
    ; request
    ; verify_rs256 = (fun ~modulus ~exponent ~message ~signature ->
        invoke "verifyRS256"
          [ "modulus", binary modulus; "exponent", binary exponent
          ; "message", binary message; "signature", binary signature ] unit)
    ; changed = (fun () -> ignore (invoke "changed" [] unit : (unit, error) result))
    }
;;

let dispatch request =
  let result =
    try
      let json = Yojson.Safe.from_string request in
      let get name = utf8 name json in
      let status = Result.map (fun () -> `Null) in
      match get "operation" with
      | "currentUser" -> current_user production |> Result.map (option str)
      | "idToken" -> id_token production ~user_id:None |> Result.map str
      | "beginSignIn" -> begin_sign_in production ~ticket:(get "ticket") |> status
      | "finishSignIn" -> finish_sign_in production ~ticket:(get "ticket")
          ~code:(get "code") ~verifier:(get "verifier") ~nonce:(get "nonce") |> status
      | "signOut" -> sign_out production |> status
      | _ -> Error unavailable
    with _ -> Error unavailable
  in
  Yojson.Safe.to_string (`Assoc (match result with
    | Ok value -> ["value", value]
    | Error Authentication_required -> ["authenticationRequired", `Bool true]
    | Error Cancelled -> ["cancelled", `Bool true]
    | Error (Failure failure) -> ["failure", failure]))
;;

let register_native_entry () =
  Callback.register "journal_ocaml_cognito_json" dispatch;
  Callback.register "journal_ocaml_cognito_cancel" (fun ticket ->
    cancel_sign_in production ~ticket;
    "")
;;
