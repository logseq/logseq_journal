module Graph_service = Logseq_db_worker_lui.Logseq_db_worker_lui_service
module Error = Logseq_db_worker.Error

type device_state = { low_power : bool; thermal : int }

type background_event =
  | Triggered of device_state
  | Revoked
  | Expired of
      { elapsed_ms : int
      ; executor_start_ms : int option
      ; main_delay_ms : int
      ; device : device_state
      ; progress : (Logseq_db_worker_lui.Journal_background.stage * int) option
      }
  | Busy
  | Overloaded
  | Unavailable_executor
  | Invalid_configuration
  | Startup_unavailable
  | Delivery_rejected
  | Submitted of int
  | Pending_on_return of int option * device_state
  | Kept_pending of int
  | Previous_wake_date_missing
  | Refresh_denied
  | Refresh_restricted
  | Submission_failed of int
  | Registration_failed
  | No_wake
  | Outcome of Logseq_db_worker_lui.Journal_background.reason * int
      * Logseq_db_worker_lui.Journal_background.worker_failure option

type event =
  | Started
  | Backgrounded
  | Resumed
  | Background_sync of int64 * background_event
  | Startup of Journal_startup.startup_phase
  | Graph of Logseq_db_worker.graph_phase
  | Sync of Graph_service.sync_phase
  | Worker_error of Error.component * Error.code

type entry =
  { timestamp : string
  ; level : string
  ; source : string
  ; message : string
  }
[@@deriving yojson]

type query = Latest | Day of string | Older of string * int

type page =
  { days : string list
  ; day : string
  ; entries : entry list
  ; older : query option
  ; skipped : bool
  ; incomplete : bool
  }

type result = Empty | Unavailable | Page of page

let sync_phase_name : Graph_service.sync_phase -> string = function
  | Offline -> "Offline"
  | Connecting -> "Connecting"
  | Pulling -> "Pulling"
  | Submitting -> "Submitting"
  | Current -> "Current"
  | Paused -> "Paused"
  | Failed -> "Failed"
;;

let startup_phase_name : Journal_startup.startup_phase -> string = function
  | Signed_out -> "Signed out"
  | Loading_catalog -> "Loading catalog"
  | Awaiting_selection -> "Awaiting selection"
  | Restoring_local -> "Restoring local"
  | Deleting_local -> "Deleting local copy"
  | Bootstrapping -> "Bootstrapping"
  | Awaiting_e2ee_password -> "Awaiting E2EE password"
  | Ready -> "Ready"
  | Failed -> "Failed"
;;

let graph_phase_name : Logseq_db_worker.graph_phase -> string = function
  | Graph_closed -> "Closed"
  | Graph_opening -> "Opening"
  | Graph_open -> "Open"
  | Graph_closing -> "Closing"
  | Graph_failed -> "Failed"
;;

let journal = Logs.Src.create "Journal"
let startup = Logs.Src.create "Startup"
let graph = Logs.Src.create "Graph"
let sync = Logs.Src.create "Sync"
let worker = Logs.Src.create "Worker"
let background = Logs.Src.create "BackgroundSync"

let device_state { low_power; thermal } =
  let thermal =
    match thermal with
    | 0 -> "nominal"
    | 1 -> "fair"
    | 2 -> "serious"
    | 3 -> "critical"
    | _ -> "unknown"
  in
  Printf.sprintf "low power: %s · thermal: %s" (if low_power then "on" else "off") thermal
;;

let progress_message = function
  | None -> "no active OCaml delivery"
  | Some (stage, remaining) ->
    let stage =
      match (stage : Logseq_db_worker_lui.Journal_background.stage) with
      | Checking_account -> "checking account"
      | Restoring_graph -> "restoring graph"
      | Reconciling_account -> "reconciling account"
      | Syncing None -> "sync granted"
      | Syncing (Some phase) -> "sync granted · last graph snapshot: " ^ sync_phase_name phase
      | Updating_unread -> "updating unread"
    in
    Printf.sprintf "last stage: %s · Journal deadline in %dms" stage remaining
;;

let pending_time seconds =
  if seconds > 0 then Printf.sprintf "earliest in %ds" seconds
  else Printf.sprintf "earliest start passed %ds ago" (-seconds)
;;

let background_message = function
  | Triggered device -> Logs.Info, "Triggered · " ^ device_state device
  | Revoked -> Logs.Warning, "Cancelled: revoked"
  | Expired { elapsed_ms; executor_start_ms; main_delay_ms; device; progress } ->
    let start =
      match executor_start_ms with
      | None -> "not started at callback"
      | Some ms -> Printf.sprintf "+%dms" ms
    in
    Logs.Error,
    Printf.sprintf
      "Failed: iOS expired the task · callback at +%dms · executor: %s · main wait: %dms · %s · %s"
      elapsed_ms start main_delay_ms (progress_message progress) (device_state device)
  | Busy -> Logs.Warning, "Skipped: another refresh is active"
  | Overloaded -> Logs.Warning, "Skipped: executor limit reached"
  | Unavailable_executor -> Logs.Error, "Failed: executor unavailable"
  | Invalid_configuration -> Logs.Error, "Failed: invalid startup configuration"
  | Startup_unavailable -> Logs.Error, "Failed: headless startup unavailable"
  | Delivery_rejected -> Logs.Error, "Failed: delivery rejected"
  | Submitted seconds ->
    Logs.Info, Printf.sprintf "Wake request submitted · earliest in %ds" seconds
  | Pending_on_return (seconds, device) ->
    let status = match seconds with
      | Some seconds -> "wake request pending · " ^ pending_time seconds
      | None -> "iOS returned no pending wake date"
    in
    Logs.Info, "Foreground return: " ^ status ^ " · " ^ device_state device
  | Kept_pending seconds ->
    Logs.Info, "Kept pending wake request · " ^ pending_time seconds
  | Previous_wake_date_missing ->
    Logs.Info, "Before submission: iOS returned no pending date for the previous wake request"
  | Refresh_denied -> Logs.Warning, "Foreground return: Background App Refresh disabled"
  | Refresh_restricted -> Logs.Warning, "Foreground return: Background App Refresh restricted"
  | Submission_failed code ->
    let reason =
      match code with
      | 1 -> "scheduler unavailable"
      | 2 -> "too many pending requests"
      | 3 -> "not permitted"
      | 4 -> "immediate run ineligible"
      | _ -> "unknown scheduler error"
    in
    Logs.Error, "Wake request submission failed: " ^ reason
  | Registration_failed -> Logs.Error, "Refresh handler registration failed"
  | No_wake -> Logs.Info, "Foreground exit: no wake requested"
  | Outcome (reason, delay, failure) ->
    let level, result =
      match reason with
      | Completed -> Logs.Info, "Succeeded"
      | Foreground_active -> Logs.Info, "Skipped: foreground active"
      | Authentication_required -> Logs.Error, "Failed: authentication required"
      | Unlock_required -> Logs.Error, "Failed: unlock required"
      | Storage_unavailable -> Logs.Error, "Failed: storage unavailable"
      | Local_restore_failed -> Logs.Error, "Failed: local restore failed"
      | Ineligible -> Logs.Warning, "Skipped: ineligible"
      | System_expired -> Logs.Error, "Failed: system expiration"
      | Deadline_elapsed -> Logs.Error, "Failed: soft deadline elapsed"
      | Revoked -> Logs.Warning, "Cancelled: revoked"
      | Busy -> Logs.Warning, "Skipped: worker busy"
      | Worker_unavailable ->
        let detail = match failure with None -> "" | Some cause -> " · " ^ (cause :> string) in
        Logs.Error, "Failed: worker unavailable" ^ detail
    in
    let wake = if delay < 0 then "none" else Printf.sprintf "%ds" delay in
    level, result ^ " · recommended wake: " ^ wake
;;

let date day =
  Printf.sprintf "%04d-%02d-%02d" (day / 10000) (day / 100 mod 100) (day mod 100)
;;

let parse_filename name =
  try
    Scanf.sscanf name "%4d-%2d-%2d.jsonl%!" (fun year month day ->
      let value = year * 10000 + month * 100 + day in
      if Journal_validation.is_journal_day value && name = date value ^ ".jsonl"
      then Some value
      else None)
  with Scanf.Scan_failure _ | End_of_file | Failure _ -> None
;;

let regular path =
  try
    let stat = Unix.lstat path in
    stat.st_kind = S_REG && stat.st_uid = Unix.getuid () && stat.st_nlink = 1
  with Unix.Unix_error (ENOENT, _, _) -> false
;;

let prune ~writing directory today =
  let mkdir path =
    try Unix.mkdir path 0o700 with Unix.Unix_error (EEXIST, _, _) -> ()
  in
  (try mkdir directory with Unix.Unix_error (ENOENT, _, _) ->
    mkdir (Filename.dirname directory);
    mkdir directory);
  let stat = Unix.lstat directory in
  if stat.st_kind <> S_DIR || stat.st_uid <> Unix.getuid () || stat.st_perm land 0o077 <> 0
  then raise (Sys_error "Diagnostic log directory is not private");
  let today_index = Journal_calendar.days_from_civil today in
  let days = ref [] in
  Sys.readdir directory |> Array.iter (fun name ->
    match parse_filename name with
    | Some day when regular (Filename.concat directory name) ->
      let age = today_index - Journal_calendar.days_from_civil day in
      if abs age >= 7 then Unix.unlink (Filename.concat directory name)
      else days := day :: !days
    | _ -> ());
  let current, others = List.partition (( = ) today) !days in
  let others = List.sort (Fun.flip Int.compare) others in
  let capacity = if writing || current <> [] then 6 else 7 in
  List.drop capacity others |> List.iter (fun day ->
    Unix.unlink (Filename.concat directory (date day ^ ".jsonl")));
  List.map date (current @ List.take capacity others)
;;

let append directory previous_day instant level source message =
  let tm = Unix.localtime instant in
  let day = Journal_calendar.day_of_tm tm in
  if day <> !previous_day then (
    ignore (prune ~writing:true directory day);
    previous_day := day);
  let timestamp =
    Printf.sprintf "%sT%02d:%02d:%02d.%03d" (date day)
      tm.tm_hour tm.tm_min tm.tm_sec (int_of_float (instant *. 1000.) mod 1000)
  in
  let level = Logs.level_to_string (Some level) in
  let source = Logs.Src.name source in
  let line =
    entry_to_yojson { timestamp; level; source; message }
    |> Yojson.Safe.to_string
  in
  let path = Filename.concat directory (date day ^ ".jsonl") in
  let create = if regular path then [] else [Unix.O_CREAT; O_EXCL] in
  let fd = Unix.openfile path (O_RDWR :: O_APPEND :: O_CLOEXEC :: create) 0o600 in
  Fun.protect ~finally:(fun () -> Unix.close fd) (fun () ->
    let length = Unix.lseek fd 0 SEEK_END in
    let needs_separator =
      length > 0 && (
        ignore (Unix.lseek fd (-1) SEEK_END);
        let last = Bytes.create 1 in
        Unix.read fd last 0 1 = 1 && Bytes.get last 0 <> '\n')
    in
    let bytes = (if needs_separator then "\n" else "") ^ line ^ "\n" in
    let length = String.length bytes in
    if Unix.write_substring fd bytes 0 length <> length then raise (Sys_error "Short log write"))
;;

let read_page path before =
  In_channel.with_open_bin path (fun channel ->
    let length = in_channel_length channel in
    let limit = max 0 (min length before) in
    let start = max 0 (limit - 16384) in
    seek_in channel start;
    let data = really_input_string channel (limit - start) in
    let rec collect stop remaining entries skipped =
      if stop = 0 || remaining = 0 then entries, start + stop, skipped
      else
        let last = if data.[stop - 1] = '\n' then stop - 1 else stop in
        match String.rindex_from_opt data (last - 1) '\n' with
        | None when start > 0 ->
          if stop = String.length data then entries, start, true
          else entries, start + stop, skipped
        | previous ->
          let first = Option.value previous ~default:(-1) + 1 in
          let line = String.sub data first (last - first) in
          let entry =
            try entry_of_yojson (Yojson.Safe.from_string line) |> Result.to_option
            with Yojson.Json_error _ -> None
          in
          match entry with
          | Some entry when String.length entry.timestamp = 23 ->
            collect first (remaining - 1) (entry :: entries) skipped
          | _ -> collect first remaining entries true
    in
    let entries, offset, skipped = collect (String.length data) 40 [] false in
    List.rev entries, offset, skipped)
;;

let read directory query incomplete now =
  let today = Journal_calendar.day_of_tm (Unix.localtime now) in
  match prune ~writing:false directory today with
  | [] -> if incomplete then Unavailable else Empty
  | latest :: _ as days ->
    let day, before =
      match query with
      | Day day when List.mem day days -> day, max_int
      | Older (day, offset) when List.mem day days -> day, offset
      | Latest | Day _ | Older _ -> latest, max_int
    in
    let path = Filename.concat directory (day ^ ".jsonl") in
    let entries, offset, skipped = read_page path before in
    let older = if offset > 0 then Some (Older (day, offset)) else None in
    Page { days; day; entries; older; skipped; incomplete }
;;

type job =
  | Write of float * Logs.level * Logs.src * string * (unit -> unit)
  | Read of query * (result -> unit)
  | Stop

type t =
  { reporter : Logs.reporter
  ; enqueue : job -> unit
  ; thread : Thread.t
  ; directory : string
  ; mutable owners : int
  }

let start_writer directory clock =
  let pending = Queue.create () in
  let mutex = Mutex.create () in
  let ready = Condition.create () in
  let incomplete = Atomic.make false in
  let max_pending = 512 in
  let background_reserve = 32 in
  let limit source =
    if Logs.Src.equal source background then max_pending + background_reserve else max_pending
  in
  let enqueue job =
    let dropped = Mutex.protect mutex (fun () ->
      match job with
      | Write (_, _, source, _, over) when Queue.length pending >= limit source ->
        Atomic.set incomplete true;
        Some over
      | _ ->
        Queue.add job pending;
        Condition.signal ready;
        None)
    in
    Option.iter (fun over -> over ()) dropped
  in
  let report src level ~over k msgf =
    msgf (fun ?header:_ ?tags:_ fmt ->
      Format.kasprintf (fun message ->
        enqueue (Write (clock (), level, src, message, over));
        k ()) fmt)
  in
  let take () =
    Mutex.protect mutex (fun () ->
      while Queue.is_empty pending do Condition.wait ready mutex done;
      Queue.take pending)
  in
  let previous_day = ref 0 in
  let rec work () =
    match take () with
    | Stop -> ()
    | Write (instant, level, source, message, over) ->
      (try append directory previous_day instant level source message
       with Unix.Unix_error _ | Sys_error _ | Invalid_argument _ ->
         previous_day := 0;
         Atomic.set incomplete true);
      over ();
      work ()
    | Read (query, reply) ->
      let result =
        try read directory query (Atomic.get incomplete) (clock ())
        with Unix.Unix_error _ | Sys_error _ | Invalid_argument _ | End_of_file -> Unavailable
      in
      reply result;
      work ()
  in
  { reporter = { Logs.report }; enqueue; thread = Thread.create work (); directory; owners = 1 }
;;

let writers = Hashtbl.create 1

let create ~directory ~clock =
  let directory = Filename.concat directory "Diagnostics" in
  match Hashtbl.find_opt writers directory with
  | Some t -> t.owners <- t.owners + 1; t
  | None ->
    let t = start_writer directory clock in
    Hashtbl.add writers directory t;
    t
;;

let record ?(over = ignore) ?graph_id t event =
  let log source level message =
    let message =
      match graph_id with
      | None -> message
      | Some id ->
        let uuid = Logseq_db_types.Graph_types.Uuid.to_string id in
        Printf.sprintf "[graph-<%s>] %s" (String.sub uuid (String.length uuid - 4) 4) message
    in
    t.reporter.report source level ~over ignore (fun m -> m "%s" message)
  in
  let status failed = if failed then Logs.Error else Logs.Info in
  match event with
  | Started -> log journal Info "Started"
  | Backgrounded -> log journal Info "Entered background"
  | Resumed -> log journal Info "Returned to foreground"
  | Background_sync (id, event) ->
    let level, message = background_message event in
    log background level (if id = 0L then message else Printf.sprintf "#%Ld %s" id message)
  | Startup phase -> log startup (status (phase = Failed)) (startup_phase_name phase)
  | Graph phase -> log graph (status (phase = Graph_failed)) (graph_phase_name phase)
  | Sync phase -> log sync (status (phase = Failed)) (sync_phase_name phase)
  | Worker_error (component, code) ->
    log worker Error (Error.component_string component ^ " · " ^ Error.code_string code)
;;

let load t query reply = t.enqueue (Read (query, reply))

let close t =
  t.owners <- t.owners - 1;
  if t.owners = 0 then (
    Hashtbl.remove writers t.directory;
    t.enqueue Stop;
    Thread.join t.thread)
;;
