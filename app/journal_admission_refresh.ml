module Machine = struct
  type observation =
    | Unavailable
    | Loading
    | Available of Worker_pure_data.admission_inspection

  type result =
    | Inspected of Worker_pure_data.admission_inspection
    | Inspection_unavailable

  type graph_status =
    { graph_generation : int
    ; graph_open : bool
    }

  type input_event =
    | Opened of graph_status
    | Refresh_requested of graph_status
    | Inspection_completed of Journal_graph_request.admission_request * result
    | Closed

  type output_instruction = Inspect_admission of Journal_graph_request.admission_request

  type phase =
    | Hidden
    | Waiting_for_graph
    | Idle of
        { graph_generation : int
        ; observation : observation
        }
    | Inspecting of
        { ticket : Journal_graph_request.admission_request
        ; observation : observation
        ; refresh_queued : bool
        }

  type t =
    { phase : phase
    ; next_request_generation : int64
    }

  type config = unit
  type init_error = |

  type transition =
    { next : t
    ; effects : output_instruction list
    }

  let initial () = Ok { phase = Hidden; next_request_generation = 1L }
  let stay next = { next; effects = [] }

  let start_inspection state graph_generation observation =
    let ticket : Journal_graph_request.admission_request =
      { graph_generation; request_generation = state.next_request_generation }
    in
    { next =
        { phase = Inspecting { ticket; observation; refresh_queued = false }
        ; next_request_generation = Int64.succ ticket.request_generation
        }
    ; effects = [ Inspect_admission ticket ]
    }
  ;;

  let step state = function
    | Closed -> stay { state with phase = Hidden }
    | Opened { graph_open = true; graph_generation } ->
      start_inspection state graph_generation Loading
    | Opened { graph_open = false; _ } -> stay { state with phase = Waiting_for_graph }
    | Refresh_requested { graph_open; graph_generation } ->
      (match state.phase with
       | Hidden -> stay state
       | _ when not graph_open -> stay { state with phase = Waiting_for_graph }
       | Inspecting inspection when inspection.ticket.graph_generation = graph_generation
         ->
         stay { state with phase = Inspecting { inspection with refresh_queued = true } }
       | Idle { graph_generation = current; observation = Available _ as observation }
         when current = graph_generation ->
         start_inspection state graph_generation observation
       | Waiting_for_graph | Idle _ | Inspecting _ ->
         start_inspection state graph_generation Loading)
    | Inspection_completed (completed, result) ->
      (match state.phase with
       | Inspecting { ticket; refresh_queued; _ } when ticket = completed ->
         let graph_generation = ticket.graph_generation in
         let observation =
           match result with
           | Inspected inspection -> Available inspection
           | Inspection_unavailable -> Unavailable
         in
         if refresh_queued
         then start_inspection state graph_generation observation
         else stay { state with phase = Idle { graph_generation; observation } }
       | Hidden | Waiting_for_graph | Idle _ | Inspecting _ -> stay state)
  ;;

  let observation state =
    match state.phase with
    | Hidden | Waiting_for_graph -> Unavailable
    | Idle { observation; _ } | Inspecting { observation; _ } -> observation
  ;;

  let show_graph { graph_generation; graph_open } =
    Printf.sprintf "graph=%d open=%b" graph_generation graph_open
  ;;

  let show_ticket (ticket : Journal_graph_request.admission_request) =
    Printf.sprintf
      "graph=%d request=%Ld"
      ticket.graph_generation
      ticket.request_generation
  ;;

  let show_input_event = function
    | Opened graph -> "Opened " ^ show_graph graph
    | Refresh_requested graph -> "Refresh_requested " ^ show_graph graph
    | Inspection_completed (ticket, result) ->
      let outcome =
        match result with
        | Inspected _ -> "available"
        | Inspection_unavailable -> "unavailable"
      in
      Printf.sprintf "Inspection_completed %s %s" (show_ticket ticket) outcome
    | Closed -> "Closed"
  ;;

  let show state =
    let phase =
      match state.phase with
      | Hidden -> "Hidden"
      | Waiting_for_graph -> "Waiting_for_graph"
      | Idle { graph_generation; _ } -> Printf.sprintf "Idle graph=%d" graph_generation
      | Inspecting { ticket; refresh_queued; _ } ->
        Printf.sprintf "Inspecting %s queued=%b" (show_ticket ticket) refresh_queued
    in
    let observation =
      match observation state with
      | Unavailable -> "unavailable"
      | Loading -> "loading"
      | Available _ -> "available"
    in
    Printf.sprintf
      "%s observation=%s next_request=%Ld"
      phase
      observation
      state.next_request_generation
  ;;
end

include Machine

module Test = struct
  include Machine

  let precond state = function
    | Inspection_completed (ticket, _) ->
      ticket.request_generation >= 1L
      && ticket.request_generation < state.next_request_generation
    | Opened _ | Refresh_requested _ | Closed -> true
  ;;

  let postcond state event { next; effects } =
    let quiet =
      effects = [] && next.next_request_generation = state.next_request_generation
    in
    let started graph_generation expected_observation =
      match next.phase, effects with
      | Inspecting { ticket; refresh_queued = false; _ }, [ Inspect_admission sent ] ->
        sent = ticket
        && ticket.graph_generation = graph_generation
        && ticket.request_generation = state.next_request_generation
        && next.next_request_generation = Int64.succ ticket.request_generation
        && observation next = expected_observation
      | _ -> false
    in
    match event, state.phase with
    | Closed, _ -> quiet && next.phase = Hidden && observation next = Unavailable
    | Opened { graph_open = true; graph_generation }, _ ->
      started graph_generation Loading
    | Refresh_requested _, Hidden -> quiet && next.phase = Hidden
    | Opened { graph_open = false; _ }, _ | Refresh_requested { graph_open = false; _ }, _
      -> quiet && next.phase = Waiting_for_graph && observation next = Unavailable
    | Refresh_requested { graph_generation; _ }, Inspecting previous
      when previous.ticket.graph_generation = graph_generation ->
      quiet
      &&
        (match next.phase with
        | Inspecting { ticket; observation; refresh_queued } ->
          ticket = previous.ticket && observation = previous.observation && refresh_queued
        | _ -> false)
    | Refresh_requested { graph_generation; _ }, Idle previous
      when previous.graph_generation = graph_generation ->
      let expected =
        match previous.observation with
        | Available _ as available -> available
        | Unavailable | Loading -> Loading
      in
      started graph_generation expected
    | Refresh_requested { graph_generation; _ }, _ -> started graph_generation Loading
    | Inspection_completed (ticket, result), Inspecting previous
      when previous.ticket = ticket ->
      let expected =
        match result with
        | Inspected inspection -> Available inspection
        | Inspection_unavailable -> Unavailable
      in
      if previous.refresh_queued
      then started ticket.graph_generation expected
      else (
        match next.phase with
        | Idle { graph_generation; _ } ->
          quiet
          && graph_generation = ticket.graph_generation
          && observation next = expected
        | _ -> false)
    | Inspection_completed _, _ -> quiet && next = state
  ;;

  let alternate_generation graph_generation = if graph_generation = 0 then 1 else 0

  let gen_result =
    let open QCheck.Gen in
    let inspection =
      map3
        (fun active_records bytes_per_record protected_bytes_per_record ->
           Inspected
             { active_records
             ; active_bytes = active_records * bytes_per_record
             ; protected_wire_bytes = active_records * protected_bytes_per_record
             ; retained_origin_evidence_bytes = 0
             ; maximum_records = 200
             ; maximum_bytes = 65_536
             })
        (0 -- 200)
        (128 -- 256)
        (0 -- 64)
    in
    oneof [ return Inspection_unavailable; inspection ]
  ;;

  let arb_input_event state =
    let open QCheck.Gen in
    let graph_generation =
      match state.phase with
      | Hidden | Waiting_for_graph -> 0 -- 2
      | Idle { graph_generation; _ } | Inspecting { ticket = { graph_generation; _ }; _ }
        -> oneof_list [ graph_generation; alternate_generation graph_generation ]
    in
    let graph_status =
      map2
        (fun graph_generation graph_open -> { graph_generation; graph_open })
        graph_generation
        bool
    in
    let events =
      [ return Closed
      ; map (fun graph -> Opened graph) graph_status
      ; map (fun graph -> Refresh_requested graph) graph_status
      ]
    in
    let completion tickets =
      map2 (fun ticket result -> Inspection_completed (ticket, result)) tickets gen_result
    in
    let events =
      match state.phase with
      | Inspecting { ticket; _ } ->
        let wrong_graph =
          { ticket with graph_generation = alternate_generation ticket.graph_generation }
        in
        let stale_tickets =
          if ticket.request_generation > 1L
          then
            [ wrong_graph
            ; { ticket with request_generation = Int64.pred ticket.request_generation }
            ]
          else [ wrong_graph ]
        in
        completion (return ticket) :: completion (oneof_list stale_tickets) :: events
      | Idle { graph_generation; _ } ->
        let ticket : Journal_graph_request.admission_request =
          { graph_generation
          ; request_generation = Int64.pred state.next_request_generation
          }
        in
        completion (return ticket) :: events
      | (Hidden | Waiting_for_graph) when state.next_request_generation > 1L ->
        let stale =
          map
            (fun graph_generation ->
               Journal_graph_request.
                 { graph_generation
                 ; request_generation = Int64.pred state.next_request_generation
                 })
            graph_generation
        in
        completion stale :: events
      | Hidden | Waiting_for_graph -> events
    in
    QCheck.make ~print:show_input_event (oneof events)
  ;;
end
