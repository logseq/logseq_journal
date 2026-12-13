module C = Logseq_db_worker_lui.Journal_cognito_session
module A = Alcotest

let now = 1_800_000_000.
let config : C.configuration =
  { issuer = "https://issuer.example/pool"; client_id = "client"; redirect_uri = "logseqjournal://auth/callback" }
;;

let stored : C.tokens =
  { id_token = "old-id"; access_token = "old-access"; refresh_token = "old-refresh"
  ; user_id = "test-user"; issuer = config.issuer; client_id = config.client_id; expires_at = now +. 60. }
;;

let url64 = Base64.encode_exn ~pad:false ~alphabet:Base64.uri_safe_alphabet
let json fields = Yojson.Safe.to_string (`Assoc fields)
let str value = `String value
let replace fields overrides = List.filter (fun (key, _) -> not (List.mem_assoc key overrides)) fields @ overrides

let stored_record (record : C.tokens) =
  json
    [ "idToken", str record.id_token; "accessToken", str record.access_token
    ; "refreshToken", str record.refresh_token; "userID", str record.user_id
    ; "issuer", str record.issuer; "clientID", str record.client_id
    ; "expiresAt", `Float (record.expires_at -. 978_307_200.) ]
;;

let jwt ?(header = []) ?(claims = []) ?(signature = "fixture-signature") use =
  let default_claims =
    [ "iss", str config.issuer; "sub", str stored.user_id; "iat", `Float now
    ; "exp", `Float (now +. 600.); "token_use", str use ]
    @ (if use = "id" then ["aud", str config.client_id; "nonce", str "nonce"]
       else ["client_id", str config.client_id])
  in
  [ replace ["alg", str "RS256"; "kid", str "one"] header |> json |> url64
  ; replace default_claims claims |> json |> url64
  ; url64 signature ]
  |> String.concat "."
;;

let token_body ?(id = jwt "id") ?(access = jwt "access") ?(overrides = []) () =
  replace
    [ "id_token", str id; "access_token", str access; "token_type", str "Bearer"
    ; "expires_in", `Int 600; "refresh_token", `Null ] overrides
  |> json
;;

let key =
  ["kid", str "one"; "kty", str "RSA"; "alg", str "RS256"; "use", str "sig"
  ; "n", str (url64 (String.make 256 '\x81')); "e", str (url64 "\x01\x00\x01")]
;;

let jwks keys = json ["keys", `List (List.map (fun key -> `Assoc key) keys)]
let response ?(status = 200) ?(redirected = false) body = Ok C.{ status; redirected; body }

type fixture =
  { owner : C.t
  ; durable : string option ref
  ; token_requests : int Atomic.t
  ; notifications : int Atomic.t
  }

let fixture ?(record = stored_record stored) ?(clock = fun () -> now)
      ?(token = fun () -> response (token_body ()))
      ?(keys = fun () -> response (jwks [key])) () =
  let durable = ref (Some record) in
  let token_requests = Atomic.make 0 and notifications = Atomic.make 0 in
  let owner =
    C.create ~now:clock
      { configuration = (fun () -> Ok config)
      ; load = (fun () -> Ok !durable)
      ; save = (fun record -> durable := Some record; Ok ())
      ; clear = (fun () -> durable := None; Ok ())
      ; retire_legacy = (fun () -> Ok ())
      ; changed = (fun () -> Atomic.incr notifications)
      ; request = (fun endpoint _ -> match endpoint with
        | C.Jwks -> keys ()
        | Revoke -> response ""
        | Token -> Atomic.incr token_requests; token ())
      ; verify_rs256 = (fun ~modulus ~exponent ~message ~signature ->
          A.(check int) "modulus bytes" 256 (String.length modulus);
          A.(check bool) "exponent and signing input" true
            (exponent = "\x01\x00\x01" && List.length (String.split_on_char '.' message) = 2);
          if signature = "fixture-signature" then Ok ()
          else Error (C.Failure (`Assoc ["reason", str "signatureInvalid"])))
      }
  in
  { owner; durable; token_requests; notifications }
;;

let worker_token fixture = C.id_token fixture.owner ~user_id:(Some stored.user_id)

let rejects reason = function
  | Error (C.Failure (`Assoc fields)) ->
    let actual = match List.assoc_opt "reason" fields with Some (`String code) -> code | _ -> "" in
    A.(check string) "rejection reason" reason actual
  | _ -> A.fail ("expected " ^ reason)
;;

let restore () =
  List.iter (fun (reason, record) ->
    let f = fixture ~record:(stored_record record) () in
    rejects reason (C.current_user f.owner);
    A.(check int) "invalid restore cannot refresh" 0 (Atomic.get f.token_requests))
    [ "issuerMismatch", { stored with issuer = "https://other.example" }
    ; "audienceMismatch", { stored with client_id = "other-client" }
    ; "subjectInvalid", { stored with user_id = "" }
    ; "idTokenMissing", { stored with id_token = "" }
    ; "accessTokenMissing", { stored with access_token = "" }
    ; "refreshTokenMissing", { stored with refresh_token = "" } ];
  List.iter (fun record ->
    let f = fixture ~record () in
    rejects "invalidRecord" (C.current_user f.owner);
    A.(check int) "invalid Keychain JSON cannot refresh" 0 (Atomic.get f.token_requests))
    [ "{}"; {|{"idToken":42}|}; "invalid-json" ];
  let f = fixture ~record:(stored_record { stored with expires_at = now +. 61. }) () in
  A.(check bool) "foreground and worker reuse the restored record" true
    (C.current_user f.owner = Ok (Some stored.user_id) && worker_token f = Ok stored.id_token);
  A.(check bool) "a background lease for a different account gets no token" true
    (C.id_token f.owner ~user_id:(Some "other-user") = Error C.Authentication_required);
  A.(check int) "usable restore cannot touch the network" 0 (Atomic.get f.token_requests)
;;

let validation () =
  let token ?id ?access ?overrides () = response (token_body ?id ?access ?overrides ()) in
  let with_id reason id = reason, (fun () -> token ~id ()), (fun () -> response (jwks [key])) in
  let with_key reason keys = reason, (fun () -> token ()), (fun () -> response (jwks keys)) in
  let override reason field value =
    reason, (fun () -> token ~overrides:[field, value] ()), (fun () -> response (jwks [key]))
  in
  let cases =
    [ with_id "criticalHeaderUnsupported" (jwt ~header:["crit", `Null] "id")
    ; with_id "algorithmUnsupported" (jwt ~header:["alg", str "HS256"] "id")
    ; with_id "signingKeyMissing" (jwt ~header:["kid", str "absent"] "id")
    ; with_key "signingKeyAmbiguous" [key; replace key ["kty", str "EC"]]
    ; with_key "signingKeyAlgorithmInvalid" [replace key ["alg", str "RS384"]]
    ; with_key "signingKeySizeInvalid" [replace key ["n", str "AA"]]
    ; with_id "base64Invalid" "%25.bb.cc"
    ; with_id "tokenSegmentsInvalid" "aa.bb"
    ; with_id "signatureInvalid" (jwt ~signature:"corrupt" "id")
    ; with_id "issuerMismatch" (jwt ~claims:["iss", str "https://other.example"] "id")
    ; with_id "audienceMismatch" (jwt ~claims:["aud", str "other-client"] "id")
    ; with_id "tokenUseMismatch" (jwt ~claims:["token_use", str "access"] "id")
    ; with_id "issuedAtInvalid" (jwt ~claims:["iat", `Float (now +. 61.)] "id")
    ; with_id "tokenExpired" (jwt ~claims:["exp", `Float now] "id")
    ; with_id "subjectInvalid" (jwt ~claims:["sub", str ""] "id")
    ; "subjectMismatch",
      (fun () -> token ~access:(jwt ~claims:["sub", str "other-user"] "access") ()),
      (fun () -> response (jwks [key]))
    ; "accountMismatch",
      (fun () -> token ~id:(jwt ~claims:["sub", str "other-user"] "id")
          ~access:(jwt ~claims:["sub", str "other-user"] "access") ()),
      (fun () -> response (jwks [key]))
    ; override "tokenTypeInvalid" "token_type" (str "other")
    ; override "expiresInInvalid" "expires_in" (`Int 0)
    ; override "refreshTokenMissing" "refresh_token" (str "")
    ; override "refreshTokenTooLarge" "refresh_token" (str (String.make 32_769 'r'))
    ; "responseTooLarge", (fun () -> response (String.make 131_073 'a')), (fun () -> response (jwks [key]))
    ; "responseTooLarge", (fun () -> token ()), (fun () -> response (String.make 262_145 'a'))
    ; "redirect", (fun () -> token ()), (fun () -> response ~redirected:true (jwks [key]))
    ]
  in
  List.iter (fun (reason, token, keys) ->
    let f = fixture ~token ~keys () in
    rejects reason (worker_token f);
    A.(check bool) "validation failure preserves the existing record" true
      (!(f.durable) = Some (stored_record stored)))
    cases;
  let f = fixture ~token:(fun () -> token ~overrides:["refresh_token", str "new-credential"] ()) () in
  A.(check bool) "start interactive authorization" true (C.begin_sign_in f.owner ~ticket:"interactive" = Ok ());
  rejects "nonceMismatch"
    (C.finish_sign_in f.owner ~ticket:"interactive" ~code:"code" ~verifier:"verifier" ~nonce:"wrong");
  A.(check bool) "sign-in installs the shared owner" true
    (C.finish_sign_in f.owner ~ticket:"interactive" ~code:"code" ~verifier:"verifier" ~nonce:"nonce" = Ok ()
     && worker_token f = Ok (jwt "id"));
  A.(check int) "worker reuses credentials installed by interactive sign-in" 2 (Atomic.get f.token_requests)
;;

let refresh_single_flight () =
  let entered = Semaphore.Binary.make false and finish = Semaphore.Binary.make false in
  let waiting = Semaphore.Binary.make false and calls = Atomic.make 0 in
  let clock () =
    if Atomic.fetch_and_add calls 1 = 1 then Semaphore.Binary.release waiting;
    now
  in
  let f = fixture ~clock ~token:(fun () ->
    Semaphore.Binary.release entered;
    Semaphore.Binary.acquire finish;
    response (token_body ())) () in
  let worker = ref (Error C.Cancelled) and foreground = ref (Error C.Cancelled) in
  let first = Thread.create (fun () -> worker := worker_token f) () in
  Semaphore.Binary.acquire entered;
  let second = Thread.create (fun () -> foreground := C.current_user f.owner) () in
  Semaphore.Binary.acquire waiting;
  Semaphore.Binary.release finish;
  Thread.join first;
  Thread.join second;
  A.(check bool) "both foreground and worker received the refreshed session" true
    (!worker = Ok (jwt "id") && !foreground = Ok (Some stored.user_id));
  A.(check int) "one refresh at the 60-second boundary" 1 (Atomic.get f.token_requests);
  let open Yojson.Safe.Util in
  let persisted = Option.get !(f.durable) |> Yojson.Safe.from_string in
  A.(check string) "refresh keeps the previous refresh token when omitted" stored.refresh_token
    (member "refreshToken" persisted |> to_string);
  A.(check (float 0.001)) "expiry stays relative to the original Codable Date epoch"
    (now +. 600. -. 978_307_200.) (member "expiresAt" persisted |> to_float)
;;

let invalid_grant () =
  let f = fixture ~token:(fun () -> response ~status:400 {|{"error":"invalid_grant"}|}) () in
  A.(check bool) "invalid grant requests sign-in and removes credentials" true
    (worker_token f = Error C.Authentication_required && !(f.durable) = None);
  A.(check bool) "future requests have no cached credential" true (C.current_user f.owner = Ok None);
  A.(check int) "no second network request after revocation" 1 (Atomic.get f.token_requests);
  A.(check int) "revocation notifies foreground listeners" 1 (Atomic.get f.notifications)
;;

let sign_out () =
  let entered = Semaphore.Binary.make false and finish = Semaphore.Binary.make false in
  let f = fixture ~token:(fun () ->
    Semaphore.Binary.release entered;
    Semaphore.Binary.acquire finish;
    response (token_body ())) () in
  let result = ref (Ok "") in
  let refresh = Thread.create (fun () -> result := worker_token f) () in
  Semaphore.Binary.acquire entered;
  A.(check bool) "sign-out completes during the outstanding refresh" true (C.sign_out f.owner = Ok ());
  Semaphore.Binary.release finish;
  Thread.join refresh;
  A.(check bool) "late refresh cannot publish or restore credentials" true
    (!result = Error C.Cancelled && !(f.durable) = None && C.current_user f.owner = Ok None)
;;

let sign_out_during_background_refresh () =
  let open Logseq_db_worker_lui in
  let module Background = Journal_background in
  let module Session = Journal_worker_session in
  let release_response = Semaphore.Binary.make false in
  let refreshing = Atomic.make None in
  let f = fixture ~token:(fun () ->
    Atomic.set refreshing (Some (Thread.self ()));
    Semaphore.Binary.acquire release_response;
    response (token_body ())) () in
  let config = Logseq_db_worker.Config.create
      ~application_support_directory:"/tmp/journal-background-cognito-test"
      ~target:(Managed_sync { base_url = "https://sync.example" })
      ~compatibility_profile:Logseq_65_33_or_newer
      ~response_budget_bytes:262_144 ~default_page_size:25
    |> Result.get_ok in
  let suspensions = Atomic.make 0 in
  let admission_started = Atomic.make false in
  let service = Journal_worker.Service.create ~push_topic_count:9 ~concurrency:Serial
      ~init:(fun _ _ -> Ok ())
      ~handle:(fun _ () request ->
        (match request with
         | Session.Service.Client_command (Set_foreground false) -> Atomic.incr suspensions
         | Client_command (Restore_local_account _ | Reconcile_authenticated_user { user_id = Some _ }
                          | Background_granted _) -> Atomic.set admission_started true
         | _ -> ());
        Ok Session.Service.Client_command_completed)
      ~shutdown:ignore () in
  let controller = Background.start ~service ~config ~cognito:f.owner
      ~load_binding:(fun () -> Ok (Some (stored.user_id, "https://sync.example")))
      ~wakeup:ignore () |> Result.get_ok in
  let await label ready =
    let deadline = Unix.gettimeofday () +. 5. in
    let rec loop () =
      Background.pump controller;
      if not (ready ()) then (
        if Unix.gettimeofday () >= deadline then A.fail label;
        Thread.delay 0.001;
        loop ())
    in
    loop ()
  in
  Fun.protect ~finally:(fun () ->
    Semaphore.Binary.release release_response;
    Background.stop controller) (fun () ->
    await "cold worker suspends" (fun () -> Atomic.get suspensions = 1);
    let task_id = 1L in
    A.(check bool) "delivery accepted" true (Background.deliver controller ~task_id);
    await "credential refresh reaches token endpoint" (fun () -> Option.is_some (Atomic.get refreshing));
    A.(check bool) "sign-out completes while the refresh response is held" true (C.sign_out f.owner = Ok ());
    Background.pump controller;
    A.(check bool) "one revoked failure with no wake" true
      (Background.take_outcome controller =
        Some { task_id; reason = Revoked; success = false; next_wake = No_wake });
    Semaphore.Binary.release release_response;
    Thread.join (Option.get (Atomic.get refreshing));
    Background.pump controller;
    (match Session.send (Background.session controller) (Client_command (Set_foreground false)) with
     | Accepted _ -> ()
     | _ -> A.fail "worker refused the ordering barrier");
    await "worker drains requests after refresh" (fun () -> Atomic.get suspensions = 2);
    A.(check bool) "late response cannot restore the signed-out account" true
      (!(f.durable) = None && C.current_user f.owner = Ok None);
    A.(check bool) "no restore, account reconciliation or lease grant" false (Atomic.get admission_started);
    A.(check bool) "no second task outcome" true (Background.take_outcome controller = None))
;;

let () =
  at_exit Logseq_db_worker_lui.Journal_worker_runtime.For_testing.final_shutdown;
  A.run "Cognito credential owner"
    ["session",
      [ A.test_case "validate durable restore and reuse valid credentials" `Quick restore
      ; A.test_case "enforce JWT, JWKS, response and nonce contracts" `Quick validation
      ; A.test_case "share the refresh flight across foreground and worker" `Quick refresh_single_flight
      ; A.test_case "invalid grant revokes cached and durable credentials" `Quick invalid_grant
      ; A.test_case "sign-out fences the late refresh" `Quick sign_out ]
    ; "headless controller",
      [ A.test_case "sign-out during refresh revokes background admission" `Quick
          sign_out_during_background_refresh ]]
;;
