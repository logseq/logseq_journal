(** One durable explicit import, owned by the worker and independent of download demand. *)
module Intent = Logseq_db_types.Asset_upload_intent

module Scope = Logseq_sync_pure_reducer.Core

type failure =
  | Network
  | Authentication
  | Missing_source
  | Size_rejected
  | Revoked_access
  | Invalid_content
  | Persistence_failed of string

type status =
  | Preparing
  | Waiting
  | Sending
  | Publishing
  | Cancelling
  | Uploaded
  | Cancelled
  | Failed_upload of failure

type ticket =
  { id : int
  ; scope : Scope.graph_scope
  ; operation : Logseq_db_types.Graph_types.Uuid.t
  }

type observation =
  | Absent
  | Local_present
  | Metadata_present
  | Publication_acknowledged
  | Entity_cancelled

type completion =
  | Persisted
  | Inspected of observation
  | Local_applied
  | Put_succeeded
  | Metadata_applied
  | Publication_acked
  | Failed of failure

type instruction =
  | Persist of ticket * Intent.t * int option
  | Inspect of ticket * Intent.t
  | Apply_local of ticket * Intent.t
  | Put of ticket * Intent.t
  | Apply_metadata of ticket * Intent.t
  | Await_publication of ticket * Intent.t
  | Release_staging of Intent.t
  | Cancel_operation of ticket

type event =
  | Start of Intent.t
  | Restore of Intent.t
  | Completed of ticket * completion
  | Cancel
  | Retry
  | Availability_changed of bool
  | Shutdown

type work =
  | Save of Intent.t * int option
  | Observe of Intent.t
  | Insert of Intent.t
  | Upload of Intent.t
  | Publish of Intent.t
  | Await of Intent.t

type t =
  { scope : Scope.graph_scope
  ; durable : Intent.t option
  ; pending : (ticket * work) option
  ; retry : work option
  ; last_failure : failure option
  ; serial : int
  ; cancel_requested : bool
  ; stopped : bool
  ; available : bool
  ; committed : bool
  }

type config =
  { scope : Scope.graph_scope
  ; available : bool
  }

type init_error = |
type input_event = event
type output_instruction = instruction

type transition =
  { next : t
  ; effects : output_instruction list
  }

let initial ({ scope; available } : config) : (t, init_error) result =
  Ok
    { scope
    ; durable = None
    ; pending = None
    ; retry = None
    ; last_failure = None
    ; serial = 0
    ; cancel_requested = false
    ; stopped = false
    ; available
    ; committed = false
    }
;;

let no_effects next = { next; effects = [] }
let checkpoint t = t.durable
let failure t = t.last_failure

let work_intent = function
  | Save (i, _) | Observe i | Insert i | Upload i | Publish i | Await i -> i
;;

let committed_phase (intent : Intent.t) =
  match intent.Intent.phase with
  | Local_committed | Uploading | Remote_stored | Metadata_pending | Complete -> true
  | Prepared | Cancelled -> false
;;

let issue (t : t) work =
  let committed = t.committed || committed_phase (work_intent work) in
  match work with
  | Upload _ when not t.available ->
    no_effects { t with pending = None; retry = Some work; last_failure = None; committed }
  | Save _ | Observe _ | Insert _ | Upload _ | Publish _ | Await _ ->
    let intent = work_intent work in
    let ticket =
      { id = t.serial + 1; scope = t.scope; operation = intent.operation_id }
    in
    let instruction =
      match work with
      | Save (intent, expected) -> Persist (ticket, intent, expected)
      | Observe intent -> Inspect (ticket, intent)
      | Insert intent -> Apply_local (ticket, intent)
      | Upload intent -> Put (ticket, intent)
      | Publish intent -> Apply_metadata (ticket, intent)
      | Await intent -> Await_publication (ticket, intent)
    in
    { next =
        { t with
          pending = Some (ticket, work)
        ; retry = None
        ; last_failure = None
        ; serial = ticket.id
        ; committed
        }
    ; effects = [ instruction ]
    }
;;

let save_phase t intent phase =
  match Intent.advance intent phase with
  | Error _ -> no_effects { t with last_failure = Some Invalid_content }
  | Ok next -> issue t (Save (next, Option.map (fun i -> i.Intent.revision) t.durable))
;;

let terminal intent = intent.Intent.phase = Complete || intent.phase = Cancelled

let release_staging next intent = { next; effects = [ Release_staging intent ] }

let after_save t intent =
  if t.cancel_requested && not (terminal intent)
  then save_phase t intent Cancelled
  else (
    match intent.Intent.phase with
    | Prepared -> issue t (Insert intent)
    | Local_committed -> save_phase t intent Uploading
    | Uploading -> issue t (Upload intent)
    | Remote_stored -> save_phase t intent Metadata_pending
    | Metadata_pending -> issue t (Publish intent)
    | Complete | Cancelled -> release_staging t intent)
;;

let belongs (t : t) intent =
  intent.Intent.origin = Uri.to_string t.scope.account.managed_sync_origin
  && intent.account = t.scope.account.user_id
  && Logseq_db_types.Graph_types.Uuid.equal intent.graph t.scope.graph_id
;;

let recover t intent observation =
  match observation, intent.Intent.phase with
  | _, (Complete | Cancelled) -> release_staging t intent
  | Entity_cancelled, _ -> save_phase t intent Cancelled
  | Absent, Prepared -> issue t (Insert intent)
  | Absent, _ -> save_phase t intent Cancelled
  | Local_present, Prepared -> save_phase t intent Local_committed
  | Local_present, _ -> after_save t intent
  | Metadata_present, Metadata_pending -> issue t (Await intent)
  | Publication_acknowledged, Metadata_pending -> save_phase t intent Complete
  | (Metadata_present | Publication_acknowledged), _ ->
    no_effects { t with last_failure = Some Invalid_content }
;;

let cancel t =
  let t = { t with cancel_requested = true } in
  match t.pending with
  | Some (_, Save _) -> no_effects t
  | pending ->
    let intent =
      match t.durable, t.retry with
      | Some intent, _ -> Some intent
      | None, Some work -> Some (work_intent work)
      | None, None -> None
    in
    let effects =
      match pending with
      | Some (ticket, _) -> [ Cancel_operation ticket ]
      | None -> []
    in
    let t = { t with pending = None; retry = None } in
    (match intent with
     | Some intent when not (terminal intent) ->
       let transition = save_phase t intent Cancelled in
       { transition with effects = effects @ transition.effects }
     | Some _ | None -> { next = t; effects })
;;

let complete t ticket completion =
  match t.pending with
  | Some (expected, work) when expected = ticket ->
    let ready = { t with pending = None } in
    (match completion, work with
     | Failed failure, _ ->
       no_effects { ready with retry = Some work; last_failure = Some failure }
     | Persisted, Save (intent, _) ->
       after_save { ready with durable = Some intent } intent
     | Inspected observation, Observe intent -> recover ready intent observation
     | Local_applied, Insert intent -> save_phase ready intent Local_committed
     | Put_succeeded, Upload intent -> save_phase ready intent Remote_stored
     | Metadata_applied, Publish intent -> issue ready (Await intent)
     | Publication_acked, Await intent -> save_phase ready intent Complete
     | _ -> no_effects t)
  | Some _ | None -> no_effects t
;;

let step t event =
  if t.stopped
  then no_effects t
  else (
    match event with
    | Start intent
      when t.durable = None
           && t.pending = None
           && t.retry = None
           && belongs t intent
           && intent.phase = Prepared
           && intent.revision = 0 -> issue t (Save (intent, None))
    | Restore intent
      when t.durable = None && t.pending = None && t.retry = None && belongs t intent ->
      let t =
        { t with
          durable = Some intent
        ; committed = t.committed || committed_phase intent
        }
      in
      if terminal intent then release_staging t intent else issue t (Observe intent)
    | Start _ | Restore _ -> no_effects t
    | Completed (ticket, completion) -> complete t ticket completion
    | Cancel -> cancel t
    | Retry ->
      (match t.retry, t.pending with
       | Some work, None -> if t.cancel_requested then cancel t else issue t work
       | None, _ | Some _, Some _ -> no_effects t)
    | Availability_changed available ->
      if t.available = available
      then no_effects t
      else (
        let t = { t with available } in
        match available, t.pending, t.retry, t.last_failure with
        | false, Some (ticket, (Upload _ as work)), _, _ ->
          { next = { t with pending = None; retry = Some work; last_failure = None }
          ; effects = [ Cancel_operation ticket ]
          }
        | true, None, Some (Upload _ as work), None -> issue t work
        | _ -> no_effects t)
    | Shutdown ->
      let instructions =
        match t.pending with
        | Some (ticket, _) -> [ Cancel_operation ticket ]
        | None -> []
      in
      { next = { t with pending = None; stopped = true }; effects = instructions })
;;

let ticket_current t ticket =
  (not t.stopped)
  &&
  match t.pending with
  | Some (expected, _) -> expected = ticket
  | None -> false
;;

let local_committed t = t.committed

let retry_pending t =
  (not t.stopped)
  && (not t.cancel_requested)
  && Option.is_some t.last_failure
  && Option.is_none t.pending
  && Option.is_some t.retry
;;

let status t =
  if t.stopped
  then None
  else (
    match t.last_failure with
    | Some failure -> Some (Failed_upload failure)
    | None ->
      let phase = Option.map (fun intent -> intent.Intent.phase) t.durable in
      if t.cancel_requested && not (Option.exists terminal t.durable)
      then Some Cancelling
      else (
        match t.pending, t.retry, phase with
        | _, _, Some Intent.Cancelled -> Some Cancelled
        | _, _, Some Intent.Complete -> Some Uploaded
        | Some (_, Upload _), _, _ -> Some Sending
        | Some (_, (Publish _ | Await _)), _, _ -> Some Publishing
        | ( Some (_, Save ({ phase = Remote_stored | Metadata_pending | Complete; _ }, _))
          , _
          , _ ) -> Some Publishing
        | Some (_, Save ({ phase = Cancelled; _ }, _)), _, _ -> Some Cancelling
        | Some _, _, _ -> Some Preparing
        | None, Some (Upload _), _ -> Some Waiting
        | None, Some _, _ -> Some Preparing
        | None, None, _ -> None))
;;

let show_phase = function
  | Intent.Prepared -> "prepared"
  | Local_committed -> "local committed"
  | Uploading -> "uploading"
  | Remote_stored -> "remote stored"
  | Metadata_pending -> "metadata pending"
  | Complete -> "complete"
  | Cancelled -> "cancelled"
;;

let show_failure = function
  | Network -> "network"
  | Authentication -> "authentication"
  | Missing_source -> "missing source"
  | Size_rejected -> "size rejected"
  | Revoked_access -> "revoked access"
  | Invalid_content -> "invalid content"
  | Persistence_failed _ -> "persistence failed"
;;

let show_observation = function
  | Absent -> "absent"
  | Local_present -> "local present"
  | Metadata_present -> "metadata present"
  | Publication_acknowledged -> "publication acknowledged"
  | Entity_cancelled -> "entity cancelled"
;;

let show_completion = function
  | Persisted -> "persisted"
  | Inspected observation -> "inspected " ^ show_observation observation
  | Local_applied -> "local applied"
  | Put_succeeded -> "PUT succeeded"
  | Metadata_applied -> "metadata applied"
  | Publication_acked -> "publication acknowledged"
  | Failed failure -> show_failure failure
;;

let show_input_event = function
  | Start _ -> "start"
  | Restore intent -> "restore " ^ show_phase intent.phase
  | Completed (ticket, completion) ->
    Printf.sprintf "ticket %d: %s" ticket.id (show_completion completion)
  | Cancel -> "cancel"
  | Retry -> "retry"
  | Availability_changed available -> Printf.sprintf "availability %b" available
  | Shutdown -> "shutdown"
;;

let show t =
  let checkpoint =
    match t.durable with
    | None -> "none"
    | Some intent -> Printf.sprintf "%s@%d" (show_phase intent.phase) intent.revision
  in
  let phase =
    if t.stopped
    then "stopped"
    else (
      match status t with
      | None -> "idle"
      | Some Preparing -> "preparing"
      | Some Waiting -> "waiting"
      | Some Sending -> "sending"
      | Some Publishing -> "publishing"
      | Some Cancelling -> "cancelling"
      | Some Uploaded -> "uploaded"
      | Some Cancelled -> "cancelled"
      | Some (Failed_upload failure) -> show_failure failure)
  in
  Printf.sprintf
    "%s (checkpoint %s, available %b, serial %d)"
    phase
    checkpoint
    t.available
    t.serial
;;

module Test :
  Stm_spec.TEST
    with type t = t
     and type input_event = event
     and type output_instruction = instruction
     and type transition = transition
     and type config = config
     and type init_error = init_error = struct
  type nonrec t = t
  type nonrec input_event = input_event
  type nonrec output_instruction = output_instruction

  type nonrec transition = transition =
    { next : t
    ; effects : output_instruction list
    }

  type nonrec config = config
  type nonrec init_error = init_error

  let initial = initial
  let step = step
  let show_input_event = show_input_event
  let show = show

  let precond (state : t) = function
    | Start intent ->
      belongs state intent && intent.phase = Prepared && intent.revision = 0
    | Restore intent -> belongs state intent
    | Completed (ticket, _) ->
      ticket.scope = state.scope && ticket.id > 0 && ticket.id <= state.serial
    | Cancel | Retry | Availability_changed _ | Shutdown -> true
  ;;

  let successes = function
    | Save _ -> [ Persisted ]
    | Observe _ ->
      List.map
        (fun observation -> Inspected observation)
        [ Absent; Local_present; Metadata_present; Publication_acknowledged; Entity_cancelled ]
    | Insert _ -> [ Local_applied ]
    | Upload _ -> [ Put_succeeded ]
    | Publish _ -> [ Metadata_applied ]
    | Await _ -> [ Publication_acked ]
  ;;

  let current_work state ticket completion =
    match state.pending with
    | Some (expected, work) when expected = ticket ->
      (match completion with
       | Failed _ -> Some work
       | _ -> if List.mem completion (successes work) then Some work else None)
    | Some _ | None -> None
  ;;

  let empty state = state.durable = None && state.pending = None && state.retry = None

  let effect_authority before { next; effects } =
    let pending_ticket = Option.map fst before.pending in
    let effects, cancels_current =
      match effects with
      | Cancel_operation ticket :: rest ->
        rest, (pending_ticket = Some ticket && not (ticket_current next ticket))
      | rest -> rest, true
    in
    let issue ticket work =
      let intent = work_intent work in
      ticket.id = before.serial + 1
      && next.serial = ticket.id
      && ticket.scope = next.scope
      && ticket.operation = intent.operation_id
      && belongs next intent
      && next.pending = Some (ticket, work)
      && (match work with
          | Save (candidate, expected) ->
            (match next.durable with
             | Some previous ->
               expected = Some previous.revision
               && Intent.advance previous candidate.phase = Ok candidate
             | None ->
               expected = None
               && ((candidate.phase = Prepared && candidate.revision = 0)
                   || (candidate.phase = Cancelled && candidate.revision = 1)))
          | Observe _ -> next.durable = Some intent && not (terminal intent)
          | Insert _ -> next.durable = Some intent && intent.phase = Prepared
          | Upload _ ->
            next.durable = Some intent
            && intent.phase = Uploading
            && next.available
            && not next.cancel_requested
          | Publish _ | Await _ ->
            next.durable = Some intent && intent.phase = Metadata_pending)
    in
    cancels_current
    && (match effects with
        | [ Persist (ticket, intent, expected) ] -> issue ticket (Save (intent, expected))
        | [ Inspect (ticket, intent) ] -> issue ticket (Observe intent)
        | [ Apply_local (ticket, intent) ] -> issue ticket (Insert intent)
        | [ Put (ticket, intent) ] -> issue ticket (Upload intent)
        | [ Apply_metadata (ticket, intent) ] -> issue ticket (Publish intent)
        | [ Await_publication (ticket, intent) ] -> issue ticket (Await intent)
        | [ Release_staging intent ] ->
          next.serial = before.serial && next.durable = Some intent && terminal intent
        | [] ->
          next.serial = before.serial
          && (next.pending = before.pending || next.pending = None)
        | _ -> false)
  ;;

  let postcond before event ({ next; effects } as transition) =
    let unchanged = next = before && effects = [] in
    let persists phase =
      match effects with
      | [ Persist (_, intent, _) ] -> intent.phase = phase
      | _ -> false
    in
    let durable =
      match event with
      | Restore intent when empty before && precond before event -> Some intent
      | Completed (ticket, Persisted) ->
        (match current_work before ticket Persisted with
         | Some (Save (intent, _)) -> Some intent
         | _ -> before.durable)
      | _ -> before.durable
    in
    if before.stopped
    then unchanged
    else
      next.scope = before.scope
      && next.durable = durable
      && next.stopped = (event = Shutdown)
      && effect_authority before transition
      && (match event with
          | Start _ ->
            if empty before && precond before event then persists Prepared else unchanged
          | Restore intent ->
            if empty before && precond before event
            then (
              if terminal intent
              then effects = [ Release_staging intent ]
              else match effects with [ Inspect (_, i) ] -> i = intent | _ -> false)
            else unchanged
          | Completed (ticket, completion) ->
            (match current_work before ticket completion with
             | None -> unchanged
             | Some work ->
               not (ticket_current next ticket)
               && (match completion, work with
                   | Failed failure, _ ->
                     effects = [] && status next = Some (Failed_upload failure)
                   | Local_applied, _ -> persists Local_committed
                   | Put_succeeded, _ -> persists Remote_stored
                   | Metadata_applied, _ ->
                     (match effects with [ Await_publication _ ] -> true | _ -> false)
                   | Publication_acked, _ -> persists Complete
                   | Persisted, Save (intent, _) when terminal intent ->
                     effects = [ Release_staging intent ]
                   | Persisted, _ when before.cancel_requested -> persists Cancelled
                   | Inspected _, _ | Persisted, _ -> true))
          | Cancel ->
            next.cancel_requested
            && (match before.pending with
                | Some (_, Save _) -> next.pending = before.pending && effects = []
                | Some (ticket, _) ->
                  (match effects with
                   | Cancel_operation retired :: _ -> retired = ticket
                   | _ -> false)
                | None -> true)
          | Retry -> true
          | Availability_changed available ->
            next.available = available
            && (match available, before.pending with
                | false, Some (ticket, Upload _) ->
                  effects = [ Cancel_operation ticket ] && next.pending = None
                | _ -> true)
          | Shutdown ->
            status next = None
            && next.pending = None
            && effects
               = Option.to_list
                   (Option.map (fun (ticket, _) -> Cancel_operation ticket) before.pending))
  ;;

  let sample_intent (scope : Scope.graph_scope) =
    let uuid n =
      Logseq_db_types.Graph_types.Uuid.of_string
        (Printf.sprintf "00000000-0000-4000-8000-%012d" n)
      |> Result.get_ok
    in
    let version =
      Logseq_db_types.Asset_descriptor.version ~checksum:(String.make 64 'a') ~file_type:"png"
      |> Result.get_ok
    in
    Intent.prepare
      ~operation_id:(uuid 1)
      ~origin:(Uri.to_string scope.account.managed_sync_origin)
      ~account:scope.account.user_id
      ~graph:scope.graph_id
      ~asset:(uuid 2)
      ~version
      ~title:"Generated upload"
      ~size:1L
      ~staged_file:"generated.png"
      ~replace_reference:None
      ~target:(uuid 3)
      ~local_mutation:(uuid 4)
      ~metadata_mutation:(uuid 5)
      ~journal_day:None
      ~journal_title:None
    |> Result.to_option
  ;;

  let initial_events (state : t) =
    match sample_intent state.scope with
    | None -> []
    | Some intent ->
      let restore (phase, revision) =
        Intent.restore intent ~phase ~revision
        |> Result.to_option
        |> Option.map (fun intent -> Restore intent)
      in
      Start intent
      :: Restore intent
      :: List.filter_map
           restore
           [ Local_committed, 1
           ; Uploading, 2
           ; Remote_stored, 3
           ; Metadata_pending, 4
           ; Complete, 5
           ; Cancelled, 1
           ]
  ;;

  let retired_events state =
    let id = if Option.is_some state.pending then state.serial - 1 else state.serial in
    let operation =
      match state.pending, state.retry, state.durable with
      | Some (ticket, _), _, _ -> Some ticket.operation
      | _, Some work, _ -> Some (work_intent work).operation_id
      | _, _, Some intent -> Some intent.operation_id
      | None, None, None -> None
    in
    if id <= 0
    then []
    else (
      match operation with
      | None -> []
      | Some operation ->
        [ Completed ({ id; scope = state.scope; operation }, Failed Network) ])
  ;;

  let arb_input_event (state : t) =
    let control =
      [ 2, Cancel; 3, Retry; 3, Availability_changed (not state.available); 1, Shutdown ]
    in
    let work =
      match state.pending with
      | Some (ticket, work) ->
        (3, Completed (ticket, Failed Network))
        :: List.map (fun completion -> 20, Completed (ticket, completion)) (successes work)
      | None when empty state && not state.stopped ->
        List.map (fun event -> (match event with Start _ -> 24 | _ -> 5), event)
          (initial_events state)
      | None -> []
    in
    let replays =
      List.map (fun event -> 4, event) (retired_events state)
      @ Option.to_list (Option.map (fun intent -> 2, Restore intent) state.durable)
    in
    QCheck.make ~print:show_input_event
      (QCheck.Gen.oneof_list_weighted (control @ work @ replays))
  ;;
end
