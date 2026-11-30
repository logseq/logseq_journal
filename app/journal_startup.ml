module Graph_service = Logseq_db_worker_lui.Logseq_db_worker_lui_service

module Error = struct
  type t = Invalid of string

  let to_string (Invalid message) = message
end

type startup_phase =
  | Signed_out
  | Loading_catalog
  | Awaiting_selection
  | Restoring_local
  | Bootstrapping
  | Deleting_local
  | Awaiting_e2ee_password
  | Ready
  | Failed

type startup_error_owner =
  | Authentication
  | Catalog
  | Local_restore
  | Bootstrap
  | E2ee
  | Graph
  | Local_deletion

type startup_recovery =
  | Sign_in
  | Refresh_catalog
  | Begin_online_recovery
  | Submit_e2ee_password
  | Retry_graph_open

type startup_error =
  { owner : startup_error_owner
  ; message : string
  ; recovery : startup_recovery option
  }

type startup_state =
  { phase : startup_phase
  ; error : startup_error option
  }

let startup_error ~awaiting_e2ee_password stage message =
  let owner, recovery =
    match stage with
    | Graph_service.During_authentication -> Authentication, Some Sign_in
    | During_catalog -> Catalog, Some Refresh_catalog
    | During_local_restore -> Local_restore, Some Begin_online_recovery
    | During_bootstrap -> Bootstrap, Some Begin_online_recovery
    | During_e2ee ->
      E2ee, Some (if awaiting_e2ee_password then Submit_e2ee_password
                  else Begin_online_recovery)
  in
  { owner; message; recovery }
;;

let graph_matches snapshot (graph : Logseq_db_worker.graph_state) =
  graph.generation = snapshot.Graph_service.startup.graph_generation
  && Option.equal
       Logseq_db_types.Graph_types.Uuid.equal
       graph.graph_id
       snapshot.selected_graph
;;

let derive ~snapshot ~(graph : Logseq_db_worker.graph_state) =
  let facts = snapshot.Graph_service.startup in
  let graph_is_current = graph_matches snapshot graph in
  let ready =
    (facts.authenticated || facts.local_access=Graph_service.Local_available)
    && graph_is_current
    && graph.phase = Logseq_db_worker.Graph_open
    && not snapshot.timeline_presentation_pending
  in
  if Option.is_some snapshot.local_deletion && not ready
  then (
    match snapshot.local_deletion with
    | Some (Graph_service.Deletion_in_progress _) ->
      { phase = Deleting_local; error = None }
    | Some (Graph_service.Deletion_failed _) ->
      { phase = Failed
      ; error =
          Some
            { owner = Local_deletion
            ; message =
                Option.value snapshot.last_error ~default:"Local graph deletion failed."
            ; recovery = None
            }
      }
    | None -> assert false)
  else if ready
  then { phase = Ready; error = None }
  else if facts.local_access=Graph_service.Local_unavailable Graph_service.No_local_account
  then {phase=Signed_out;error=None}
  else if facts.awaiting_selection then {phase=Awaiting_selection;error=None}
  else if facts.awaiting_e2ee_password then
    (match facts.failure with
     | None -> {phase=Awaiting_e2ee_password;error=None}
     | Some stage -> {phase=Failed;error=Some(startup_error ~awaiting_e2ee_password:true stage
         (Option.value snapshot.last_error ~default:"Unable to unlock the graph."))})
  else if facts.local_access = Graph_service.Local_unavailable Graph_service.Local_catalog_unavailable
          && facts.authenticated && facts.catalog_loading && Option.is_none facts.failure
  then { phase = Loading_catalog; error = None }
  else if (match facts.local_access with Graph_service.Local_unavailable _ -> true | _ -> false)
  then
    let error=startup_error ~awaiting_e2ee_password:false
      (Option.value facts.failure ~default:Graph_service.During_local_restore)
      (Option.value snapshot.last_error ~default:"Local graph data is unavailable.") in
    let error=if facts.local_access=Graph_service.Local_unavailable Graph_service.Local_restore_failed
      then {error with recovery=Some Retry_graph_open} else error in
    {phase=Failed;error=Some error}
  else if not facts.authenticated
  then
    (match facts.failure with
     | Some stage -> { phase = Failed; error = Some (startup_error ~awaiting_e2ee_password:facts.awaiting_e2ee_password stage
         (Option.value snapshot.last_error ~default:"Startup failed.")) }
     | None when facts.restoring_local -> { phase = Restoring_local; error = None }
     | None -> { phase = Signed_out; error = None })
  else if graph_is_current && graph.phase = Graph_failed
  then
    { phase = Failed
    ; error =
        Some
          { owner = Graph
          ; message =
              Option.fold
                ~none:"Graph open failed."
                ~some:Logseq_db_worker.Error.message
                graph.error
          ; recovery = Some Retry_graph_open
          }
    }
  else (
    match facts.failure with
    | Some stage ->
      { phase = Failed
      ; error =
          Some
            (startup_error
               ~awaiting_e2ee_password:facts.awaiting_e2ee_password
               stage
               (Option.value snapshot.last_error ~default:"Startup failed."))
      }
    | None when facts.catalog_loading -> { phase = Loading_catalog; error = None }
    | None when facts.awaiting_selection -> { phase = Awaiting_selection; error = None }
    | None when facts.awaiting_e2ee_password ->
      { phase = Awaiting_e2ee_password; error = None }
    | None when facts.bootstrapping -> { phase = Bootstrapping; error = None }
    | None -> { phase = Restoring_local; error = None })
;;

type t = Logseq_db_worker.Config.t

let magic = "LDB1"
let header_size = 8
let maximum_payload_bytes = 1024 * 1024
let error format = Printf.ksprintf (fun message -> Error (Error.Invalid message)) format

let encode value =
  let json = Logseq_db_worker.Config.to_yojson value |> Yojson.Safe.to_string in
  let size = header_size + String.length json in
  if size > maximum_payload_bytes
  then error "startup payload exceeds 1 MiB"
  else (
    let bytes = Bytes.create size in
    Bytes.blit_string magic 0 bytes 0 4;
    Bytes.set_int32_le bytes 4 (Int32.of_int (String.length json));
    Bytes.blit_string json 0 bytes header_size (String.length json);
    Ok bytes)
;;

let decode bytes =
  let length = Bytes.length bytes in
  if length < header_size
  then error "startup payload is truncated"
  else if length > maximum_payload_bytes
  then error "startup payload exceeds 1 MiB"
  else if not (String.equal (Bytes.sub_string bytes 0 4) magic)
  then error "invalid startup magic"
  else (
    let encoded_length = Bytes.get_int32_le bytes 4 in
    if Int32.compare encoded_length 0l < 0
    then error "startup configuration length is invalid"
    else if Int32.to_int encoded_length <> length - header_size
    then error "startup payload has trailing or missing bytes"
    else (
      let json = Bytes.sub_string bytes header_size (length - header_size) in
      try
        match Yojson.Safe.from_string json |> Logseq_db_worker.Config.of_yojson with
        | Ok config -> Ok config
        | Error message -> error "invalid startup configuration: %s" message
      with
      | Yojson.Json_error _ -> error "startup configuration must be valid UTF-8 JSON"))
;;

module Presentation = struct
  type ticket = int64
  type observation =
    { manager : Graph_service.snapshot option
    ; graph : Logseq_db_worker.graph_state
    ; graph_ready : bool
    ; feed_loaded : bool
    ; password_pending : bool
    ; graph_error : bool
    }
  type account_result = Local | No_local | User | No_user
  type screen = Waiting | Timeline | Interaction of startup_state | Account_failure
  type account = Discovering | Local_available | User_available | User_required
  type wait_kind = Cold_start | Operation
  type t =
    { screen : screen
    ; wait_kind : wait_kind
    ; serial : int64
    ; account_serial : int64
    ; indicator : bool
    ; foreground : bool
    ; account : account
    ; local_available : bool
    ; account_failed : bool
    ; observed : observation option
    }
  type input_event =
    | Observe of observation
    | Account of ticket * account_result
    | Account_error of ticket
    | Begin_operation
    | Retry
    | Signed_out
    | Foreground of bool
    | Elapsed of ticket * float

  type output_instruction = |
  type config = unit
  type init_error = |

  let foreground t = t.foreground
  let screen t = t.screen
  let loading_indicator t = t.foreground && t.screen = Waiting && t.indicator
  let loading_request t =
    if t.foreground && t.screen = Waiting && not t.indicator then Some t.serial else None
  let account_ticket t = t.account_serial
  let initial_attempt t = t.wait_kind = Cold_start
  let equal_presentation left right =
    left.screen = right.screen
    && (left.screen <> Waiting
        || (loading_indicator left = loading_indicator right
            && initial_attempt left = initial_attempt right
            && left.foreground = right.foreground))
  ;;

  let required phase = Interaction { phase; error = None }

  let classify t =
    if t.account = User_required then required Signed_out
    else
      let waiting = if t.account_failed && not t.local_available then Account_failure else Waiting in
      match t.observed with
      | Some { password_pending = true; _ } -> required Awaiting_e2ee_password
      | Some { manager = Some manager; graph; graph_ready; feed_loaded; graph_error; _ } ->
        if graph_ready && feed_loaded && not graph_error
           && (manager.startup.authenticated || manager.startup.local_access = Graph_service.Local_available)
           && graph.phase = Logseq_db_worker.Graph_open && graph_matches manager graph
        then Timeline
        else (
          let startup = derive ~snapshot:manager ~graph in
          match startup.phase with
          | Signed_out when manager.startup.local_access = Graph_service.Local_unavailable Graph_service.No_local_account ->
            Interaction startup
          | Awaiting_selection | Awaiting_e2ee_password | Failed -> Interaction startup
          | _ when graph_error -> required Failed
          | _ -> waiting)
      | Some { manager = None; _ } | None -> waiting
  ;;

  let business_wait t =
    { t with wait_kind = Operation; serial = Int64.succ t.serial; indicator = false }
  ;;
  let loading_delay t = match t.wait_kind with Cold_start -> 5. | Operation -> 0.5

  let project t =
    let business_work =
      match t.observed with
      | Some { manager = Some manager; _ } ->
        manager.startup.bootstrapping || Option.is_some manager.local_deletion
      | _ -> false
    in
    match classify t with
    | Waiting when t.screen <> Waiting || (initial_attempt t && business_work) ->
      business_wait { t with screen = Waiting }
    | screen when screen = t.screen -> t
    | screen -> { t with screen; indicator = false }
  ;;

  let observe t observation =
    let previous = Option.bind t.observed (fun o -> o.manager) in
    let changed_account =
      match previous, observation.manager with
      | Some previous, Some next ->
        previous.startup.account_generation <> 0
        && previous.startup.account_generation <> next.startup.account_generation
      | _ -> false
    in
    let account =
      match observation.manager with
      | Some { startup = { authenticated = false; restoring_local = false;
                           local_access = Local_pending; _ }; _ } when changed_account ->
        User_required
      | Some { startup = { authenticated = true; _ }; _ } when t.account <> User_required ->
        User_available
      | _ -> t.account
    in
    let t =
      match previous, observation.manager with
      | Some previous, Some next
        when t.screen = Waiting && Option.is_some previous.selected_graph
             && (previous.selected_graph <> next.selected_graph
                 || previous.startup.graph_generation <> next.startup.graph_generation) ->
        business_wait t
      | _ -> t
    in
    let account_serial = if changed_account then Int64.succ t.account_serial else t.account_serial in
    project { t with observed = Some observation; account; account_serial }
  ;;

  let resolve_account t result =
    let account, local_available =
      match result with
      | Local -> Local_available, true
      | No_local -> (if t.account = Local_available then Discovering else t.account), false
      | User -> User_available, t.local_available
      | No_user -> User_required, false
    in
    project { t with account; local_available; account_failed = false }
  ;;

  let reduce t = function
    | Observe observation -> observe t observation
    | Account (key, result) when key = t.account_serial -> resolve_account t result
    | Account_error key when key = t.account_serial -> project { t with account_failed = true }
    | Begin_operation -> business_wait t
    | Retry ->
      { t with
        screen = Waiting
      ; wait_kind = Operation
      ; serial = Int64.succ t.serial
      ; account_serial = Int64.succ t.account_serial
      ; indicator = false
      ; account = Discovering
      ; local_available = false
      ; account_failed = false
      ; observed = None
      }
    | Signed_out ->
      { t with
        screen = required Signed_out
      ; indicator = false
      ; account = User_required
      ; account_serial = Int64.succ t.account_serial
      ; local_available = false
      ; account_failed = false
      }
    | Foreground active when active <> t.foreground ->
      { t with
        foreground = active
      ; indicator = false
      ; serial = (if active && t.screen = Waiting then Int64.succ t.serial else t.serial)
      }
    | Elapsed (key, elapsed)
      when key = t.serial && t.foreground && t.screen = Waiting
           && elapsed >= loading_delay t && not t.indicator ->
      { t with indicator = true }
    | Account _ | Account_error _ | Foreground _ | Elapsed _ -> t
  ;;

  module Machine = struct
    type nonrec t = t
    type nonrec input_event = input_event
    type nonrec output_instruction = output_instruction
    type nonrec config = config
    type nonrec init_error = init_error
    type transition =
      { next : t
      ; effects : output_instruction list
      }

    let initial () =
      Ok
        { screen = Waiting
        ; wait_kind = Cold_start
        ; serial = 0L
        ; account_serial = 0L
        ; indicator = false
        ; foreground = true
        ; account = Discovering
        ; local_available = false
        ; account_failed = false
        ; observed = None
        }
    ;;

    let step t event =
      let next = reduce t event in
      { next = (if next = t then t else next); effects = [] }
    ;;

    let show_input_event = function
      | Observe o ->
        Printf.sprintf "Observe(manager=%b, graph_generation=%d, ready=%b, feed=%b, password_pending=%b, graph_error=%b)"
          (Option.is_some o.manager) o.graph.generation o.graph_ready o.feed_loaded
          o.password_pending o.graph_error
      | Account (ticket, result) ->
        let result =
          match result with Local -> "Local" | No_local -> "No_local" | User -> "User" | No_user -> "No_user"
        in
        Printf.sprintf "Account(%Ld, %s)" ticket result
      | Account_error ticket -> Printf.sprintf "Account_error(%Ld)" ticket
      | Begin_operation -> "Begin_operation"
      | Retry -> "Retry"
      | Signed_out -> "Signed_out"
      | Foreground active -> Printf.sprintf "Foreground(%b)" active
      | Elapsed (ticket, seconds) -> Printf.sprintf "Elapsed(%Ld, %.12g)" ticket seconds
    ;;

    let show t =
      let screen =
        match t.screen with
        | Waiting -> "Waiting"
        | Timeline -> "Timeline"
        | Account_failure -> "Account_failure"
        | Interaction { phase; _ } ->
          match phase with
          | Signed_out -> "Interaction(Signed_out)"
          | Loading_catalog -> "Interaction(Loading_catalog)"
          | Awaiting_selection -> "Interaction(Awaiting_selection)"
          | Restoring_local -> "Interaction(Restoring_local)"
          | Bootstrapping -> "Interaction(Bootstrapping)"
          | Deleting_local -> "Interaction(Deleting_local)"
          | Awaiting_e2ee_password -> "Interaction(Awaiting_e2ee_password)"
          | Ready -> "Interaction(Ready)"
          | Failed -> "Interaction(Failed)"
      in
      Printf.sprintf "%s(timer=%Ld, account=%Ld, foreground=%b, loading=%b, cold=%b)"
        screen t.serial t.account_serial t.foreground (loading_indicator t) (initial_attempt t)
    ;;
  end

  include (Machine : Stm_spec.S
    with type t := t
     and type input_event := input_event
     and type output_instruction := output_instruction
     and type transition = Machine.transition
     and type config := config
     and type init_error := init_error)

  module Test : Stm_spec.TEST
    with type t = t
     and type input_event = input_event
     and type output_instruction = output_instruction
     and type transition = transition
     and type config = config
     and type init_error = init_error = struct
    include Machine

    let issued ticket current = ticket = current || (0L <= ticket && ticket < current)

    let precond state = function
      | Account (ticket, _) | Account_error ticket -> issued ticket state.account_serial
      | Elapsed (ticket, _) -> issued ticket state.serial
      | Observe _ | Begin_operation | Retry | Signed_out | Foreground _ -> true
    ;;

    let signed_out = Interaction { phase = Signed_out; error = None }
    let awaiting_password = Interaction { phase = Awaiting_e2ee_password; error = None }
    let fresh_grace before after =
      after.serial <> before.serial && not after.indicator
    ;;

    let check_observation before observation after =
      let previous = Option.bind before.observed (fun o -> o.manager) in
      let account_changed, graph_changed =
        match previous, observation.manager with
        | Some old, Some current ->
          ( old.startup.account_generation <> 0
            && old.startup.account_generation <> current.startup.account_generation
          , Option.is_some old.selected_graph
            && (old.startup.graph_generation <> current.startup.graph_generation
                || old.selected_graph <> current.selected_graph) )
        | _ -> false, false
      in
      let needs_sign_in =
        before.account = User_required
        || (account_changed
            && Option.fold ~none:false ~some:(fun (m : Graph_service.snapshot) ->
              not m.startup.authenticated && not m.startup.restoring_local
              && m.startup.local_access = Graph_service.Local_pending) observation.manager)
      in
      let timeline_eligible =
        observation.graph_ready && observation.feed_loaded && not observation.graph_error
        && observation.graph.phase = Logseq_db_worker.Graph_open
        && Option.fold ~none:false ~some:(fun (m : Graph_service.snapshot) ->
          graph_matches m observation.graph
          && (m.startup.authenticated || m.startup.local_access = Graph_service.Local_available))
          observation.manager
      in
      let cold_replaced =
        initial_attempt before
        && Option.fold ~none:false ~some:(fun (m : Graph_service.snapshot) ->
          m.startup.bootstrapping || Option.is_some m.local_deletion) observation.manager
      in
      after.observed = Some observation
      && after.local_available = before.local_available
      && (after.account_serial <> before.account_serial) = account_changed
      && (if needs_sign_in then after.screen = signed_out
          else if observation.password_pending then after.screen = awaiting_password
          else (after.screen = Timeline) = timeline_eligible)
      && (if after.screen <> Waiting then true
          else if before.screen <> Waiting || graph_changed || cold_replaced
          then not (initial_attempt after) && fresh_grace before after
          else after.serial = before.serial && after.indicator = before.indicator)
    ;;

    let postcond before event { next; effects } =
      effects = []
      && (not next.indicator || (next.foreground && next.screen = Waiting))
      && (next.screen <> Account_failure || (next.account_failed && not next.local_available))
      && (match event with Foreground active -> next.foreground = active | _ -> next.foreground = before.foreground)
      && match event with
      | Observe observation -> check_observation before observation next
      | Account (ticket, _) | Account_error ticket when ticket <> before.account_serial ->
        next == before
      | Account (_, result) ->
        next.account_serial = before.account_serial && not next.account_failed
        && (match result with
            | Local -> next.local_available
            | No_local -> not next.local_available
            | User -> next.local_available = before.local_available
            | No_user -> not next.local_available && next.screen = signed_out)
      | Account_error _ ->
        next.account_serial = before.account_serial && next.account_failed
        && next.local_available = before.local_available
        && (Option.is_some before.observed || before.local_available
            || before.account = User_required || next.screen = Account_failure)
      | Begin_operation ->
        next.screen = before.screen && not (initial_attempt next) && fresh_grace before next
        && next.account_serial = before.account_serial
      | Retry ->
        next.screen = Waiting && not (initial_attempt next) && fresh_grace before next
        && next.account_serial <> before.account_serial && next.account = Discovering
        && not next.local_available && not next.account_failed && Option.is_none next.observed
      | Signed_out ->
        next.screen = signed_out && next.account_serial <> before.account_serial
        && not next.local_available && not next.account_failed
      | Foreground active ->
        if active = before.foreground then next == before
        else next.screen = before.screen && not (loading_indicator next)
             && next.account_serial = before.account_serial
             && initial_attempt next = initial_attempt before
             && (if active && before.screen = Waiting then fresh_grace before next
                 else next.serial = before.serial)
      | Elapsed (ticket, elapsed) ->
        if loading_request before = Some ticket && elapsed >= loading_delay before
        then loading_indicator next && next.screen = Waiting
             && next.account_serial = before.account_serial && next.serial = before.serial
        else next == before
    ;;

    let sample_graph =
      Logseq_db_types.Graph_types.Uuid.of_string "20000000-0000-4000-8000-000000000002"
      |> Result.get_ok
    ;;

    let observations state =
      let previous = Option.bind state.observed (fun o -> o.manager) in
      let account_generation, graph_generation =
        match previous with
        | Some m -> m.startup.account_generation, m.startup.graph_generation
        | None -> 1, 1
      in
      let startup : Graph_service.startup_facts =
        { authenticated = true
        ; local_access = Local_pending
        ; network_phase = Local_only
        ; catalog_loading = false
        ; awaiting_selection = false
        ; restoring_local = false
        ; bootstrapping = false
        ; awaiting_e2ee_password = false
        ; failure = None
        ; account_generation
        ; graph_generation
        ; presentation_generation = graph_generation
        }
      in
      let snapshot startup : Graph_service.snapshot =
        { sync_phase = Offline
        ; catalog = []
        ; selected_graph = Some sample_graph
        ; resident_graphs = []
        ; resident_scopes = []
        ; applied_server_t = None
        ; timeline_presentation_pending = false
        ; unlock = Unlock_inactive
        ; startup
        ; last_error = None
        ; last_error_attention = None
        ; local_deletion = None
        }
      in
      let closed =
        { manager = None
        ; graph = { generation = graph_generation; graph_id = Some sample_graph; phase = Graph_closed; error = None }
        ; graph_ready = false
        ; feed_loaded = false
        ; password_pending = false
        ; graph_error = false
        }
      in
      let progress facts = { closed with manager = Some (snapshot facts) } in
      let feed =
        { (progress startup) with
          graph = { closed.graph with phase = Graph_open }
        ; graph_ready = true
        ; feed_loaded = true
        }
      in
      [ closed
      ; progress { startup with restoring_local = true }
      ; progress { startup with bootstrapping = true }
      ; progress { startup with awaiting_selection = true }
      ; { (progress startup) with password_pending = true }
      ; { (progress startup) with graph_error = true }
      ; feed
      ; { feed with feed_loaded = false }
      ; { feed with manager = Some (snapshot { startup with graph_generation = graph_generation + 1 }) }
      ; progress { startup with authenticated = false; account_generation = account_generation + 1 }
      ]
    ;;

    let arb_input_event state =
      let account_events ticket =
        Account_error ticket :: List.map (fun result -> Account (ticket, result)) [ Local; No_local; User; No_user ]
      in
      let timer_events =
        match loading_request state with
        | None -> [ Elapsed (state.serial, loading_delay state) ]
        | Some ticket ->
          let delay = loading_delay state in
          [ Elapsed (ticket, delay -. 0.000000001); Elapsed (ticket, delay) ]
      in
      let previous_account =
        if state.account_serial > 0L then account_events (Int64.pred state.account_serial) else []
      in
      let previous_timer =
        if state.serial > 0L then [ Elapsed (Int64.pred state.serial, 5.) ] else []
      in
      QCheck.oneof_list ~print:show_input_event
        ([ Begin_operation; Retry; Signed_out; Foreground (not state.foreground) ]
         @ account_events state.account_serial @ previous_account
         @ timer_events @ previous_timer @ List.map (fun observation -> Observe observation) (observations state))
    ;;
  end
end
