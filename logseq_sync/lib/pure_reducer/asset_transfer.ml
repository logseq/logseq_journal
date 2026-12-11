(** Per-version transfer policy. It never discovers graph assets. *)
module Asset = Logseq_db_types.Asset_descriptor

type priority =
  | Foreground
  | Background

type handle = string

type failure =
  | Network
  | Not_found
  | Checksum_mismatch
  | Authentication
  | Locked
  | Storage_full
  | Invalid_content of string

type availability =
  | Queued
  | Downloading
  | Ready of handle
  | Waiting_remote
  | Waiting_network
  | Waiting_unlock
  | Failed of
      { failure : failure
      ; attempts : int
      ; retry_scheduled : bool
      }

type lookup_source =
  | Local_checksum of string
  | Remote_version of Asset.version
  | Local_and_remote of
      { current_checksum : string
      ; remote_version : Asset.version
      }

type lookup_ticket =
  { id : int
  ; scope : Core.graph_scope
  ; asset : Logseq_db_types.Graph_types.Uuid.t
  ; source : lookup_source
  }

type fetch_ticket =
  { id : int
  ; scope : Core.graph_scope
  ; asset : Logseq_db_types.Graph_types.Uuid.t
  ; version : Asset.version
  }

type ticket =
  | Lookup of lookup_ticket
  | Download of fetch_ticket

type instruction =
  | Check_cache of lookup_ticket
  | Fetch of fetch_ticket
  | Cancel of ticket
  | Release_handle of handle
  | Retry_after of
      { id : int
      ; seconds : float
      }
  | Notify of
      { consumer : string
      ; asset : Logseq_db_types.Graph_types.Uuid.t
      ; descriptor : Asset.t
      ; availability : availability
      }
  | Backpressure of string
  | Capacity_available

type event =
  | Replace of
      { consumer : string
      ; priority : priority
      ; assets : Asset.t list
      }
  | Release of string
  | Descriptor_changed of Asset.t
  | Cache_checked of lookup_ticket * (handle option, failure) result
  | Downloaded of fetch_ticket * (handle, failure) result
  | Retry of Logseq_db_types.Graph_types.Uuid.t
  | Retry_elapsed of int
  | Network_changed of bool
  | Unlock_changed of bool
  | Shutdown

type input_event = event
type output_instruction = instruction

module U = Logseq_db_types.Graph_types.Uuid
module Assets = Map.Make (U)
module Consumers = Map.Make (String)

type limits =
  { active : int
  ; foreground_reserved : int
  ; pending : int
  ; retries : int
  }

type config =
  { active : int
  ; foreground_reserved : int
  ; pending : int
  ; retries : int
  ; scope : Core.graph_scope
  ; online : bool
  ; unlocked : bool
  }

type init_error = string

type phase =
  | Awaiting_capacity
  | Pending
  | Checking of lookup_ticket
  | Fetching of fetch_ticket
  | Cached of handle
  | Rejected of failure * int option

type entry =
  { descriptor : Asset.t
  ; consumers : priority Consumers.t
  ; phase : phase
  ; checked : bool
  ; attempts : int
  }

type t =
  { limits : limits
  ; scope : Core.graph_scope
  ; online : bool
  ; unlocked : bool
  ; entries : entry Assets.t
  ; serial : int
  ; stopped : bool
  ; pressured : bool
  }

type transition =
  { next : t
  ; effects : output_instruction list
  }

let initial { active; foreground_reserved; pending; retries; scope; online; unlocked } =
  if
    active < 1
    || foreground_reserved < 0
    || foreground_reserved >= active
    || pending < active
    || retries < 0
    || retries > 10
  then Error "Invalid asset transfer limits"
  else
    Ok
      { limits = { active; foreground_reserved; pending; retries }
      ; scope
      ; online
      ; unlocked
      ; entries = Assets.empty
      ; serial = 0
      ; stopped = false
      ; pressured = false
      }
;;

let lookup_source (asset : Asset.t) =
  match asset.source, asset.current_checksum with
  | Managed None, Some checksum -> Some (Local_checksum checksum)
  | Managed (Some version), None -> Some (Remote_version version)
  | Managed (Some remote_version), Some current_checksum ->
    Some (Local_and_remote { current_checksum; remote_version })
  | Managed None, None | External _, _ -> None
;;

let remote_version (asset : Asset.t) =
  match asset.source with
  | Managed version -> version
  | External _ -> None
;;

let status t entry =
  match entry.phase with
  | Cached handle -> Ready handle
  | Fetching _ -> Downloading
  | Awaiting_capacity | Checking _ -> Queued
  | Rejected (Locked, _) -> Waiting_unlock
  | Rejected (failure, retry) ->
    Failed { failure; attempts = entry.attempts; retry_scheduled = Option.is_some retry }
  | Pending ->
    if (not entry.checked) && Option.is_some (lookup_source entry.descriptor)
    then Queued
    else (
      match entry.descriptor.source with
      | Managed None -> Waiting_remote
      | External _ -> Waiting_remote
      | Managed (Some _) ->
        if not entry.checked
        then Queued
        else if not t.online
        then Waiting_network
        else if not t.unlocked
        then Waiting_unlock
        else Queued)
;;

let availability t ~consumer =
  Assets.fold
    (fun uuid entry acc ->
       if Consumers.mem consumer entry.consumers
       then (uuid, status t entry) :: acc
       else acc)
    t.entries
    []
  |> List.rev
;;

let pending = function
  | Cached _ | Awaiting_capacity -> false
  | Pending | Checking _ | Fetching _ | Rejected _ -> true
;;

let pending_count t =
  Assets.fold
    (fun _ entry n -> if pending entry.phase then n + 1 else n)
    t.entries
    0
;;

let cleanup entry =
  match entry.phase with
  | Checking ticket -> [ Cancel (Lookup ticket) ]
  | Fetching ticket -> [ Cancel (Download ticket) ]
  | Cached handle -> [ Release_handle handle ]
  | Awaiting_capacity | Pending | Rejected _ -> []
;;

let foreground entry =
  Consumers.exists (fun _ priority -> priority = Foreground) entry.consumers
;;

let background_pending t =
  Assets.fold
    (fun _ entry n ->
       if pending entry.phase && not (foreground entry) then n + 1 else n)
    t.entries
    0
;;

let pending_slot (limits : limits) count background ~foreground =
  count < limits.pending
  && (foreground || background < limits.pending - limits.foreground_reserved)
;;

let foreground_first (_, a) (_, b) = Bool.compare (foreground b) (foreground a)

let admit_waiting t =
  let waiting =
    Assets.fold
      (fun uuid entry waiting ->
         match entry.phase with
         | Awaiting_capacity -> (uuid, entry) :: waiting
         | _ -> waiting)
      t.entries
      []
  in
  match waiting with
  | [] -> t
  | _ ->
    let entries, _, _ =
      List.fold_left
        (fun (entries, count, background) (uuid, entry) ->
           let fg = foreground entry in
           if pending_slot t.limits count background ~foreground:fg then
             ( Assets.add uuid { entry with phase = Pending } entries
             , count + 1
             , (background + if fg then 0 else 1) )
           else entries, count, background)
        (t.entries, pending_count t, background_pending t)
        (List.stable_sort foreground_first (List.rev waiting))
    in
    { t with entries }
;;

let active entry =
  match entry.phase with
  | Checking _ | Fetching _ -> true
  | _ -> false
;;

let fresh_lookup t asset source =
  let id = t.serial + 1 in
  { t with serial = id }, ({ id; scope = t.scope; asset; source } : lookup_ticket)
;;

let fresh_fetch t asset version =
  let id = t.serial + 1 in
  { t with serial = id }, ({ id; scope = t.scope; asset; version } : fetch_ticket)
;;

let pump t =
  let count, background =
    Assets.fold
      (fun _ e (n, b) ->
         if active e then n + 1, b + if foreground e then 0 else 1 else n, b)
      t.entries
      (0, 0)
  in
  let candidates =
    Assets.bindings t.entries
    |> List.filter (fun (_, e) ->
      e.phase = Pending
      &&
      if e.checked
      then Option.is_some (remote_version e.descriptor) && t.online && t.unlocked
      else Option.is_some (lookup_source e.descriptor))
    |> List.stable_sort foreground_first
  in
  let t, _, _, effects =
    List.fold_left
      (fun (t, count, background, effects) (uuid, entry) ->
         let fg = foreground entry in
         if
           count >= t.limits.active
           || ((not fg) && background >= t.limits.active - t.limits.foreground_reserved)
         then t, count, background, effects
         else (
           let work =
             if entry.checked
             then
               Option.map
                 (fun version ->
                    let version = Asset.with_download_size_hint version entry.descriptor.size in
                    let t, ticket = fresh_fetch t uuid version in
                    t, Fetching ticket, Fetch ticket)
                 (remote_version entry.descriptor)
             else
               Option.map
                 (fun source ->
                    let t, ticket = fresh_lookup t uuid source in
                    t, Checking ticket, Check_cache ticket)
                 (lookup_source entry.descriptor)
           in
           match work with
           | None -> t, count, background, effects
           | Some (t, phase, instruction) ->
             ( { t with entries = Assets.add uuid { entry with phase } t.entries }
             , count + 1
             , (background + if fg then 0 else 1)
             , instruction :: effects )))
      (t, count, background, [])
      candidates
  in
  t, List.rev effects
;;

let same_version a b =
  match a.Asset.source, b.Asset.source with
  | Managed a_source, Managed b_source ->
    a_source = b_source && a.current_checksum = b.current_checksum
  | External a, External b -> a = b
  | _ -> false
;;

let update_descriptor ?(respect_capacity = false) t descriptor =
  match Assets.find_opt descriptor.Asset.uuid t.entries with
  | None -> t, []
  | Some entry when same_version entry.descriptor descriptor ->
    ( { t with entries = Assets.add descriptor.uuid { entry with descriptor } t.entries }
    , [] )
  | Some entry ->
    let effects = cleanup entry in
    (match descriptor.source with
     | External _ -> { t with entries = Assets.remove descriptor.uuid t.entries }, effects
     | Managed _ ->
       (* A cached entry has no pending slot. Keep its existing demand and the
          latest descriptor while waiting to admit work for the new version. *)
       let phase =
         if
           respect_capacity && not (pending entry.phase)
           && not
                (pending_slot
                   t.limits (pending_count t) (background_pending t)
                   ~foreground:(foreground entry))
         then Awaiting_capacity
         else Pending
       in
       let pressure =
         if phase = Awaiting_capacity && entry.phase <> Awaiting_capacity then
           Consumers.fold (fun consumer _ notices -> Backpressure consumer :: notices)
             entry.consumers []
         else []
       in
       let entry = { entry with descriptor; phase; checked = false; attempts = 0 } in
       ( { t with entries = Assets.add descriptor.uuid entry t.entries
                  ; pressured = t.pressured || pressure <> [] }
       , effects @ pressure ))
;;

let release t consumer =
  let entries, effects =
    Assets.fold
      (fun uuid entry (entries, effects) ->
         let consumers = Consumers.remove consumer entry.consumers in
         if Consumers.is_empty consumers
         then entries, cleanup entry @ effects
         else Assets.add uuid { entry with consumers } entries, effects)
      t.entries
      (Assets.empty, [])
  in
  { t with entries }, effects
;;

let replace t consumer priority descriptors =
  let candidate, effects = release t consumer in
  (* Reuse existing versions before cleanup so replacing an unchanged demand does
     not cancel an active operation or release a renderer's retained handle. *)
  let candidate, effects =
    List.fold_left
      (fun (candidate, effects) descriptor ->
         match descriptor.Asset.source with
         | External _ -> candidate, effects
         | Managed _ ->
           let entry =
             match Assets.find_opt descriptor.uuid candidate.entries with
             | Some entry -> entry
             | None ->
               (match Assets.find_opt descriptor.uuid t.entries with
                | Some entry -> { entry with consumers = Consumers.empty }
                | None ->
                  { descriptor
                  ; consumers = Consumers.empty
                  ; phase = Pending
                  ; checked = false
                  ; attempts = 0
                  })
           in
           let old_cleanup = cleanup entry in
           let effects =
             List.filter
               (fun instruction -> not (List.mem instruction old_cleanup))
               effects
           in
           let entry =
             { entry with consumers = Consumers.add consumer priority entry.consumers }
           in
           let candidate =
             { candidate with
               entries = Assets.add descriptor.uuid entry candidate.entries
             }
           in
           let candidate, updated = update_descriptor candidate descriptor in
           candidate, effects @ updated)
      (candidate, effects)
      descriptors
  in
  if
    pending_count candidate > t.limits.pending
    || background_pending candidate > t.limits.pending - t.limits.foreground_reserved
  then { t with pressured = true }, [ Backpressure consumer ]
  else candidate, effects
;;

let ticket_asset = function
  | Lookup t -> t.asset
  | Download t -> t.asset
;;

let ticket_scope = function
  | Lookup t -> t.scope
  | Download t -> t.scope
;;

let valid_ticket t ticket expected = ticket_scope ticket = t.scope && ticket = expected

let stale_handle t handle =
  if Assets.exists (fun _ entry -> entry.phase = Cached handle) t.entries
  then []
  else [ Release_handle handle ]
;;

let fail t entry failure =
  let attempts = entry.attempts + 1 in
  let retryable =
    match failure with
    | Network | Not_found | Checksum_mismatch | Authentication -> true
    | Locked | Storage_full | Invalid_content _ -> false
  in
  if retryable && attempts <= t.limits.retries
  then (
    let id = t.serial + 1 in
    ( { t with serial = id }
    , { entry with attempts; phase = Rejected (failure, Some id) }
    , [ Retry_after { id; seconds = min 60. (2. ** float_of_int (attempts - 1)) } ] ))
  else t, { entry with attempts; phase = Rejected (failure, None) }, []
;;

let completed t ticket result =
  let asset = ticket_asset ticket in
  let matching =
    match Assets.find_opt asset t.entries with
    | Some ({ phase = Checking expected; _ } as entry)
      when valid_ticket t ticket (Lookup expected) -> Some entry
    | Some ({ phase = Fetching expected; _ } as entry)
      when valid_ticket t ticket (Download expected) -> Some entry
    | _ -> None
  in
  match matching with
  | None ->
    ( t
    , (match result with
       | Ok (Some handle) -> stale_handle t handle
       | Ok None | Error _ -> []) )
  | Some entry ->
    let t, entry, effects =
      match result with
      | Ok (Some handle) -> t, { entry with phase = Cached handle; attempts = 0 }, []
      | Ok None -> t, { entry with phase = Pending; checked = true }, []
      | Error failure -> fail t entry failure
    in
    { t with entries = Assets.add asset entry t.entries }, effects
;;

let resume_entry entry =
  match entry.phase with
  | Rejected _ -> { entry with phase = Pending }
  | Awaiting_capacity | Pending | Checking _ | Fetching _ | Cached _ -> entry
;;

let raw_step t = function
  | Replace { consumer; priority; assets } ->
    if t.stopped then t, [] else replace t consumer priority assets
  | Release consumer -> release t consumer
  | Descriptor_changed descriptor -> update_descriptor ~respect_capacity:true t descriptor
  | Cache_checked (ticket, result) -> completed t (Lookup ticket) result
  | Downloaded (ticket, result) ->
    completed t (Download ticket) (Result.map Option.some result)
  | Retry uuid ->
    (match Assets.find_opt uuid t.entries with
     | Some ({ phase = Rejected _; _ } as entry) ->
       ( { t with
           entries =
             Assets.add
               uuid
               { entry with phase = Pending; checked = false; attempts = 0 }
               t.entries
         }
       , [] )
     | None | Some _ -> t, [])
  | Retry_elapsed id ->
    ( { t with
        entries =
          Assets.map
            (fun entry ->
               match entry.phase with
               | Rejected (_, Some current) when current = id -> resume_entry entry
               | _ -> entry)
            t.entries
      }
    , [] )
  | Network_changed online ->
    let entries, effects =
      Assets.fold
        (fun uuid entry (entries, effects) ->
           let entry, effects =
             match entry.phase with
             | Fetching ticket when not online ->
               { entry with phase = Pending }, Cancel (Download ticket) :: effects
             | _ -> entry, effects
           in
           Assets.add uuid entry entries, effects)
        t.entries
        (Assets.empty, [])
    in
    { t with online; entries }, effects
  | Unlock_changed unlocked ->
    let entries, effects =
      Assets.fold
        (fun uuid entry (entries, effects) ->
           let entry, effects =
             match entry.phase with
             | Fetching ticket when not unlocked ->
               { entry with phase = Pending }, Cancel (Download ticket) :: effects
             | Rejected (Locked, _) when unlocked -> resume_entry entry, effects
             | _ -> entry, effects
           in
           Assets.add uuid entry entries, effects)
        t.entries
        (Assets.empty, [])
    in
    { t with unlocked; entries }, effects
  | Shutdown ->
    ( { t with stopped = true; entries = Assets.empty }
    , Assets.fold (fun _ entry effects -> cleanup entry @ effects) t.entries [] )
;;

let notifications before after =
  Assets.fold
    (fun uuid entry effects ->
       Consumers.fold
         (fun consumer _ effects ->
            let availability = status after entry in
            let unchanged =
              match Assets.find_opt uuid before.entries with
              | Some old ->
                Consumers.mem consumer old.consumers && same_version old.descriptor entry.descriptor
                && status before old = availability
              | None -> false
            in
            if unchanged
            then effects
            else Notify { consumer; asset = uuid; descriptor=entry.descriptor; availability } :: effects)
         entry.consumers
         effects)
    after.entries
    []
  |> List.rev
;;

let step t event =
  let next, effects = raw_step t event in
  let next, scheduled = if next.stopped then next, [] else pump (admit_waiting next) in
  let next, capacity =
    if
      t.pressured
      && (pending_count next < pending_count t
          || background_pending next < background_pending t)
    then { next with pressured = false }, [ Capacity_available ]
    else next, []
  in
  { next; effects = effects @ scheduled @ notifications t next @ capacity }
;;

let ticket_current t ticket =
  (not t.stopped) && ticket_scope ticket = t.scope
  && match Assets.find_opt (ticket_asset ticket) t.entries with
     | Some { phase = Checking expected; _ } -> ticket = Lookup expected
     | Some { phase = Fetching expected; _ } -> ticket = Download expected
     | _ -> false
;;

let show t =
  Printf.sprintf
    "asset transfer(entries=%d, pending=%d, online=%b, unlocked=%b, stopped=%b)"
    (Assets.cardinal t.entries)
    (pending_count t)
    t.online
    t.unlocked
    t.stopped
;;

let show_input_event = function
  | Replace { priority; assets; _ } ->
    Printf.sprintf
      "Replace(%s, %d assets)"
      (match priority with Foreground -> "foreground" | Background -> "background")
      (List.length assets)
  | Release _ -> "Release"
  | Descriptor_changed _ -> "Descriptor_changed"
  | Cache_checked (_, Ok (Some _)) -> "Cache_checked(hit)"
  | Cache_checked (_, Ok None) -> "Cache_checked(miss)"
  | Cache_checked (_, Error _) -> "Cache_checked(error)"
  | Downloaded (_, Ok _) -> "Downloaded(ok)"
  | Downloaded (_, Error _) -> "Downloaded(error)"
  | Retry _ -> "Retry"
  | Retry_elapsed _ -> "Retry_elapsed"
  | Network_changed online -> Printf.sprintf "Network_changed(%b)" online
  | Unlock_changed unlocked -> Printf.sprintf "Unlock_changed(%b)" unlocked
  | Shutdown -> "Shutdown"
;;

module Test :
  Stm_spec.TEST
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

  let initial = initial
  let step = step
  let show = show
  let show_input_event = show_input_event

  let precond _ = function
    | Retry_elapsed id -> id > 0
    | _ -> true
  ;;

  let work = function
    | Checking ticket -> Some (Lookup ticket, Check_cache ticket)
    | Fetching ticket -> Some (Download ticket, Fetch ticket)
    | Awaiting_capacity | Pending | Cached _ | Rejected _ -> None
  ;;

  let completed_ticket = function
    | Cache_checked (ticket, _) -> Some (Lookup ticket)
    | Downloaded (ticket, _) -> Some (Download ticket)
    | _ -> None
  ;;

  let check_work before event { next; effects } =
    (* Every current operation has an owner. Work may disappear only after
       completion or an explicit cancellation, and every new ticket is emitted. *)
    Assets.for_all
      (fun _ entry ->
         match work entry.phase with
         | None -> true
         | Some (ticket, _) ->
           ticket_current next ticket
           || completed_ticket event = Some ticket
           || List.mem (Cancel ticket) effects)
      before.entries
    && Assets.for_all
         (fun _ entry ->
            not (Consumers.is_empty entry.consumers)
            && match work entry.phase with
               | None -> true
               | Some (ticket, start) ->
                 ticket_current before ticket || List.mem start effects)
         next.entries
    && List.for_all
         (function
           | Check_cache ticket ->
             not (ticket_current before (Lookup ticket)) && ticket_current next (Lookup ticket)
           | Fetch ticket ->
             not (ticket_current before (Download ticket))
             && ticket_current next (Download ticket)
           | Cancel ticket -> ticket_current before ticket && not (ticket_current next ticket)
           | _ -> true)
         effects
  ;;

  let completion_postcond before ticket result { next; effects } =
    if not (ticket_current before ticket)
    then (
      let cleanup =
        match result with
        | Ok (Some handle)
          when not (Assets.exists (fun _ entry -> entry.phase = Cached handle) before.entries)
          -> [ Release_handle handle ]
        | _ -> []
      in
      next = before && effects = cleanup)
    else (
      let uuid = ticket_asset ticket in
      match Assets.find_opt uuid before.entries, Assets.find_opt uuid next.entries with
      | Some old, Some entry ->
        not (ticket_current next ticket)
        && entry.consumers = old.consumers
        && entry.descriptor = old.descriptor
        && (match result, entry.phase with
            | Ok (Some received), Cached handle ->
              received = handle && entry.attempts = 0
              && not (List.mem (Release_handle handle) effects)
            | Ok None, (Pending | Fetching _) -> entry.checked
            | Error failure, Rejected (reported, retry) ->
              let retryable =
                match failure with
                | Network | Not_found | Checksum_mismatch | Authentication -> true
                | Locked | Storage_full | Invalid_content _ -> false
              in
              reported = failure
              && entry.attempts = old.attempts + 1
              && Option.is_some retry = (retryable && entry.attempts <= next.limits.retries)
              && (match retry with
                  | None -> true
                  | Some id ->
                    List.exists
                      (function
                        | Retry_after timer -> timer.id = id && timer.seconds > 0.
                        | _ -> false)
                      effects)
            | _ -> false)
      | _ -> false)
  ;;

  let postcond before event ({ next; effects } as transition) =
    let phase_order = function
      | Cancel _ | Release_handle _ | Retry_after _ | Backpressure _ -> 0
      | Check_cache _ | Fetch _ -> 1
      | Notify _ -> 2
      | Capacity_available -> 3
    in
    let order = List.map phase_order effects in
    next.scope = before.scope
    && next.limits = before.limits
    && (not before.stopped || next.stopped)
    && (not next.stopped || Assets.is_empty next.entries)
    && Assets.cardinal (Assets.filter (fun _ -> active) next.entries) <= next.limits.active
    && pending_count next <= next.limits.pending
    && Assets.for_all
         (fun _ entry ->
            match entry.phase with
            | Fetching _ -> entry.checked && next.online && next.unlocked
            | _ -> true)
         next.entries
    && List.sort Int.compare order = order
    && check_work before event transition
    && (match event with
        | Cache_checked (ticket, result) ->
          completion_postcond before (Lookup ticket) result transition
        | Downloaded (ticket, result) ->
          completion_postcond before (Download ticket) (Result.map Option.some result) transition
        | Release consumer -> availability next ~consumer = []
        | Network_changed online -> next.online = online
        | Unlock_changed unlocked -> next.unlocked = unlocked
        | Shutdown ->
          next.stopped
          && Assets.for_all
               (fun _ entry ->
                  match entry.phase with
                  | Cached handle -> List.mem (Release_handle handle) effects
                  | _ -> true)
               before.entries
        | Replace { consumer; _ } when List.mem (Backpressure consumer) effects ->
          next.entries = before.entries && next.pressured
        | _ -> true)
  ;;

  let descriptor uuid variant =
    let checksum = String.make 64 (if variant mod 2 = 0 then 'a' else 'b') in
    let source, current_checksum =
      match variant with
      | 0 -> Asset.Managed None, None
      | 1 -> Asset.Managed None, Some checksum
      | 4 -> Asset.External "https://example.invalid/asset", None
      | _ ->
        let version = Asset.version ~checksum ~file_type:"png" |> Result.get_ok in
        Asset.Managed (Some version), (if variant = 3 then Some checksum else None)
    in
    Asset.create ~uuid ~source ~current_checksum ~size:None ~dimensions:None |> Result.get_ok
  ;;

  let arb_input_event state =
    let open QCheck.Gen in
    let controls =
      [ return (Network_changed (not state.online)); return (Unlock_changed (not state.unlocked)) ]
    in
    let consumer = oneof_list [ "feed"; "detail"; "preview" ] in
    let generated_descriptor =
      let uuid n =
        U.of_string (Printf.sprintf "00000000-0000-4000-8000-%012d" n) |> Result.get_ok
      in
      map2 descriptor (map uuid (int_range 2 6)) (int_range 0 4)
    in
    let demand =
      map3
        (fun consumer priority assets -> Replace { consumer; priority; assets })
        consumer
        (oneof_list [ Foreground; Background ])
        (list_size (int_range 1 3) generated_descriptor)
    in
    let followups =
      Assets.fold
        (fun uuid entry choices ->
           match entry.phase with
           | Checking ticket ->
             let handle = Printf.sprintf "cache-%d" ticket.id in
             map (fun result -> Cache_checked (ticket, result))
               (oneof_list [ Ok None; Ok None; Ok (Some handle); Error Not_found; Error Locked ])
             :: choices
           | Fetching ticket ->
             let handle = Printf.sprintf "download-%d" ticket.id in
             map (fun result -> Downloaded (ticket, result))
               (oneof_list [ Ok handle; Error Network; Error Not_found; Error Storage_full ])
             :: choices
           | Rejected (_, Some id) ->
             return (Retry_elapsed id) :: return (Retry uuid) :: choices
           | Rejected (_, None) -> return (Retry uuid) :: choices
           | Awaiting_capacity | Pending | Cached _ -> choices)
        state.entries
        []
    in
    let generator =
      if state.stopped
      then oneof (return Shutdown :: controls)
      else
        let end_session = if state.serial >= 8 then [ return Shutdown ] else [] in
        oneof_weighted
          ([ 5, demand
           ; 1, map (fun consumer -> Release consumer) consumer
           ; 2, map (fun descriptor -> Descriptor_changed descriptor) generated_descriptor
           ]
           @ List.map (fun control -> 1, control) (controls @ end_session)
           @ List.map (fun followup -> 4, followup) followups)
    in
    QCheck.make ~print:show_input_event generator
  ;;
end
