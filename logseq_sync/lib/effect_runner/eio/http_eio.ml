type response =
  { status : int
  ; headers : (string * string) list
  ; body : string
  }

exception Transport_error of string
exception Retire_attempt

let fail message = raise (Transport_error message)
let port uri = Option.value (Uri.port uri) ~default:443
let successful_status status = status >= 200 && status < 300
let next_attempt = Atomic.make 0

let write_upload ~guard ~report writer bytes =
  let total = String.length bytes in
  let rec write offset =
    if offset = total
    then Httpun.Body.Writer.close writer
    else (
      let length = min (256 * 1024) (total - offset) in
      let next = offset + length in
      Httpun.Body.Writer.write_string writer ~off:offset ~len:length bytes;
      Httpun.Body.Writer.flush writer (function
        | `Written -> guard (fun () ->
            report ~transferred_bytes:next ~total_bytes:(Some total);
            write next)
        | `Closed -> ()))
  in
  write 0
;;

let header name headers =
  List.find_map
    (fun (key, value) ->
       if String.equal (String.lowercase_ascii key) name then Some value else None)
    headers
;;

let exception_message = function
  | Transport_error message -> message
  | End_of_file -> "premature HTTP EOF"
  | Eio.Time.Timeout -> "HTTP transport timed out"
  | error -> Tls_client_eio.transport_failure ~operation:"httpTransport" error
;;

let tls_stream_socket flow =
  let module Socket = struct
    type t = Tls_eio.t
    type tag = [ `Generic ]

    let read_methods = []
    let single_read = Eio.Flow.single_read
    let single_write = Eio.Flow.single_write
    let copy destination ~src = Eio.Flow.copy src destination

    (* HTTP request output completion must not send TLS close_notify while the
       response is still streaming. The attempt owner closes the complete flow. *)
    let shutdown flow = function
      | `Send -> ()
      | (`Receive | `All) as direction -> Eio.Flow.shutdown flow direction
    ;;

    let close = Eio.Resource.close
  end
  in
  Eio.Resource.T (flow, Eio.Net.Pi.stream_socket (module Socket))
;;

let with_attempt ?on_upload_progress ~sw ~authenticator ~network ~clock ~response_budget request ~consume =
  Eio.Switch.check sw;
  let id = Atomic.fetch_and_add next_attempt 1 in
  let stage = ref "setup"
  and received = ref 0 in
  let outcome = ref None
  and fenced = ref false in
  let completed, complete = Eio.Promise.create () in
  let settle value =
    if not !fenced
    then (
      (* An error may follow body EOF in the same parser call. Preserve the first
         failure until the driver returns to the operation owner. *)
      (match !outcome, value with
       | Some (Error _), _ -> ()
       | _, Error _ -> outcome := Some value
       | None, Ok _ -> outcome := Some value
       | Some (Ok _), Ok _ -> ());
      ignore (Eio.Promise.try_resolve complete () : bool))
  in
  let guard f =
    if
      (not !fenced)
      &&
      match !outcome with
      | Some (Error _) -> false
      | _ -> true
    then (
      try f () with
      | Eio.Cancel.Cancelled _ as cancelled -> raise cancelled
      | exn -> settle (Error (exception_message exn)))
  in
  let log result =
    Eio.traceln
      "sync HTTP attempt=%d stage=%s received=%d outcome=%s"
      id
      !stage
      !received
      result
  in
  try
    (try
       Eio.Switch.run (fun owner ->
         Fun.protect
           ~finally:(fun () -> fenced := true)
           (fun () ->
              let host =
                match Uri.host request.Http.uri with
                | Some host -> host
                | None -> fail "HTTPS host is missing"
              in
              let dns_failure = ref None in
              let flow =
                match
                  Tls_client_eio.connect_diagnosed
                    ~on_diagnostic:(fun source -> dns_failure := Some source)
                    ~sw:owner
                    ~authenticator
                    ~network
                    ~clock
                    ~host
                    ~port:(port request.uri)
                with
                | Ok flow -> flow
                | Error Tls_client_eio.Invalid_dns_host ->
                  fail "TLS setup failed: invalid DNS host"
                | Error Tls_client_eio.No_network_address ->
                  fail ("TLS setup failed: no network address"
                    ^ Option.fold ~none:"" ~some:(fun source -> " (" ^ source ^ ")") !dns_failure)
                | Error Tls_client_eio.Authentication_failed ->
                  fail "TLS authentication failed"
                | Error (Tls_client_eio.Setup_failed "invalid TLS configuration") ->
                  fail "TLS setup failed: invalid TLS configuration"
                | Error (Tls_client_eio.Setup_failed "all resolved addresses failed") ->
                  fail "TLS setup failed: all resolved addresses failed"
                | Error (Tls_client_eio.Setup_failed "DNS/TCP dial timed out") ->
                  fail "TLS setup failed: DNS/TCP dial timed out"
                | Error (Tls_client_eio.Setup_failed source) ->
                  (match Tls_client_eio.safe_setup_detail source with
                   | Some detail -> fail ("TLS setup failed: " ^ detail)
                   | None -> fail "TLS connection setup failed")
              in
              let started = Eio.Time.now clock in
              Fun.protect
                ~finally:(fun () ->
                  response_budget
                  := max 0. (!response_budget -. (Eio.Time.now clock -. started)))
                (fun () ->
                   Eio.Time.with_timeout_exn clock !response_budget (fun () ->
                     let client =
                       Httpun_eio.Client.create_connection
                         ~sw:owner
                         (tls_stream_socket flow)
                     in
                     let error_handler error =
                       let message =
                         match error with
                         | `Malformed_response _ -> "malformed HTTP response"
                         | `Invalid_response_body_length _ ->
                           "invalid HTTP response body length"
                         | `Exn exn -> exception_message exn
                       in
                       settle (Error message)
                     in
                     let request_method =
                       match request.Http.operation with
                       | Get -> `GET
                       | Put _ -> `PUT
                       | Post _ -> `POST
                     in
                     let response_handler response body =
                       guard (fun () ->
                         let status =
                           Httpun.Status.to_code response.Httpun.Response.status
                         in
                         let headers = Httpun.Headers.to_list response.headers in
                         let framing =
                           match Httpun.Response.body_length ~request_method response with
                           | `Fixed length -> Printf.sprintf "length:%Ld" length
                           | `Chunked -> "chunked"
                           | `Close_delimited -> "close-delimited"
                           | `Error _ -> "invalid-framing"
                         in
                         stage := Printf.sprintf "body:%d:%s" status framing;
                         consume ~status ~headers ~received ~guard ~settle body)
                     in
                     let host_header =
                       if port request.uri = 443
                       then host
                       else Printf.sprintf "%s:%d" host (port request.uri)
                     in
                     let request_headers =
                       match request.Http.operation with
                       | Get -> request.headers
                       | Put bytes | Post bytes ->
                         ("content-length", string_of_int (String.length bytes))
                         :: request.headers
                     in
                     let headers =
                       Httpun.Headers.of_list
                         (("host", host_header)
                          :: request_headers)
                     in
                     let target = Uri.path_and_query request.uri in
                     let descriptor =
                       Httpun.Request.create
                         ~headers
                         request_method
                         (if target = "" then "/" else target)
                     in
                     stage := "headers";
                     let writer =
                       Httpun_eio.Client.request
                         client
                         descriptor
                         ~error_handler
                         ~response_handler
                     in
                     (match request.Http.operation, on_upload_progress with
                      | Put bytes, Some report -> write_upload ~guard ~report writer bytes
                      | (Put bytes | Post bytes), _ ->
                        Httpun.Body.Writer.write_string writer bytes;
                        Httpun.Body.Writer.close writer
                      | Get, _ -> Httpun.Body.Writer.close writer);
                     Eio.Promise.await completed;
                     Eio.Fiber.check ();
                     (* Cancellation of this private switch interrupts blocked I/O and joins
              the adapter. Fence its cleanup callbacks before that cancellation. *)
                     fenced := true;
                     raise Retire_attempt))))
     with
     | Retire_attempt -> ());
    Eio.Fiber.check ();
    log "retired";
    Option.value !outcome ~default:(Error "HTTP driver retired without an outcome")
  with
  | Eio.Cancel.Cancelled _ as cancelled ->
    log "cancelled-retired";
    raise cancelled
  | exn ->
    log "failed-retired";
    Error (exception_message exn)
;;

let read_body ~maximum_bytes ~received ~guard ~settle ~on_chunk ~on_eof body =
  let rec read () =
    Httpun.Body.Reader.schedule_read
      body
      ~on_eof:(fun () -> guard on_eof)
      ~on_read:(fun chunk ~off ~len ->
        guard (fun () ->
          if len > maximum_bytes - !received
          then (
            settle (Error "HTTP body exceeds its configured bound");
            Httpun.Body.Reader.close body)
          else (
            on_chunk (Bigstringaf.substring chunk ~off ~len);
            received := !received + len;
            read ())))
  in
  read ()
;;

let request_once ?on_transfer_progress ~sw ~authenticator ~network ~clock ~response_budget request =
  let on_upload_progress =
    match request.Http.expected_content_type, request.operation with
    | Asset_binary, Put _ -> on_transfer_progress
    | _ -> None
  in
  with_attempt
    ?on_upload_progress
    ~sw
    ~authenticator
    ~network
    ~clock
    ~response_budget
    request
    ~consume:(fun ~status ~headers ~received ~guard ~settle body ->
      let buffer = Buffer.create 4096 in
      let on_chunk =
        match request.Http.expected_content_type, on_transfer_progress with
        | Asset_download _, Some report when successful_status status ->
          let total_bytes =
            match header "transfer-encoding" headers with
            | Some _ -> None
            | None ->
              (match Option.bind (header "content-length" headers) int_of_string_opt with
               | Some length when length > 0 -> Some length
               | _ -> None)
          in
          (fun data ->
            Buffer.add_string buffer data;
            report ~transferred_bytes:(!received + String.length data) ~total_bytes)
        | _ -> Buffer.add_string buffer
      in
      read_body
        ~maximum_bytes:request.Http.maximum_response_bytes
        ~received
        ~guard
        ~settle
        ~on_chunk
        ~on_eof:(fun () -> settle (Ok { status; headers; body = Buffer.contents buffer }))
        body)
;;

let redirect_status = function
  | 301 | 302 | 303 | 307 | 308 -> true
  | _ -> false
;;

let redirect request headers =
  match header "location" headers with
  | None -> Error "HTTP redirect is missing Location"
  | Some location ->
    let next = Uri.resolve "" request.Http.uri (Uri.of_string location) in
    if
      Uri.userinfo next <> None
      || Uri.fragment next <> None
      || not (Http.same_origin request.uri next)
    then Error "HTTP redirect changed authority or contains unsafe credentials"
    else Ok { request with uri = next }
;;

let follow_redirects attempt request =
  let rec follow remaining request =
    Result.bind (attempt request) (fun response ->
      if redirect_status response.status
      then
        if
          match request.Http.operation with
          | Put _ | Post _ -> true
          | Get -> false
        then Error "Asset uploads cannot redirect"
        else if remaining = 0
        then Error "HTTP redirect limit exceeded"
        else Result.bind (redirect request response.headers) (follow (remaining - 1))
      else Ok (request, response))
  in
  follow 3 request
;;

let protected f =
  try f () with
  | Eio.Cancel.Cancelled _ as cancelled -> raise cancelled
  | Eio.Time.Timeout -> Error "HTTP transport timed out"
  | exception_ -> Error (exception_message exception_)
;;

let response_deadline (request : Http.request) =
  let asset_bytes =
    match request.expected_content_type, request.operation with
    | Asset_download { estimated_wire_bytes }, Get ->
      Option.value estimated_wire_bytes ~default:0
    | Asset_binary, Put bytes -> String.length bytes
    | _ -> 0
  in
  if asset_bytes <= 8 * 1024 * 1024
  then 30.
  else 30. +. (Float.of_int (min asset_bytes (280 * 1024 * 1024)) /. 262144.)
;;

let perform ?on_transfer_progress ~sw ~authenticator ~network ~clock request =
  Tls_client_eio.initialize_rng ();
  let deadline = response_deadline request in
  let response_budget = ref deadline in
  let on_transfer_progress =
    Option.map
      (fun report ->
         let last_report = ref (Eio.Time.now clock) in
         fun ~transferred_bytes ~total_bytes ->
           let now = Eio.Time.now clock in
           if now < !last_report then last_report := now
           else if now -. !last_report >= 1.
           then (
             last_report := now;
             report ~transferred_bytes ~total_bytes))
      on_transfer_progress
  in
  let perform () =
    Result.bind
      (follow_redirects
         (request_once ?on_transfer_progress ~sw ~authenticator ~network ~clock ~response_budget)
         request)
      (fun (request, response) ->
         if successful_status response.status
         then
           Result.map
             (fun () -> response)
             (Http.validate_response_content_type request response.headers)
         else Ok response)
  in
  protected (fun () ->
    match request.expected_content_type with
    | Asset_download _ -> Eio.Time.with_timeout_exn clock deadline perform
    | _ -> perform ())
;;

(* OAuth requests carry credentials in the body and use a fixed endpoint.
   Return the original status and body for the caller's validation. *)
let perform_oauth ~sw ~authenticator ~network ~clock request =
  Tls_client_eio.initialize_rng ();
  let deadline = 15. in
  protected (fun () ->
    Eio.Time.with_timeout_exn clock deadline (fun () ->
      request_once ~sw ~authenticator ~network ~clock ~response_budget:(ref deadline) request))
  |> Result.map_error (function
    | "HTTP body exceeds its configured bound" -> `Response_too_large
    | _ -> `Transport)
;;

let remove_partial path =
  try Sys.remove path with
  | Sys_error _ -> ()
;;

let download_once
      ~response_budget
      ~sw
      ~authenticator
      ~network
      ~clock
      ~request
      ~destination
      ~maximum_bytes
      ~on_progress
  =
  let partial = ref None
  and channel = ref None in
  Fun.protect
    ~finally:(fun () ->
      Option.iter close_out_noerr !channel;
      Option.iter remove_partial !partial)
    (fun () ->
       let result =
         with_attempt
           ~sw
           ~authenticator
           ~network
           ~clock
           ~response_budget
           request
           ~consume:(fun ~status ~headers ~received ~guard ~settle body ->
             if not (successful_status status)
             then settle (Ok { status; headers; body = "" })
             else (
               (match Http.validate_response_content_type request headers with
                | Ok () -> ()
                | Error message -> fail message);
               let total_bytes =
                 Option.bind (header "content-length" headers) int_of_string_opt
                 |> fun count ->
                 match count with
                 | Some n when n >= 0 -> Some n
                 | _ -> None
               in
               if Option.fold ~none:false ~some:(fun n -> n > maximum_bytes) total_bytes
               then fail "snapshot artifact exceeds its configured bound";
               let path, output =
                 Filename.open_temp_file
                   ~temp_dir:(Filename.dirname destination)
                   ~mode:[ Open_binary ]
                   (Filename.basename destination ^ ".")
                   ".partial"
               in
               partial := Some path;
               channel := Some output;
               let progress count =
                 on_progress
                   Bootstrap.{ received_bytes = count; total_bytes; datom_count = None }
               in
               progress 0;
               read_body
                 ~maximum_bytes
                 ~received
                 ~guard
                 ~settle
                 body
                 ~on_chunk:(fun data ->
                   output_string output data;
                   progress (!received + String.length data))
                 ~on_eof:(fun () -> settle (Ok { status; headers; body = "" }))))
       in
       Result.bind result (fun response ->
         match !partial, !channel with
         | Some path, Some output ->
           (try
              (* The attempt has retired; no network callback survives publication. *)
              flush output;
              close_out output;
              channel := None;
              Sys.rename path destination;
              partial := None;
              Ok response
            with
            | exn -> Error (exception_message exn))
         | None, None -> Ok response
         | _ -> Error "incomplete artifact output state"))
;;

let download
      ~sw
      ~authenticator
      ~network
      ~clock
      ~request
      ~destination
      ~maximum_bytes
      ~on_progress
  =
  Tls_client_eio.initialize_rng ();
  if maximum_bytes <= 0
  then Error "snapshot artifact bound must be positive"
  else (
    let response_budget = ref 120. in
    protected (fun () ->
      Result.map
        snd
        (follow_redirects
           (fun request ->
              download_once
                ~response_budget
                ~sw
                ~authenticator
                ~network
                ~clock
                ~request
                ~destination
                ~maximum_bytes
                ~on_progress)
           request)))
;;
