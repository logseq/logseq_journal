let report_warning message =
  try output_string stderr message; flush stderr with _ -> ()
;;

module Graph = Logseq_db_types.Graph_types
module Storage = Logseq_db_storage.Logseq_sqlite_storage
module Storage_session = Logseq_db_storage.Storage_session
open Types
open Authoritative_store
open Overlay_effect
module Uuid_map = Map.Make (String)
module Mirror_deletion = Logseq_overlay_db_mirror_deletion.Mirror_deletion.Make (struct
    type generation = Types.mirror_generation
    type receipt = Types.mirror_delete
    type error = Types.mirror_delete_error

    let equal_generation = Types.Mirror_generation.equal
    let stale = Types.Mirror_delete_stale
  end)

type effect_footprint = footprint

type dependencies =
  { epoch_ms : unit -> int64
  ; monotonic_ns : unit -> int64
  ; limits : Types.capability_limits
  }

type durable_mirror_location =
  { database_path : string
  ; graph_id : Graph.Uuid.t
  }

type mirror_inspection =
  { location : durable_mirror_location
  ; presence : Types.mirror_presence
  }

type retirement_id = Graph.Retirement_id.t
let retirement_id_of_string = Graph.Retirement_id.of_string
let retirement_id_to_string = Graph.Retirement_id.to_string

type prepared_mirror_deletion =
  { deletion_location : durable_mirror_location
  ; deletion_ancestors : (string * Unix.stats) list
  ; deletion_retirement : retirement_id
  ; mutable deletion_ownership : Ownership.t option
  ; mutable deletion_state : Mirror_deletion.t
  }

module Snapshot_activation_machine = struct
  type crypto_generation = Crypto_generation of int

  type crypto_cursor =
    { generation : crypto_generation
    ; next_item : int
    }

  type persistence_receipt =
    { graph_id : Graph.Uuid.t
    ; checksum : Types.checksum option
    }

  type plaintext_failure =
    | Invalid_result of Types.crypto_result_error
    | Staging_failed of string

  type t =
    | Reading_batches of crypto_cursor
    | Scanning_batch of crypto_cursor
    | Awaiting_plaintexts of crypto_cursor * int
    | Staging_plaintexts of crypto_cursor * int
    | Ready_to_persist
    | Persisting
    | Persisted of persistence_receipt
    | Publishing of persistence_receipt
    | Committed
    | Canceled

  type input_event =
    | Request_batch
    | Scan_finished of (int, Types.snapshot_activation_error) result
    | Supply_plaintexts of crypto_generation option
    | Plaintexts_finished of (unit, plaintext_failure) result
    | Commit
    | Persistence_finished of (persistence_receipt, Types.snapshot_activation_error) result
    | Publication_finished of (unit, Types.snapshot_activation_error) result
    | Effect_interrupted
    | Cancel

  type output_instruction =
    | Scan_batch of crypto_cursor
    | Stage_plaintexts
    | Persist_mirror
    | Publish_mirror of persistence_receipt
    | Discard_staging
    | Reject of Types.snapshot_activation_error

  type transition = { next : t; effects : output_instruction list }
  type config = unit
  type init_error = |

  let initial () =
    Ok (Reading_batches { generation = Crypto_generation 0; next_item = 0 })
  ;;

  let show_input_event = function
    | Request_batch -> "Request_batch"
    | Scan_finished (Ok count) -> Printf.sprintf "Scan_finished (%d items)" count
    | Scan_finished (Error _) -> "Scan_finished (error)"
    | Supply_plaintexts None -> "Supply_plaintexts (foreign)"
    | Supply_plaintexts (Some (Crypto_generation generation)) ->
      Printf.sprintf "Supply_plaintexts (generation %d)" generation
    | Plaintexts_finished (Ok ()) -> "Plaintexts_finished (staged)"
    | Plaintexts_finished (Error (Invalid_result _)) -> "Plaintexts_finished (invalid)"
    | Plaintexts_finished (Error (Staging_failed _)) -> "Plaintexts_finished (failed)"
    | Commit -> "Commit"
    | Persistence_finished (Ok _) -> "Persistence_finished (persisted)"
    | Persistence_finished (Error _) -> "Persistence_finished (error)"
    | Publication_finished (Ok ()) -> "Publication_finished (published)"
    | Publication_finished (Error _) -> "Publication_finished (error)"
    | Effect_interrupted -> "Effect_interrupted"
    | Cancel -> "Cancel"
  ;;

  let show = function
    | Reading_batches { generation = Crypto_generation generation; next_item } ->
      Printf.sprintf "Reading_batches (generation %d, item %d)" generation next_item
    | Scanning_batch _ -> "Scanning_batch"
    | Awaiting_plaintexts ({ generation = Crypto_generation generation; next_item }, count) ->
      Printf.sprintf "Awaiting_plaintexts (generation %d, items %d..%d)"
        generation next_item (next_item + count - 1)
    | Staging_plaintexts _ -> "Staging_plaintexts"
    | Ready_to_persist -> "Ready_to_persist"
    | Persisting -> "Persisting"
    | Persisted _ -> "Persisted"
    | Publishing _ -> "Publishing"
    | Committed -> "Committed"
    | Canceled -> "Canceled"
  ;;

  let accepts_receipt state generation =
    match state with
    | Awaiting_plaintexts (cursor, _) -> cursor.generation = generation
    | Reading_batches _ | Scanning_batch _ | Staging_plaintexts _ | Ready_to_persist
    | Persisting | Persisted _ | Publishing _ | Committed | Canceled -> false
  ;;

  let step state event =
    let stay instruction = { next = state; effects = [ instruction ] } in
    let reject error = stay (Reject error) in
    let reject_state reason = reject (Snapshot_state_error reason) in
    let unchanged = { next = state; effects = [] } in
    match state, event with
    | Canceled, (Request_batch | Supply_plaintexts _ | Commit) ->
      reject Snapshot_preparation_canceled
    | (Persisted _ | Committed), Request_batch ->
      reject_state Snapshot_next_after_persist_or_commit
    | Awaiting_plaintexts _, Request_batch ->
      reject_state Snapshot_crypto_batch_pending
    | Ready_to_persist, Request_batch -> unchanged
    | Reading_batches cursor, Request_batch ->
      { next = Scanning_batch cursor; effects = [ Scan_batch cursor ] }
    | Scanning_batch cursor, Scan_finished (Error error) ->
      { next = Reading_batches cursor; effects = [ Reject error ] }
    | Scanning_batch _, Scan_finished (Ok 0) -> { next = Ready_to_persist; effects = [] }
    | Scanning_batch cursor, Scan_finished (Ok count) when count > 0 ->
      { next = Awaiting_plaintexts (cursor, count); effects = [] }
    | (Persisted _ | Committed), Supply_plaintexts _ ->
      reject_state Snapshot_supply_after_persist_or_commit
    | Awaiting_plaintexts (cursor, count), Supply_plaintexts (Some generation)
      when accepts_receipt state generation ->
      { next = Staging_plaintexts (cursor, count); effects = [ Stage_plaintexts ] }
    | (Reading_batches _ | Awaiting_plaintexts _ | Ready_to_persist), Supply_plaintexts _ ->
      reject (Snapshot_crypto_result_error Crypto_result_stale)
    | Staging_plaintexts ({ generation = Crypto_generation generation; next_item }, count),
      Plaintexts_finished (Ok ()) ->
      { next =
          Reading_batches
            { generation = Crypto_generation (generation + 1); next_item = next_item + count }
      ; effects = []
      }
    | Staging_plaintexts (cursor, count), Plaintexts_finished (Error (Invalid_result error)) ->
      { next = Awaiting_plaintexts (cursor, count)
      ; effects = [ Reject (Snapshot_crypto_result_error error) ]
      }
    | Staging_plaintexts _, Plaintexts_finished (Error (Staging_failed message)) ->
      { next = Canceled; effects = [ Discard_staging; Reject (Snapshot_crypto_error message) ] }
    | Committed, Commit -> reject Snapshot_commit_consumed
    | Reading_batches _, Commit -> reject (Snapshot_crypto_error "snapshot crypto input is incomplete")
    | Awaiting_plaintexts _, Commit -> reject_state Snapshot_persist_awaiting_crypto
    | Ready_to_persist, Commit -> { next = Persisting; effects = [ Persist_mirror ] }
    | Persisted receipt, Commit ->
      { next = Publishing receipt; effects = [ Publish_mirror receipt ] }
    | Persisting, Persistence_finished (Error error) ->
      { next = Ready_to_persist; effects = [ Reject error ] }
    | Persisting, Persistence_finished (Ok receipt) ->
      { next = Publishing receipt; effects = [ Publish_mirror receipt ] }
    | Publishing receipt, Publication_finished (Error error) ->
      { next = Persisted receipt; effects = [ Reject error ] }
    | Publishing _, Publication_finished (Ok ()) -> { next = Committed; effects = [] }
    | Scanning_batch cursor, Effect_interrupted ->
      { next = Reading_batches cursor; effects = [] }
    | Staging_plaintexts (cursor, count), Effect_interrupted ->
      { next = Awaiting_plaintexts (cursor, count); effects = [] }
    | Persisting, Effect_interrupted -> { next = Ready_to_persist; effects = [] }
    | Publishing receipt, Effect_interrupted -> { next = Persisted receipt; effects = [] }
    | (Committed | Canceled), Cancel -> unchanged
    | (Reading_batches _ | Awaiting_plaintexts _ | Ready_to_persist | Persisted _), Cancel ->
      { next = Canceled; effects = [ Discard_staging ] }
    | _, _ ->
      unchanged
  ;;
end

module Snapshot_activation = struct
  include Snapshot_activation_machine

  module Test = struct
    include Snapshot_activation_machine

    let precond state event =
      match state with
      | Scanning_batch _ ->
        (match event with
         | Scan_finished (Ok n) -> n >= 0
         | Scan_finished (Error _) | Effect_interrupted -> true
         | _ -> false)
      | Staging_plaintexts _ ->
        (match event with Plaintexts_finished _ | Effect_interrupted -> true | _ -> false)
      | Persisting ->
        (match event with Persistence_finished _ | Effect_interrupted -> true | _ -> false)
      | Publishing _ ->
        (match event with Publication_finished _ | Effect_interrupted -> true | _ -> false)
      | Reading_batches _ | Awaiting_plaintexts _ | Ready_to_persist | Persisted _
      | Committed | Canceled ->
        (match event with Request_batch | Supply_plaintexts _ | Commit | Cancel -> true | _ -> false)
    ;;

    let postcond state event { next; effects } =
      let stays expected = next = state && effects = expected in
      let rejects error = stays [ Reject error ] in
      match event, state with
      | _ when not (precond state event) -> stays []
      | Cancel, (Canceled | Committed) -> stays []
      | Cancel, _ -> next = Canceled && effects = [ Discard_staging ]
      | _, Canceled -> rejects Snapshot_preparation_canceled
      | Request_batch, Reading_batches cursor ->
        next = Scanning_batch cursor && effects = [ Scan_batch cursor ]
      | Request_batch, Ready_to_persist -> stays []
      | Request_batch, Awaiting_plaintexts _ ->
        rejects (Snapshot_state_error Snapshot_crypto_batch_pending)
      | Request_batch, (Persisted _ | Committed) ->
        rejects (Snapshot_state_error Snapshot_next_after_persist_or_commit)
      | Scan_finished result, Scanning_batch cursor ->
        (match result with
         | Ok count ->
           effects = []
           &&
           (match next with
            | Ready_to_persist -> count = 0
            | Awaiting_plaintexts (retained, pending) -> count > 0 && retained = cursor && pending = count
            | _ -> false)
         | Error error -> next = Reading_batches cursor && effects = [ Reject error ])
      | Supply_plaintexts _, (Persisted _ | Committed) ->
        rejects (Snapshot_state_error Snapshot_supply_after_persist_or_commit)
      | Supply_plaintexts receipt, Awaiting_plaintexts (cursor, count)
        when receipt = Some cursor.generation ->
        next = Staging_plaintexts (cursor, count) && effects = [ Stage_plaintexts ]
      | Supply_plaintexts _, _ -> rejects (Snapshot_crypto_result_error Crypto_result_stale)
      | Plaintexts_finished result, Staging_plaintexts (cursor, count) ->
        (match result with
         | Ok () ->
           effects = []
           &&
           (match next with
            | Reading_batches advanced ->
              let (Crypto_generation before) = cursor.generation in
              let (Crypto_generation after) = advanced.generation in
              after - before = 1 && advanced.next_item - cursor.next_item = count
            | _ -> false)
         | Error (Invalid_result reason) ->
           next = Awaiting_plaintexts (cursor, count)
           && effects = [ Reject (Snapshot_crypto_result_error reason) ]
         | Error (Staging_failed reason) ->
           next = Canceled && effects = [ Discard_staging; Reject (Snapshot_crypto_error reason) ])
      | Commit, Reading_batches _ ->
        rejects (Snapshot_crypto_error "snapshot crypto input is incomplete")
      | Commit, Awaiting_plaintexts _ ->
        rejects (Snapshot_state_error Snapshot_persist_awaiting_crypto)
      | Commit, Ready_to_persist -> next = Persisting && effects = [ Persist_mirror ]
      | Commit, Persisted receipt ->
        next = Publishing receipt && effects = [ Publish_mirror receipt ]
      | Commit, Committed -> rejects Snapshot_commit_consumed
      | Persistence_finished (Error error), Persisting ->
        next = Ready_to_persist && effects = [ Reject error ]
      | Persistence_finished (Ok receipt), Persisting ->
        next = Publishing receipt && effects = [ Publish_mirror receipt ]
      | Publication_finished (Error error), Publishing receipt ->
        next = Persisted receipt && effects = [ Reject error ]
      | Publication_finished (Ok ()), Publishing _ -> next = Committed && effects = []
      | Effect_interrupted, _ ->
        effects = []
        &&
        (match state, next with
         | Scanning_batch cursor, Reading_batches retained -> cursor = retained
         | Staging_plaintexts (cursor, count), Awaiting_plaintexts (retained, pending) ->
           cursor = retained && count = pending
         | Persisting, Ready_to_persist -> true
         | Publishing receipt, Persisted retained -> receipt = retained
         | _ -> false)
      | _ -> false
    ;;

    let arb_input_event state =
      let open QCheck.Gen in
      let choose events = oneof (List.map return events) in
      let commands = [ Request_batch; Supply_plaintexts None; Commit; Cancel ] in
      let generator =
        match state with
        | Scanning_batch _ ->
          oneof
            [ return (Scan_finished (Error Snapshot_limit_exceeded))
            ; return (Scan_finished (Ok 0))
            ; map (fun count -> Scan_finished (Ok count)) (int_range 1 32)
            ; return Effect_interrupted
            ]
        | Awaiting_plaintexts (cursor, _) ->
          let (Crypto_generation generation) = cursor.generation in
          let current = Supply_plaintexts (Some cursor.generation) :: commands in
          if generation = 0
          then choose current
          else choose (Supply_plaintexts (Some (Crypto_generation (generation - 1))) :: current)
        | Staging_plaintexts _ ->
          choose
            [ Plaintexts_finished (Ok ())
            ; Plaintexts_finished (Error (Invalid_result Crypto_result_reordered))
            ; Plaintexts_finished (Error (Staging_failed "staging failed"))
            ; Effect_interrupted
            ]
        | Persisting ->
          let graph_id =
            Graph.Uuid.of_string "00000000-0000-4000-8000-000000000001" |> Result.get_ok
          in
          let success =
            map
              (fun digest ->
                 let checksum =
                   Types.Checksum.of_string (Printf.sprintf "checksum:v1:%016x" digest)
                   |> Result.get_ok
                 in
                 Persistence_finished (Ok { graph_id; checksum = Some checksum }))
              (int_range 0 255)
          in
          oneof
            [ success
            ; return (Persistence_finished (Error (Snapshot_parse_error "invalid snapshot")))
            ; return (Persistence_finished (Error (Snapshot_commit_persistence_failed "write failed")))
            ; return Effect_interrupted
            ]
        | Publishing _ ->
          choose
            [ Publication_finished (Ok ())
            ; Publication_finished (Error Snapshot_commit_stale)
            ; Publication_finished (Error (Snapshot_commit_persistence_failed "publish failed"))
            ; Effect_interrupted
            ]
        | Reading_batches _ | Ready_to_persist | Persisted _ | Committed | Canceled ->
          choose commands
      in
      QCheck.make ~print:show_input_event generator
    ;;
  end
end

type prepared_snapshot_activation =
  { snapshot_dependencies : dependencies
  ; snapshot_inspection : mirror_inspection
  ; snapshot_cursor : Types.server_cursor
  ; snapshot_staging : Mirror.staged
  ; mutable snapshot_remaining_protected_datoms : Datascript.datom Seq.t
  ; mutable snapshot_current_protected_datoms : Datascript.datom list
  ; mutable snapshot_activation : Snapshot_activation.t
  }

type write_precondition = Mutation_pure_intent.precondition =
  { blocks : (Graph.block_uuid * Types.block_state_revision) list
  ; pages : (Graph.page_uuid * Types.page_state_revision) list
  ; scopes : (Types.structure_revision_scope * Types.scope_revision) list
  }

type local_intent = Mutation_pure_intent.t
type intent_commit = Mutation_pure_intent.commit
type intent_resolution = Intent_pending | Intent_committed of intent_commit
  | Intent_rejected of Types.local_commit_error
type local_intent_page = { items : local_intent list; next : int64 option }

type outbox_record = Persistence_outbox_v16.t =
  { mutation_id : Graph.Uuid.t
  ; fingerprint : string
  ; mutation : Types.local_mutation
  ; normalized_transaction : string
  ; append_create : bool
  ; append_creator : Graph.Uuid.t option
  ; mutable dependency_shadows : dependency_shadows
  ; effect_footprint : footprint
  ; delete_artifacts : delete_artifacts option
  ; intent_time_ms : int64
  ; planned_tx : int
  ; sequence : int
  ; mutable transport_state : Types.transport_state
  ; mutable protected_transaction : string option
  ; mutable attempt_count : int
  ; mutable blocked_prior_state : Types.transport_state option
  ; mutable blocked_reason : Types.block_reason option
  ; mutable same_id_retry_eligible : bool
  ; mutable acceptance_barrier : Types.acceptance_barrier option
  ; mutable submission_t_before : Types.server_cursor option
  ; mutable submission_ordinal : int option
  ; mutable submission_count : int option
  ; mutable observed_origin_cursor : Types.server_cursor option
  ; mutable stale_earliest_conflict_cursor : Types.server_cursor option
  ; mutable stale_conflicts : Types.delete_conflict_kind list
  }

module Snapshot_lease = struct
  type t =
    | Open of int
    | Released of int

  type input_event =
    | Begin_read of { owner_closed : bool }
    | Finish_read
    | Release
    | Close_owner

  type output_instruction =
    | Capture_roots
    | Reject_read of Types.read_error
    | Unregister
    | Clear_roots
    | Register_drain
    | Resolve_drains

  type transition =
    { next : t
    ; effects : output_instruction list
    }

  type config = unit
  type init_error = |

  let initial () : (t, init_error) result = Ok (Open 0)

  let step state event =
    let release_roots = function
      | 0 -> Clear_roots
      | _ -> Register_drain
    in
    match state, event with
    | _, Begin_read { owner_closed = true } ->
      { next = state; effects = [ Reject_read Types.Database_closed ] }
    | Released _, Begin_read { owner_closed = false } ->
      { next = state; effects = [ Reject_read Types.Snapshot_released ] }
    | Open reads, Begin_read { owner_closed = false } ->
      { next = Open (reads + 1); effects = [ Capture_roots ] }
    | Open reads, Release ->
      { next = Released reads; effects = [ Unregister; release_roots reads ] }
    | (Open reads | Released reads), Close_owner ->
      { next = Released reads; effects = [ release_roots reads ] }
    | Open reads, Finish_read when reads > 0 ->
      { next = Open (reads - 1); effects = [] }
    | Released 1, Finish_read ->
      { next = Released 0; effects = [ Clear_roots; Resolve_drains ] }
    | Released reads, Finish_read when reads > 1 ->
      { next = Released (reads - 1); effects = [] }
    | Released _, Release | _, Finish_read -> { next = state; effects = [] }
  ;;

  let show_input_event = function
    | Begin_read { owner_closed } -> Printf.sprintf "Begin_read(closed=%b)" owner_closed
    | Finish_read -> "Finish_read"
    | Release -> "Release"
    | Close_owner -> "Close_owner"
  ;;

  let show = function
    | Open reads -> Printf.sprintf "Open(%d)" reads
    | Released reads -> Printf.sprintf "Released(%d)" reads
  ;;
end

module Live_subscription = struct
  type t =
    | Paused
    | Listening
    | Calling
    | Stopped
    | Draining_callback

  type input_event =
    | Activate of { owner_closed : bool }
    | Admit_callback
    | Finish_callback
    | Unlisten of { from_callback : bool }
    | Close_owner of { from_callback : bool }

  type output_instruction =
    | Start_delivery
    | Reject_activation of Types.listen_error
    | Invoke_callback
    | Clear_notify
    | Register_callback_drain
    | Resolve_callback_drains
    | Stop_delivery

  type transition =
    { next : t
    ; effects : output_instruction list
    }

  type config = unit
  type init_error = |

  let initial () : (t, init_error) result = Ok Paused

  let is_live = function
    | Paused | Listening | Calling -> true
    | Stopped | Draining_callback -> false
  ;;

  let step state event =
    let stop ~from_callback ~close_owner =
      let callback_running = state = Calling || state = Draining_callback in
      let next = if callback_running then Draining_callback else Stopped in
      let drain =
        if callback_running && not from_callback then [ Register_callback_drain ] else []
      in
      let stop_delivery =
        if close_owner || is_live state then [ Stop_delivery ] else []
      in
      { next; effects = Clear_notify :: (drain @ stop_delivery) }
    in
    match state, event with
    | _, Activate { owner_closed = true } ->
      { next = state; effects = [ Reject_activation Types.Listen_database_closed ] }
    | Paused, Activate { owner_closed = false } ->
      { next = Listening; effects = [ Start_delivery ] }
    | (Listening | Calling), Activate { owner_closed = false } ->
      { next = state; effects = [ Reject_activation Types.Subscription_already_active ] }
    | (Stopped | Draining_callback), Activate { owner_closed = false } ->
      { next = state; effects = [ Reject_activation Types.Subscription_inactive ] }
    | Listening, Admit_callback -> { next = Calling; effects = [ Invoke_callback ] }
    | Calling, Finish_callback ->
      { next = Listening; effects = [ Resolve_callback_drains ] }
    | Draining_callback, Finish_callback ->
      { next = Stopped; effects = [ Resolve_callback_drains ] }
    | _, (Admit_callback | Finish_callback) -> { next = state; effects = [] }
    | _, Unlisten { from_callback } -> stop ~from_callback ~close_owner:false
    | _, Close_owner { from_callback } -> stop ~from_callback ~close_owner:true
  ;;

  let show_input_event = function
    | Activate { owner_closed } -> Printf.sprintf "Activate(closed=%b)" owner_closed
    | Admit_callback -> "Admit_callback"
    | Finish_callback -> "Finish_callback"
    | Unlisten { from_callback } ->
      Printf.sprintf "Unlisten(from_callback=%b)" from_callback
    | Close_owner { from_callback } ->
      Printf.sprintf "Close_owner(from_callback=%b)" from_callback
  ;;

  let show = function
    | Paused -> "Paused"
    | Listening -> "Listening"
    | Calling -> "Calling"
    | Stopped -> "Stopped"
    | Draining_callback -> "Draining_callback"
  ;;
end

module Test = struct
  module Snapshot_lease = struct
    include Snapshot_lease

    let counts = function
      | Open reads -> false, reads
      | Released reads -> true, reads
    ;;

    let precond state event =
      let released, reads = counts state in
      match event with
      | Finish_read -> reads > 0
      | Close_owner -> not released
      | Begin_read _ | Release -> true
    ;;

    let postcond state event { next; effects } =
      let released, reads = counts state in
      let next_released, next_reads = counts next in
      match event with
      | Begin_read { owner_closed } ->
        if owner_closed
        then next = state && effects = [ Reject_read Types.Database_closed ]
        else if released
        then next = state && effects = [ Reject_read Types.Snapshot_released ]
        else next = Open (reads + 1) && effects = [ Capture_roots ]
      | Release when released -> next = state && effects = []
      | Release | Close_owner ->
        let prefix = if event = Release then [ Unregister ] else [] in
        next_released
        && next_reads = reads
        && effects = prefix @ [ (if reads = 0 then Clear_roots else Register_drain) ]
      | Finish_read ->
        next_released = released
        && next_reads = max 0 (reads - 1)
        && effects = (if released && reads = 1 then [ Clear_roots; Resolve_drains ] else [])
    ;;

    let arb_input_event state =
      [ Begin_read { owner_closed = false }; Begin_read { owner_closed = true }
      ; Finish_read; Release; Close_owner
      ]
      |> List.filter (precond state)
      |> QCheck.Gen.oneof_list
      |> QCheck.make ~print:show_input_event
    ;;
  end

  module Live_subscription = struct
    include Live_subscription

    let callback_in_flight = function
      | Calling | Draining_callback -> true
      | Paused | Listening | Stopped -> false
    ;;

    let precond state = function
      | Finish_callback | Unlisten { from_callback = true } | Close_owner { from_callback = true } ->
        callback_in_flight state
      | Activate _ | Admit_callback | Unlisten _ | Close_owner _ -> true
    ;;

    let postcond state event { next; effects } =
      let denied error = next = state && effects = [ Reject_activation error ] in
      match event with
      | Activate { owner_closed = true } -> denied Types.Listen_database_closed
      | Activate { owner_closed = false } ->
        (match state with
         | Paused -> next = Listening && effects = [ Start_delivery ]
         | Listening | Calling -> denied Types.Subscription_already_active
         | Stopped | Draining_callback -> denied Types.Subscription_inactive)
      | Admit_callback ->
        if state = Listening
        then next = Calling && effects = [ Invoke_callback ]
        else next = state && effects = []
      | Finish_callback ->
        if callback_in_flight state
        then
          next = (if state = Calling then Listening else Stopped)
          && effects = [ Resolve_callback_drains ]
        else next = state && effects = []
      | Unlisten { from_callback } | Close_owner { from_callback } ->
        let in_flight = callback_in_flight state in
        let status = if in_flight then Draining_callback else Stopped in
        let stop_stream = is_live state || event = Close_owner { from_callback } in
        let expected =
          match in_flight && not from_callback, stop_stream with
          | true, true -> [ Clear_notify; Register_callback_drain; Stop_delivery ]
          | true, false -> [ Clear_notify; Register_callback_drain ]
          | false, true -> [ Clear_notify; Stop_delivery ]
          | false, false -> [ Clear_notify ]
        in
        next = status && effects = expected
    ;;

    let arb_input_event state =
      [ Activate { owner_closed = false }; Activate { owner_closed = true }
      ; Admit_callback; Finish_callback
      ; Unlisten { from_callback = false }; Unlisten { from_callback = true }
      ; Close_owner { from_callback = false }; Close_owner { from_callback = true }
      ]
      |> List.filter (precond state)
      |> QCheck.Gen.oneof_list
      |> QCheck.make ~print:show_input_event
    ;;
  end
end

type receipt_entry = Persistence_receipt_v1.entry =
  | Commit_receipt of Types.local_commit
  | Discarded_receipt of Types.blocked_discard_commit * Types.block_reason
  | Remote_won_entry of Types.remote_won_receipt

type terminal_batch_receipt = Persistence_receipt_v1.terminal_batch_receipt =
  { terminal_batch_id : Types.submission_batch_id
  ; terminal_outcome : terminal_batch_outcome
  }

and terminal_batch_outcome = Persistence_receipt_v1.terminal_batch_outcome =
  | Terminal_stale of
      { through : Types.server_cursor
      ; executed_through : Types.server_cursor option
      }
  | Terminal_accepted of Types.acceptance_barrier
  | Terminal_proven_unexecuted of
      { mutation_id : Graph.Uuid.t
      ; fingerprint : string
      }

type dispatch_item =
  | Dispatch_change of Types.projection_change * unit Eio.Promise.u
  | Stop_dispatch

type task_catalog_cache =
  { catalog_version : string
  ; catalog_property : Graph.Uuid.t option
  ; catalog_default : Graph.Uuid.t option
  ; catalog_items : Graph.task_status_definition array
  }

type timeline_scope = Journal_index | Journal_root_membership | Journal_root_and_descendant_membership | Page_roots of Graph.page_uuid | Parent_children of Graph.block_uuid
type timeline_scope_version = string
type journal_position = string
type member_position = string

let equal_timeline_scope_version = String.equal
let timeline_scope_version_to_string value = value
let journal_position_to_string value = value
let member_position_to_string value = value
let journal_position_of_string value =
  if String.length value <= 512 then Ok value
  else Error (Types.Invalid_read_request "oversized timeline journal position")
let member_position_of_string value =
  if String.length value <= 512 then Ok value
  else Error (Types.Invalid_read_request "oversized timeline member position")

let timeline_scope_key = function
  | Journal_index -> "journal"
  | Journal_root_membership -> "journal-root-membership"
  | Journal_root_and_descendant_membership -> "journal-root-and-descendant-membership"
  | Page_roots uuid -> "roots:" ^ Graph.Uuid.to_string uuid
  | Parent_children uuid -> "children:" ^ Graph.Uuid.to_string uuid

type timeline_history =
  { versions : int Uuid_map.t
  ; count : int
  ; retirement : int
  }

let empty_timeline_history () =
  Array.make 64 { versions = Uuid_map.empty; count = 0; retirement = 0 }

let timeline_bucket key = Hashtbl.hash key mod 64

type t =
  { lock : Eio.Mutex.t
  ; task_catalog_cache : task_catalog_cache option Atomic.t
  ; unread_continuation : (string * (Graph.block_uuid Rrbvec.t * int)) option Atomic.t
  ; tag_catalog_cache : (string * Logseq_db_types.Tag_catalog.t) option Atomic.t
  ; notification_lock : Eio.Mutex.t
  ; sw : Eio.Switch.t
  ; dispatch_stream : dispatch_item Eio.Stream.t
  ; dispatch_slots : Eio.Semaphore.t
  ; dependencies : dependencies
  ; database_path : string
  ; graph_uuid : Graph.Uuid.t
  ; graph_name : string
  ; schema : Graph.schema_version
  ; admission_facts : Graph.admission_fact list
  (* Datascript roots and retained snapshots lazily read through this handle.
     Only the independently owned writer can be replaced while attached. *)
  ; reader_callbacks : Storage.callbacks
  ; mutable storage_session : Storage_session.t option
  ; ownership : Ownership.t
  ; release_slot : t option ref
  ; mutable closed : bool
  ; generation : Types.generation
  ; mutable projection : int
  ; mutable timeline_versions : timeline_history array
  ; mutable timeline_serial : int
  ; mutable timeline_proof_available : bool
  ; mutable timeline_authoritative : Datascript.db
  ; authoritative_connection : Datascript.conn
  ; authoritative_listener : string
  ; authoritative_reports : Datascript.tx_report list ref
  ; mutable receipts : (Graph.Uuid.t * string * receipt_entry) list
  ; mutable outbox : outbox_record list
  ; mutable queryable_outbox : outbox_record list
  ; mutable queryable_block_effects : outbox_record Rrbvec.t Uuid_map.t
  ; mutable queryable_page_effects : outbox_record Rrbvec.t Uuid_map.t
  ; mutable queryable_children_effects : outbox_record list Uuid_map.t
  ; mutable sync_revision : int
  ; mutable durable_sync_revision : int
  ; mutable durable_outbox : Logseq_db_storage.Sync_outbox_store.row Uuid_map.t
  ; mutable checkpoint : Types.server_cursor
  ; mutable checkpoint_metadata : Logseq_db_types.Sync_checkpoint.t
  ; mutable subscriptions : subscription list
  ; mutable snapshots : snapshot list
  }

and snapshot =
  { owner : t
  ; version : Types.snapshot_version
  ; mutable timeline_versions : timeline_history array
  ; timeline_proof_available : bool
  ; mutable authoritative_database : Datascript.db option
  ; mutable outbox : outbox_record list option
  ; mutable block_effects : outbox_record Rrbvec.t Uuid_map.t option
  ; mutable page_effects : outbox_record Rrbvec.t Uuid_map.t option
  ; mutable children_effects : outbox_record list Uuid_map.t option
  ; mutable read_lease : Snapshot_lease.t
  ; mutable drain_waiters : unit Eio.Promise.u list
  }

and subscription =
  { owner : t
  ; events : Types.projection_change option Eio.Stream.t
  ; mutable subscription_state : Live_subscription.t
  ; mutable notify : (Types.projection_change -> unit) option
  ; mutable callback_waiters : unit Eio.Promise.u list
  }

type protection_request =
  { protection_owner : t
  ; protection_revision : int
  ; protection_items : (Types.crypto_item_id * string) list
  ; mutable protection_consumed : bool
  }

type unprotection_owner =
  | Authoritative_unprotection of t * int
  | Snapshot_unprotection of
      prepared_snapshot_activation * Snapshot_activation.crypto_generation

type unprotection_request =
  { unprotection_owner : unprotection_owner
  ; unprotection_limit_bytes : int
  ; unprotection_items : (Types.crypto_item_id * string) list
  ; mutable unprotection_consumed : bool
  }

type outbox_plan =
  | Submit_plan of outbox_record list
  | Retry_plan of Types.submission_batch_id * outbox_record list
  | Accept_plan of
      Types.submission_batch_id * Types.acceptance_barrier * Transition.acceptance_position
  | Reject_stale_plan of
      { batch_id : Types.submission_batch_id
      ; through : Types.server_cursor
      ; covered : bool
      }
  | Reject_definitive_plan of
      { batch_id : Types.submission_batch_id
      ; accepted : outbox_record list
      ; blocked : outbox_record list
      ; resend : outbox_record list
      }
  | Duplicate_plan

type prepared_outbox_transition =
  { transition_owner : t
  ; transition_revision : int
  ; transition : Types.outbox_transition
  ; plan : outbox_plan
  ; protection_request : protection_request option
  ; mutable transition_state : Transition.state
  }

type authoritative_preparation =
  { authoritative_owner : t
  ; authoritative_revision : int
  ; authoritative_batch : Types.authoritative_batch
  ; authoritative_wires : string list
  ; authoritative_unprotection : unprotection_request option
  ; mutable authoritative_state : authoritative_state
  }

and authoritative_state =
  | Authoritative_awaiting
  | Authoritative_ready of authoritative_candidate
  | Authoritative_deferred_state
  | Authoritative_consumed

and authoritative_candidate =
  { authoritative_preparation : authoritative_preparation
  ; authoritative_decrypted_input :
      (unprotection_request * (Types.crypto_item_id * string) list) option
  ; authoritative_transactions : Datascript.tx_op list list
  ; authoritative_expected_tx_data : Datascript.datom list list
  ; authoritative_roots_after : Datascript.db list
  ; validated_origins : (Graph.Uuid.t * Types.server_cursor) list
  ; submitted_remote_won :
      (Graph.Uuid.t
      * Types.submission_batch_id
      * Types.server_cursor
      * Types.delete_conflict_kind list)
        list
  ; stale_updates :
      (Graph.Uuid.t * Types.server_cursor option * Types.delete_conflict_kind list) list
  ; stale_remote_won :
      (Graph.Uuid.t
      * Types.submission_batch_id
      * Types.server_cursor
      * Types.server_cursor
      * Types.delete_conflict_kind list)
        list
  ; stale_no_change : (Graph.Uuid.t * Types.submission_batch_id) list
  ; stale_blocked : (Graph.Uuid.t * Types.submission_batch_id) list
  ; authoritative_db_after : Datascript.db
  }

type authoritative_application =
  | Authoritative_applied of Types.authoritative_commit
  | Authoritative_deferred of Types.authoritative_defer

let current_callback_subscription : subscription Eio.Fiber.key = Eio.Fiber.create_key ()
let authoritative_database database = Datascript.db database.authoritative_connection

let token of_string value =
  match of_string value with
  | Ok value -> value
  | Error message -> invalid_arg message
;;

let startup_generation = token Types.Generation.of_string "generation:v1:startup"
let generation_sequence = Atomic.make 0

let fresh_generation monotonic_ns =
  let sequence = Atomic.fetch_and_add generation_sequence 1 + 1 in
  token
    Types.Generation.of_string
    (Printf.sprintf "generation:v1:%Ld:%d" (monotonic_ns ()) sequence)
;;

let projection_revision value =
  token Types.Projection_revision.of_string (Printf.sprintf "projection:v1:%d" value)
;;

let mirror_generation value =
  token Types.Mirror_generation.of_string ("mirror-generation:v1:" ^ value)
;;

let mirror_generation_for_path path =
  let stat = Unix.stat path in
  mirror_generation
    (Digestif.SHA256.digest_string (Printf.sprintf "%s:%d:%d" path stat.st_dev stat.st_ino)
     |> Digestif.SHA256.to_hex)
;;

let absent_mirror_generation path =
  mirror_generation
    (Digestif.SHA256.digest_string ("absent:" ^ path) |> Digestif.SHA256.to_hex)
;;

let dependencies ~epoch_ms ~monotonic_ns ~limits =
  let values =
    [ "response_budget_bytes", limits.response_budget_bytes
    ; "outbox_max_records", limits.outbox_max_records
    ; "outbox_max_bytes", limits.outbox_max_bytes
    ; "change_max_items", limits.change_max_items
    ; "change_max_bytes", limits.change_max_bytes
    ; "dispatcher_capacity", limits.dispatcher_capacity
    ; "wire_batch_max_bytes", limits.wire_batch_max_bytes
    ]
  in
  match List.find_opt (fun (_, value) -> value <= 0) values with
  | Some (name, _) -> Error (Types.Non_positive_limit name)
  | None when limits.wire_batch_max_bytes > limits.outbox_max_bytes ->
    Error (Types.Inconsistent_limits "wire batch exceeds outbox byte limit")
  | None -> Ok { epoch_ms; monotonic_ns; limits }
;;

let dependency_limits dependencies = dependencies.limits

let durable_mirror_location ~application_support_directory ~graph_id =
  if String.trim application_support_directory = ""
  then Error Types.Invalid_application_support_directory
  else
    Ok
      { database_path =
          Filename.concat
            application_support_directory
            (Filename.concat
               "logseq-db-worker/synced-graphs"
               (Filename.concat (Graph.Uuid.to_string graph_id) "db.sqlite"))
      ; graph_id
      }
;;

let is_regular_single_link path =
  try
    let stat = Unix.lstat path in
    stat.st_kind = Unix.S_REG && stat.st_nlink = 1
  with
  | Unix.Unix_error _ -> false
;;

let inspect_durable_mirror (location : durable_mirror_location) =
  if not (Sys.file_exists location.database_path)
  then
    Ok
      { location
      ; presence =
          Types.Absent { generation = absent_mirror_generation location.database_path }
      }
  else (
    match Logseq_db_storage.Sync_checkpoint_store.read_path location.database_path with
    | Error message -> Error (Types.Mirror_inspection_failed message)
    | Ok checkpoint ->
      if not (Graph.Uuid.equal checkpoint.graph_id location.graph_id)
      then Error (Types.Mirror_inspection_failed "checkpoint graph UUID mismatch")
      else
        Ok
          { location
          ; presence =
              Types.Available
                { generation = mirror_generation_for_path location.database_path
                ; graph_uuid = checkpoint.graph_id
                ; checkpoint = checkpoint.applied_server_t
                ; checksum =
                    Types.Checksum.of_string ("checksum:v1:" ^ checkpoint.checksum)
                    |> Result.to_option
                }
          })
;;

let inspect_mirror ~application_support_directory ~graph_id =
  Result.bind
    (durable_mirror_location ~application_support_directory ~graph_id)
    inspect_durable_mirror
;;

let mirror_presence inspection = inspection.presence

let rec ensure_directory path =
  if Sys.file_exists path
  then (
    try (Unix.lstat path).st_kind = Unix.S_DIR with
    | Unix.Unix_error _ -> false)
  else (
    let parent = Filename.dirname path in
    (not (String.equal parent path))
    && ensure_directory parent
    &&
    try
      Unix.mkdir path 0o700;
      true
    with
    | Unix.Unix_error _ -> false)
;;

let checksum_value checksum =
  let value = Types.Checksum.to_string checksum in
  match String.split_on_char ':' value with
  | [ "checksum"; "v1"; digest ] -> digest
  | _ -> value
;;

let advance_cursor = Transition.advance_cursor

let protected_snapshot_datoms database =
  if not (Authoritative_checksum.graph_e2ee database)
  then Seq.empty
  else
    Datascript.datoms database Datascript.Eavt ()
    |> Seq.filter (fun datom ->
      (String.equal datom.Datascript.a "block/title" || String.equal datom.a "block/name")
      &&
      match datom.v with
      | Datascript.String _ -> true
      | _ -> false)
;;

let prepare_snapshot_activation
      dependencies
      inspection
      ~path
      ~applied_server_cursor
      ~expected_checksum
      ~expected_rows
  =
  if Filename.is_relative path || not (is_regular_single_link path)
  then Error Types.Invalid_snapshot_path
  else if expected_rows < 0
  then Error Types.Invalid_expected_rows
  else (
    match inspection.presence with
    | Types.Available _ -> Error Types.Mirror_exists
    | Types.Absent _ ->
      let active_directory = Filename.dirname inspection.location.database_path in
      if Sys.file_exists active_directory
      then Error Types.Stale_snapshot_inspection
      else (
        let root = Filename.dirname active_directory in
        if not (ensure_directory root)
        then Error (Types.Snapshot_state_error Types.Snapshot_root_unavailable)
        else (
          match
            Mirror.stage
              ~root
              ~graph_id:inspection.location.graph_id
              ~snapshot_path:path
              ~expected_rows
          with
          | Error message -> Error (Types.Snapshot_parse_error message)
          | Ok staging ->
            let database = Mirror.database staging in
            let checksum_matches =
              match expected_checksum with
              | None -> true
              | Some expected ->
                let digest =
                  Authoritative_checksum.recompute
                    ~e2ee:(Authoritative_checksum.graph_e2ee database)
                    database
                in
                String.equal (checksum_value expected) digest
            in
            if not checksum_matches
            then (
              Mirror.cancel staging;
              Error (Types.Snapshot_parse_error "snapshot checksum mismatch"))
            else
              Ok
                { snapshot_dependencies = dependencies
                ; snapshot_inspection = inspection
                ; snapshot_cursor = applied_server_cursor
                ; snapshot_staging = staging
                ; snapshot_remaining_protected_datoms = protected_snapshot_datoms database
                ; snapshot_current_protected_datoms = []
                ; snapshot_activation = Snapshot_activation.initial () |> Result.get_ok
                })))
;;

let dispatch_snapshot_activation preparation event =
  let transition = Snapshot_activation.step preparation.snapshot_activation event in
  preparation.snapshot_activation <- transition.next;
  transition.effects
;;

let run_snapshot_effect preparation f =
  match f () with
  | result -> result
  | exception exn ->
    let backtrace = Printexc.get_raw_backtrace () in
    ignore (dispatch_snapshot_activation preparation Snapshot_activation.Effect_interrupted);
    Printexc.raise_with_backtrace exn backtrace
;;

let snapshot_crypto_id (Snapshot_activation.Crypto_generation generation) index =
  token
    Types.Crypto_item_id.of_string
    (Printf.sprintf "crypto-item:v1:snapshot:%d:%d" generation index)
;;

let scan_snapshot_batch ~maximum sequence =
  let rec take bytes reversed sequence =
    match sequence () with
    | Seq.Nil -> Ok (List.rev reversed, Seq.empty)
    | Seq.Cons (datom, rest) ->
      let value =
        match datom.Datascript.v with
        | Datascript.String value -> value
        | _ -> assert false
      in
      let next = bytes + String.length value in
      if next > maximum
      then
        if reversed = []
        then Error Types.Snapshot_limit_exceeded
        else Ok (List.rev reversed, fun () -> Seq.Cons (datom, rest))
      else take next (datom :: reversed) rest
  in
  take 0 [] sequence
;;

let next_snapshot_unprotection_batch preparation =
  let open Snapshot_activation in
  match dispatch_snapshot_activation preparation Request_batch with
  | [] -> Ok None
  | [ Reject error ] -> Error error
  | [ Scan_batch cursor ] ->
    let maximum = preparation.snapshot_dependencies.limits.wire_batch_max_bytes in
    let scanned =
      run_snapshot_effect preparation (fun () ->
        scan_snapshot_batch ~maximum preparation.snapshot_remaining_protected_datoms
        |> Result.map (fun (datoms, remaining) ->
          let request =
            match datoms with
            | [] -> None
            | _ ->
              let items =
                List.mapi
                  (fun offset datom ->
                     let value =
                       match datom.Datascript.v with
                       | Datascript.String value -> value
                       | _ -> assert false
                     in
                     snapshot_crypto_id cursor.generation (cursor.next_item + offset), value)
                  datoms
              in
              Some
                { unprotection_owner = Snapshot_unprotection (preparation, cursor.generation)
                ; unprotection_limit_bytes = maximum
                ; unprotection_items = items
                ; unprotection_consumed = false
                }
          in
          datoms, remaining, request))
    in
    let completion = Result.map (fun (datoms, _, _) -> List.length datoms) scanned in
    (match dispatch_snapshot_activation preparation (Scan_finished completion), scanned with
     | [ Reject error ], Error _ -> Error error
     | [], Ok (datoms, remaining, request) ->
       preparation.snapshot_remaining_protected_datoms <- remaining;
       preparation.snapshot_current_protected_datoms <- datoms;
       Ok request
     | _ -> assert false)
  | _ -> assert false
;;

let discard_snapshot_staging preparation =
  preparation.snapshot_current_protected_datoms <- [];
  preparation.snapshot_remaining_protected_datoms <- Seq.empty;
  Mirror.cancel preparation.snapshot_staging
;;

let supply_snapshot_unprotection_batch preparation ~request ~plaintexts =
  let open Snapshot_activation in
  let generation =
    match request.unprotection_owner with
    | Snapshot_unprotection (owner, generation) when owner == preparation -> Some generation
    | Snapshot_unprotection _ | Authoritative_unprotection _ -> None
  in
  match dispatch_snapshot_activation preparation (Supply_plaintexts generation) with
  | [ Reject error ] -> Error error
  | [ Stage_plaintexts ] ->
    let result =
      run_snapshot_effect preparation (fun () ->
        match
          Crypto_bridge.validate_results
            ~maximum_value_bytes:request.unprotection_limit_bytes
            ~expected:request.unprotection_items
            ~actual:plaintexts
        with
        | Error error -> Error (Invalid_result error)
        | Ok () ->
          let replacements =
            List.combine preparation.snapshot_current_protected_datoms (List.map snd plaintexts)
          in
          Mirror.stage_plaintexts preparation.snapshot_staging replacements
          |> Result.map_error (fun message -> Staging_failed message))
    in
    (match dispatch_snapshot_activation preparation (Plaintexts_finished result) with
     | [] ->
       preparation.snapshot_current_protected_datoms <- [];
       Ok ()
     | [ Reject error ] -> Error error
     | [ Discard_staging; Reject error ] ->
       discard_snapshot_staging preparation;
       Error error
     | _ -> assert false)
  | _ -> assert false
;;

let persist_snapshot_activation preparation =
  try
    let staged_database = Mirror.database preparation.snapshot_staging in
    let database =
      (if Authoritative_checksum.graph_e2ee staged_database
       then Mirror.apply_staged_plaintexts preparation.snapshot_staging
       else Ok staged_database)
      |> Result.map_error (fun message -> Types.Snapshot_parse_error message)
    in
    Result.bind database (fun database ->
      let digest =
        Authoritative_checksum.recompute
          ~e2ee:(Authoritative_checksum.graph_e2ee database)
          database
      in
      let metadata =
        Logseq_db_types.Sync_checkpoint.create
          ~graph_id:preparation.snapshot_inspection.location.graph_id
          ~schema:(Mirror.schema preparation.snapshot_staging)
          ~applied_server_t:preparation.snapshot_cursor
          ~checksum:digest
        |> Result.map_error (fun message ->
          let reason = match message with
            | "sync schema version must be non-negative" -> `Schema_negative
            | "sync checksum must be 16 lowercase hexadecimal characters" -> `Checksum_invalid
            | _ -> `Unknown in
          Types.Snapshot_state_error (Types.Snapshot_checkpoint_invalid reason))
      in
      Result.bind metadata (fun metadata ->
        match Mirror.persist preparation.snapshot_staging database metadata with
        | Error message -> Error (Types.Snapshot_commit_persistence_failed message)
        | Ok () ->
          Ok
            { Snapshot_activation.graph_id = metadata.graph_id
            ; checksum = Types.Checksum.of_string ("checksum:v1:" ^ digest) |> Result.to_option
            }))
  with
  | exn -> Error (Types.Snapshot_parse_error (Printexc.to_string exn))
;;

let publish_snapshot_activation preparation (receipt : Snapshot_activation.persistence_receipt) =
  let open Snapshot_activation in
  let location = preparation.snapshot_inspection.location in
  let active = Filename.dirname location.database_path in
  let publication =
    run_snapshot_effect preparation (fun () ->
      if Sys.file_exists active
      then Error Types.Snapshot_commit_stale
      else
        try
          Mirror.activate preparation.snapshot_staging ~active_directory:active
          |> Result.map_error (fun message -> Types.Snapshot_commit_persistence_failed message)
        with
        | exn -> Error (Types.Snapshot_commit_persistence_failed (Printexc.to_string exn)))
  in
  match dispatch_snapshot_activation preparation (Publication_finished publication) with
  | [ Reject error ] -> Error error
  | [] ->
    (try
       let generation = mirror_generation_for_path location.database_path in
       Ok
         { location
         ; presence =
             Types.Available
               { generation
               ; graph_uuid = receipt.graph_id
               ; checkpoint = preparation.snapshot_cursor
               ; checksum = receipt.checksum
               }
         }
     with
     | exn -> Error (Types.Snapshot_commit_persistence_failed (Printexc.to_string exn)))
  | _ -> assert false
;;

let commit_snapshot_activation preparation =
  let open Snapshot_activation in
  let rec interpret = function
    | [ Reject error ] -> Error error
    | [ Publish_mirror receipt ] -> publish_snapshot_activation preparation receipt
    | [ Persist_mirror ] ->
      let persisted = persist_snapshot_activation preparation in
      interpret (dispatch_snapshot_activation preparation (Persistence_finished persisted))
    | _ -> assert false
  in
  interpret (dispatch_snapshot_activation preparation Commit)
;;

let cancel_snapshot_activation preparation =
  match dispatch_snapshot_activation preparation Snapshot_activation.Cancel with
  | [] -> ()
  | [ Discard_staging ] -> discard_snapshot_staging preparation
  | _ -> assert false
;;

let rec remove_mirror_tree path =
  match Unix.lstat path with
  | { st_kind = Unix.S_DIR; _ } ->
    Sys.readdir path
    |> Array.iter (fun name -> remove_mirror_tree (Filename.concat path name));
    Unix.rmdir path
  | _ -> Unix.unlink path
;;

let sync_deletion_directory directory =
  let fd = Unix.openfile directory [ Unix.O_RDONLY ] 0 in
  Fun.protect ~finally:(fun () -> Unix.close fd) (fun () -> Unix.fsync fd)
;;

let directory_stat path =
  let stat = Unix.lstat path in
  if stat.st_kind <> Unix.S_DIR then failwith "Local copy path is not a physical directory";
  stat
;;

let same_directory path expected =
  let actual = directory_stat path in
  actual.st_dev = expected.Unix.st_dev && actual.st_ino = expected.st_ino
;;

let deletion_ancestors (location : durable_mirror_location) =
  let mirrors = Filename.dirname (Filename.dirname location.database_path) in
  let worker = Filename.dirname mirrors in
  List.map (fun path -> path, directory_stat path) [Filename.dirname worker; worker; mirrors]
;;

let validate_deletion_ancestors ancestors =
  List.iter (fun (path, expected) ->
    if not (same_directory path expected) then failwith "Local copy parent directory changed") ancestors
;;

let validate_deletion_lease directory =
  List.iter (fun suffix ->
    let path = Filename.concat directory (".logseq-overlay-owner.sqlite" ^ suffix) in
    match Unix.lstat path with
    | { st_kind = Unix.S_REG; st_nlink = 1; _ } -> ()
    | _ -> failwith "Local copy lease path is unsafe"
    | exception Unix.Unix_error (Unix.ENOENT, _, _) -> ()) [""; "-journal"; "-wal"; "-shm"]
;;

let directory_generation_as ~identity_path directory =
  let stat = directory_stat directory in
  let lease = Unix.lstat (Filename.concat directory ".logseq-overlay-owner.sqlite") in
  if lease.st_kind <> Unix.S_REG || lease.st_nlink <> 1 then failwith "Local copy lease path is unsafe";
  (* The held lease inode cannot be reused while this preparation is alive. Its
     identity fences directory-inode reuse without a new persisted marker. *)
  mirror_generation (Digestif.SHA256.digest_string
    (Printf.sprintf "directory:%s:%d:%d:%d:%d" identity_path stat.st_dev stat.st_ino lease.st_dev lease.st_ino)
    |> Digestif.SHA256.to_hex)
;;

let mirror_deletion_directory (location : durable_mirror_location) =
  Filename.concat
    (Filename.concat (Filename.dirname (Filename.dirname location.database_path)) ".mirror-deletions")
    (Graph.Uuid.to_string location.graph_id)
;;

let validate_retirement_directories (location : durable_mirror_location) =
  let root = mirror_deletion_directory location in
  List.iter (fun path ->
    match directory_stat path with
    | _ -> ()
    | exception Unix.Unix_error (Unix.ENOENT, _, _) -> ())
    [Filename.dirname root; root; Filename.concat root "states"; Filename.concat root "pending"]
;;

let rec ensure_retirement_directory path =
  match directory_stat path with
  | _ -> ()
  | exception Unix.Unix_error (Unix.ENOENT, _, _) ->
    ensure_retirement_directory (Filename.dirname path);
    Unix.mkdir path 0o700;
    sync_deletion_directory (Filename.dirname path)
;;

let mirror_deletion_paths (location : durable_mirror_location) retirement =
  let root = mirror_deletion_directory location in
  let id = retirement_id_to_string retirement in
  ( root
  , Filename.concat (Filename.concat root "states") (id ^ ".json")
  , Filename.concat (Filename.concat root "pending") (id ^ ".data") )
;;

let write_deletion_receipt path (result : Types.mirror_delete) committed =
  let data = Yojson.Safe.to_string (`Assoc
    [ "version", `Int 2
    ; "graph", Graph.Uuid.to_yojson (Option.get result.graph_uuid)
    ; "retirement", `String (Filename.chop_suffix (Filename.basename path) ".json")
          ; ( "previous"
            , `String (Types.Mirror_generation.to_string result.previous_generation) )
    ; "absent", `String (Types.Mirror_generation.to_string result.absent_generation)
    ; "committed", `Bool committed ]) in
  let temporary, output = Filename.open_temp_file ~temp_dir:(Filename.dirname path) ".retirement-" ".part" in
  Fun.protect ~finally:(fun () -> close_out_noerr output;
    if Sys.file_exists temporary then Sys.remove temporary) (fun () ->
    output_string output data; flush output;
    Unix.fsync (Unix.descr_of_out_channel output); close_out output;
    Unix.rename temporary path;
    sync_deletion_directory (Filename.dirname path))
;;

let read_deletion_receipt (location : durable_mirror_location) receipt_path =
  let open Yojson.Safe.Util in
  if
    (not (is_regular_single_link receipt_path)) || (Unix.stat receipt_path).st_size > 4096
  then failwith "invalid retirement receipt";
  let json = Yojson.Safe.from_file receipt_path in
  let version = json |> member "version" |> to_int in
  if version <> 1 && version <> 2 then failwith "unsupported retirement receipt";
  if json |> member "graph" |> to_string <> Graph.Uuid.to_string location.graph_id
     || json |> member "retirement" |> to_string <> Filename.chop_suffix (Filename.basename receipt_path) ".json"
  then failwith "retirement receipt identity mismatch";
  let generation name = json |> member name |> to_string
    |> Types.Mirror_generation.of_string |> Result.get_ok in
  ({ Types.graph_uuid = Some location.graph_id
   ; previous_generation = generation "previous"; absent_generation = generation "absent" },
   json |> member "committed" |> to_bool, version)
;;

let confirm_deletion_receipt ~graph_directory ~data ~receipt result =
  sync_deletion_directory (Filename.dirname data);
  sync_deletion_directory (Filename.dirname graph_directory);
  write_deletion_receipt receipt result true
;;

let collect_retired_mirrors (location : durable_mirror_location) =
  ignore (deletion_ancestors location);
  validate_retirement_directories location;
  let root = Filename.concat (mirror_deletion_directory location) "pending" in
  if Sys.file_exists root then
    Sys.readdir root |> Array.iter (fun name ->
      if Filename.check_suffix name ".data"
      then (
        try
          let id = String.sub name 0 (String.length name - 5) |> retirement_id_of_string |> Result.get_ok in
          let _, receipt, data = mirror_deletion_paths location id in
          let _, committed, _ = read_deletion_receipt location receipt in
          if committed && Sys.file_exists data then (
            ignore (directory_stat data);
            validate_deletion_lease data;
            match Ownership.acquire ~graph_directory:data with
            | Error Ownership.Already_owned -> ()
            | Error (Ownership.Unavailable _) ->
              report_warning "journal: phase=cleanup operation=collectRetiredMirrors code=ownershipUnavailable\n"
            | Ok owner -> Fun.protect ~finally:(fun () -> ignore (Ownership.release owner))
                (fun () -> remove_mirror_tree data; sync_deletion_directory root))
        with
        | _ -> report_warning "journal: phase=cleanup operation=collectRetiredMirrors code=collectionPending\n"))
;;

let prepare_mirror_deletion ~application_support_directory ~graph_id ~retirement =
  let ( let* ) = Result.bind in
  let* location = durable_mirror_location ~application_support_directory ~graph_id
    |> Result.map_error (fun _ -> Types.Mirror_delete_failed "Invalid local copy directory") in
  try
    let ancestors = deletion_ancestors location in
    validate_retirement_directories location;
    let _root, receipt, data = mirror_deletion_paths location retirement in
    let graph_directory = Filename.dirname location.database_path in
    let exists path = match Unix.lstat path with
      | _ -> true
      | exception Unix.Unix_error (Unix.ENOENT, _, _) -> false in
    let read_existing () = if exists receipt then Some (read_deletion_receipt location receipt) else None in
    let existing = read_existing () in
    let preparation ?ownership config generation =
      ( { deletion_location = location
        ; deletion_ancestors = ancestors
        ; deletion_retirement = retirement
        ; deletion_ownership = ownership
        ; deletion_state = Mirror_deletion.initial config |> Result.get_ok
        }
      , generation )
    in
    match existing with
    | Some (result, committed, version) when committed || exists data ->
      let persist_commit () =
        confirm_deletion_receipt ~graph_directory ~data ~receipt result;
        Ok (preparation (Recovered result) result.previous_generation) in
      if committed then persist_commit () else (
        let observed = directory_stat data in
        validate_deletion_lease data;
        match Ownership.acquire ~graph_directory:data with
        | Error Ownership.Already_owned -> Error Types.Mirror_delete_busy
        | Error (Unavailable message) -> Error (Types.Mirror_delete_failed message)
        | Ok owner -> Fun.protect ~finally:(fun () -> ignore (Ownership.release owner)) (fun () ->
          validate_deletion_ancestors ancestors;
          validate_retirement_directories location;
               if (not (same_directory data observed)) || read_existing () <> existing
          then failwith "retired mirror changed while acquiring ownership";
          if version = 2 && not (Types.Mirror_generation.equal result.previous_generation
            (directory_generation_as ~identity_path:graph_directory data))
          then failwith "retired mirror identity mismatch";
          persist_commit ()))
    | Some (old, false, 1) when not (exists graph_directory) ->
      validate_deletion_ancestors ancestors;
      if exists data || read_existing () <> existing
      then Error Types.Mirror_delete_stale
      else Ok (preparation (Legacy_cancelled Released) old.previous_generation)
    | _ ->
      let observed = directory_stat graph_directory in
      validate_deletion_lease graph_directory;
      (match Ownership.acquire ~graph_directory with
       | Error Ownership.Already_owned -> Error Types.Mirror_delete_busy
       | Error (Unavailable message) -> Error (Types.Mirror_delete_failed message)
       | Ok owner ->
         let fail error =
           ignore (Ownership.release owner);
           Error error
         in
         (try
           validate_deletion_ancestors ancestors;
            if
              (not (same_directory graph_directory observed))
              || exists data
              || read_existing () <> existing
            then fail Types.Mirror_delete_stale
            else (
           let generation = directory_generation_as ~identity_path:graph_directory graph_directory in
           let result = { Types.graph_uuid = Some graph_id; previous_generation = generation
                ; absent_generation = absent_mirror_generation location.database_path
                }
              in
              match existing with
            | Some (old, false, 1) ->
              Ok (preparation ~ownership:owner (Legacy_cancelled Held) old.previous_generation)
            | Some (old, _, _) when not (Types.Mirror_generation.equal old.previous_generation generation) ->
              fail Types.Mirror_delete_stale
            | _ ->
              ensure_retirement_directory (Filename.dirname receipt);
              ensure_retirement_directory (Filename.dirname data);
              write_deletion_receipt receipt result false;
              Ok (preparation ~ownership:owner (Canonical generation) generation))
          with
          | exn -> fail (Types.Mirror_delete_failed (Printexc.to_string exn))))
  with
  | Unix.Unix_error (Unix.ENOENT, _, _) -> Error Types.Mirror_delete_stale
  | exn -> Error (Types.Mirror_delete_failed (Printexc.to_string exn))
;;

let mirror_deletion_committed preparation = Mirror_deletion.is_durable preparation.deletion_state

let validate_mirror_deletion_paths preparation =
  validate_deletion_ancestors preparation.deletion_ancestors;
  validate_retirement_directories preparation.deletion_location
;;

let read_committed_mirror_deletion preparation =
  let location = preparation.deletion_location in
  let _, receipt, _ = mirror_deletion_paths location preparation.deletion_retirement in
  try
    validate_mirror_deletion_paths preparation;
    let result, committed, _ = read_deletion_receipt location receipt in
    if committed then Some result else None
  with
  | _ -> None
;;

let warn_mirror_confirmation_pending () =
  report_warning "journal: phase=retirement operation=confirmMirrorRetirement code=confirmationPending\n"
;;

let rec run_mirror_deletion preparation event =
  let { Mirror_deletion.next; effects } = Mirror_deletion.step preparation.deletion_state event in
  preparation.deletion_state <- next;
  let continue event = run_mirror_deletion preparation event in
  let location = preparation.deletion_location in
  let graph_directory = Filename.dirname location.database_path in
  let retirement_paths () = mirror_deletion_paths location preparation.deletion_retirement in
  let release () =
    match preparation.deletion_ownership with
    | None -> Ok ()
    | Some owner -> Ownership.release owner
  in
  List.find_map (function
    | Mirror_deletion.Check_canonical ->
      let observed =
        try
          validate_mirror_deletion_paths preparation;
          validate_deletion_lease graph_directory;
          Some (directory_generation_as ~identity_path:graph_directory graph_directory)
        with
        | _ -> None
      in
      continue (Canonical_checked observed)
    | Rename_canonical ->
      let _, receipt, data = retirement_paths () in
      let renamed =
        try
          if Sys.file_exists data then failwith "retirement destination is occupied";
          let result, _, _ = read_deletion_receipt location receipt in
          Unix.rename graph_directory data;
          Ok result
        with
        | exn -> Error (Types.Mirror_delete_failed (Printexc.to_string exn))
      in
      continue (Rename_finished renamed)
    | Confirm (result, origin) ->
      let _, receipt, data = retirement_paths () in
      let confirmed =
        try
          if origin = `Replay then validate_mirror_deletion_paths preparation;
          confirm_deletion_receipt ~graph_directory ~data ~receipt result;
          true
        with
        | _ -> false
      in
      continue (Confirmation_finished confirmed)
    | Release_lease `Checked ->
      let released =
        match release () with
        | result -> result
        | exception exn ->
          ignore (continue (Release_finished (Error (Printexc.to_string exn))));
          raise exn
      in
      if Result.is_ok released then preparation.deletion_ownership <- None;
      continue (Release_finished released)
    | Release_lease `Best_effort ->
      (try ignore (release ()) with _ -> ());
      preparation.deletion_ownership <- None;
      None
    | Collect_retired ->
      (try collect_retired_mirrors location with _ -> warn_mirror_confirmation_pending ());
      None
    | Warn_confirmation_pending ->
      warn_mirror_confirmation_pending ();
      None
    | (Commit_result _ | Cancel_result _) as reply -> Some reply)
    effects
;;

let cancel_mirror_deletion_checked preparation =
  match run_mirror_deletion preparation Cancel_requested with
  | Some (Cancel_result result) -> result
  | _ -> failwith "mirror deletion did not return a cancellation result"
;;

let cancel_mirror_deletion preparation = ignore (cancel_mirror_deletion_checked preparation)
;;

let commit_mirror_deletion preparation =
  let committed = read_committed_mirror_deletion preparation in
  match run_mirror_deletion preparation (Commit_requested committed) with
  | Some (Commit_result result) -> result
  | _ -> failwith "mirror deletion did not return a commit result"
;;

let validate_receipts sqlite =
  let scan query decode =
    let count = ref 0 in
    let error = ref None in
    let rc =
      Sqlite3.exec sqlite query ~cb:(fun row _ ->
        match !error with
        | Some _ -> ()
        | None ->
          (match row.(0), row.(1) with
           | Some key, Some source ->
             (match decode (key, source) with
              | Ok _ -> incr count
              | Error message -> error := Some message)
           | _ -> error := Some "invalid durable receipt row"))
    in
    if not (Sqlite3.Rc.is_success rc)
    then Error (Sqlite3.errmsg sqlite)
    else (
      match !error with
      | Some message -> Error message
      | None -> Ok !count)
  in
  let ( let* ) = Result.bind in
  let* mutations =
    scan
      "SELECT receipt_key, receipt FROM overlay_mutation_receipts"
      (Persistence_receipt_v1.decode_mutation
         ~startup_generation
         ~projection_revision:(projection_revision 0))
  in
  let* terminals =
    scan
      "SELECT batch_key, receipt FROM overlay_terminal_batch_receipts"
      Persistence_receipt_v1.decode_terminal_batch
  in
  Ok (mutations, terminals)
;;

let collect_garbage inspection =
  match inspection.presence with
  | Types.Absent _ -> Error Types.Garbage_collection_stale
  | Available { generation = expected; _ } ->
    (match inspect_durable_mirror inspection.location with
     | Error _ | Ok { presence = Absent _; _ } -> Error Types.Garbage_collection_stale
     | Ok { presence = Available { generation = current; _ }; _ }
       when not (Types.Mirror_generation.equal expected current) ->
       Error Types.Garbage_collection_stale
     | Ok { presence = Available _; _ } ->
       let graph_directory = Filename.dirname inspection.location.database_path in
       (match Ownership.acquire ~graph_directory with
        | Error Ownership.Already_owned -> Error Types.Garbage_collection_busy
        | Error (Unavailable message) -> Error (Types.Garbage_collection_failed message)
        | Ok ownership ->
          let sqlite =
            Sqlite3.db_open ~mode:`NO_CREATE inspection.location.database_path
          in
          Fun.protect
            ~finally:(fun () ->
              (if not (Sqlite3.db_close sqlite) then report_warning "journal: phase=cleanup operation=closeSqlite scope=temporaryStorageHandle code=closePending recovery=reopen\n" );
              ignore (Ownership.release ownership))
            (fun () ->
               match
                 Result.bind
                   (Logseq_db_storage.Mutation_receipt_store.initialize_database sqlite)
                   (fun () -> validate_receipts sqlite)
               with
               | Error message -> Error (Types.Garbage_collection_failed message)
               | Ok (retained_mutation_receipts, retained_terminal_batch_receipts) ->
                 Ok
                   { Types.mirror_generation = expected
                   ; reclaimed_bytes = 0L
                   ; retained_mutation_receipts
                   ; retained_terminal_batch_receipts
                   })))
;;

let page_kind_of_datoms database datoms =
  let built_in =
    Option.bind (one_in_datoms datoms "logseq.property/built-in?") bool_of_value
    |> Option.value ~default:false
  in
  if built_in
  then Graph.Built_in_page
  else (
    match Option.bind (one_in_datoms datoms "block/journal-day") int_of_value with
    | Some journal_day -> Graph.Journal_page { journal_day }
    | None ->
      let tag_idents =
        referenced_entities_in_datoms datoms "block/tags"
        |> List.filter_map (fun entity ->
          Option.bind (one database entity "db/ident") ident_of_value)
      in
      if List.mem "logseq.class/Property" tag_idents
      then Graph.Property_page
      else if List.mem "logseq.class/Tag" tag_idents
      then Graph.Class_page
      else (
        let hidden =
          Option.bind (one_in_datoms datoms "logseq.property/hide?") bool_of_value
          |> Option.value ~default:false
        in
        if hidden then Graph.Hidden_page else Graph.Ordinary_page))
;;

let tagged_uuids_of_datoms database datoms =
  referenced_entities_in_datoms datoms "block/tags"
  |> List.filter_map (fun entity ->
    Option.bind (one database entity "block/uuid") uuid_of_value)
  |> List.sort_uniq Graph.Uuid.compare
;;

let property_type_of_name = function
  | "default" -> Graph.Default
  | "number" -> Number
  | "date" -> Date
  | "datetime" -> Datetime
  | "checkbox" -> Checkbox
  | "url" -> Url
  | "node" -> Node
  | "asset" -> Asset
  | "keyword" -> Keyword
  | "map" -> Map
  | "collection" -> Collection
  | "any" -> Any
  | "entity" -> Entity
  | "class" -> Class
  | "page" -> Page
  | "property" -> Property
  | "string" -> String
  | "json" -> Json
  | "raw-number" -> Raw_number
  | _ -> Default
;;

let property_type database entity =
  match Option.bind (one database entity "logseq.property/type") ident_of_value with
  | Some name -> property_type_of_name name
  | None -> Graph.Default
;;

let property_cardinality database entity ident =
  match Option.bind (one database entity "db/cardinality") ident_of_value with
  | Some "db.cardinality/many" -> Graph.Many
  | Some "db.cardinality/one" -> One
  | Some _ | None ->
    (match List.assoc_opt ident (Datascript.schema database) with
     | Some attribute when attribute.Datascript.cardinality = Datascript.Many ->
       Graph.Many
     | Some _ | None -> One)
;;

let bool_attribute database entity attribute =
  Option.bind (one database entity attribute) bool_of_value |> Option.value ~default:false
;;

let rec all_options = function
  | [] -> Some []
  | None :: _ -> None
  | Some value :: rest -> Option.map (fun rest -> value :: rest) (all_options rest)
;;

let rec internal_property_value ?uuid_of_ref database = function
  | Datascript.Nil -> Some Graph.Internal_null
  | Bool value -> Some (Internal_bool value)
  | Int64 value -> Some (Internal_number (Int64.to_string value))
  | Float value -> Some (Internal_number (string_of_float value))
  | String value | Symbol value -> Some (Internal_string value)
  | Keyword value -> Some (Internal_keyword value)
  | Uuid value ->
    Graph.Uuid.of_string value
    |> Result.to_option
    |> Option.map (fun uuid -> Graph.Internal_uuid uuid)
  | Ref entity ->
    (Option.value uuid_of_ref ~default:(uuid_of_entity database)) entity
    |> Option.map (fun uuid -> Graph.Internal_uuid uuid)
  | List values | Vector values | Set values ->
    values
    |> List.map (internal_property_value ?uuid_of_ref database)
    |> all_options
    |> Option.map (fun values -> Graph.Internal_list values)
  | Map entries ->
    entries
    |> List.map (fun (key, value) ->
      Option.bind (internal_property_value ?uuid_of_ref database key) (fun key ->
        Option.map
          (fun value -> key, value)
          (internal_property_value ?uuid_of_ref database value)))
    |> all_options
    |> Option.map (fun entries -> Graph.Internal_map entries)
  | Instant value -> Some (Graph.Internal_number (Int64.to_string value))
  | Regex value -> Some (Graph.Internal_string value)
  | Tuple values ->
    values
    |> List.map (Option.value ~default:Datascript.Nil)
    |> fun values ->
    internal_property_value ?uuid_of_ref database (Datascript.Vector values)
  | TxRef | Ref_to _ -> None
;;

let ident_or_uuid ?uuid_of_ref database entity =
  match Option.bind (one database entity "db/ident") ident_of_value with
  | Some ident -> Some ident
  | None ->
    (Option.value uuid_of_ref ~default:(uuid_of_entity database)) entity
    |> Option.map Graph.Uuid.to_string
;;

let property_value ?uuid_of_ref database property_type value =
  let uuid_of_ref =
    Option.value uuid_of_ref ~default:(fun entity ->
      Option.bind (one database entity "block/uuid") uuid_of_value)
  in
  match property_type, value with
  | Graph.Default, Datascript.String value -> Some (Graph.Default_value value)
  | Url, String value -> Some (Url_value value)
  | String, String value -> Some (String_value value)
  | Json, String value -> Some (Json_value value)
  | Number, String value -> Some (Number_value value)
  | Raw_number, String value -> Some (Raw_number_value value)
  | Number, Int64 value -> Some (Number_value (Int64.to_string value))
  | Number, Float value -> Some (Number_value (string_of_float value))
  | Raw_number, Int64 value -> Some (Raw_number_value (Int64.to_string value))
  | Raw_number, Float value -> Some (Raw_number_value (string_of_float value))
  | Date, Int64 journal_day ->
    Option.map
      (fun journal_day -> Graph.Date_value { journal_day })
      (Datascript.Util.int64_to_int journal_day)
  | Datetime, Int64 unix_ms -> Some (Datetime_value { unix_ms })
  | Checkbox, Bool value -> Some (Checkbox_value value)
  | Keyword, Keyword value -> Some (Keyword_value value)
  | Node, Ref entity ->
    Option.map (fun uuid -> Graph.Node_value uuid) (uuid_of_ref entity)
  | Asset, Ref entity ->
    Option.map (fun uuid -> Graph.Asset_value uuid) (uuid_of_ref entity)
  | Entity, Ref entity ->
    Option.map (fun uuid -> Graph.Entity_value uuid) (uuid_of_ref entity)
  | Class, Ref entity ->
    Option.map (fun uuid -> Graph.Class_value uuid) (uuid_of_ref entity)
  | Page, Ref entity ->
    Option.map (fun uuid -> Graph.Page_value uuid) (uuid_of_ref entity)
  | Property, Ref entity ->
    Option.map
      (fun ident -> Graph.Property_value ident)
      (ident_or_uuid ~uuid_of_ref database entity)
  | Map, value ->
    (match internal_property_value ~uuid_of_ref database value with
     | Some (Graph.Internal_map entries) -> Some (Graph.Map_value entries)
     | Some _ | None -> None)
  | Collection, value ->
    (match internal_property_value ~uuid_of_ref database value with
     | Some (Graph.Internal_list values) -> Some (Graph.Collection_value values)
     | Some value -> Some (Graph.Collection_value [ value ])
     | None -> None)
  | Any, value ->
    Option.map
      (fun value -> Graph.Any_value value)
      (internal_property_value ~uuid_of_ref database value)
  | Default, Ref entity ->
    Option.map
      (fun value -> Graph.Default_value value)
      (ident_or_uuid ~uuid_of_ref database entity)
  | _, value ->
    Option.map
      (fun value -> Graph.Any_value value)
      (internal_property_value ~uuid_of_ref database value)
;;

let property_definition_for_entity database property_class ident property_entity =
  if entity_has_ref database property_entity "block/tags" property_class
  then (
    match
      ( Option.bind (one database property_entity "block/uuid") uuid_of_value
      , Option.bind (one database property_entity "block/title") string_of_value )
    with
    | Some uuid, Some title ->
      let property_type = property_type database property_entity in
      Some
        Graph.
          { ident
          ; uuid
          ; title
          ; schema =
              { property_type
              ; cardinality = property_cardinality database property_entity ident
              ; hidden = bool_attribute database property_entity "logseq.property/hide?"
              ; public = bool_attribute database property_entity "logseq.property/public?"
              }
          ; values = []
          ; values_truncated = false
          }
    | _ -> None)
  else None
;;

let property_definition_with_class database property_class ident =
  Option.bind
    (entity_of_ident database ident)
    (property_definition_for_entity database property_class ident)
;;

let property_summary_from_definition
      ?uuid_of_ref
      database
      (definition : Graph.property_summary)
      values
  =
  let values =
    List.filter_map
      (fun value ->
         if definition.ident = "logseq.property/status"
         then (
           match value with
           | Datascript.Ref entity ->
             let uuid =
               (Option.value uuid_of_ref ~default:(uuid_of_entity database)) entity
             in
             Some
               (Graph.Default_value
                  (Option.fold
                     ~none:("unresolved-status-entity:" ^ string_of_int entity)
                     ~some:Graph.Uuid.to_string
                     uuid))
           | _ ->
             property_value
               ?uuid_of_ref
               database
               definition.Graph.schema.property_type
               value)
         else
           property_value
             ?uuid_of_ref
             database
             definition.Graph.schema.property_type
             value)
      values
  in
  let maximum_values = 256 in
  { definition with
    Graph.values = List.filteri (fun index _ -> index < maximum_values) values
  ; values_truncated = List.length values > maximum_values
  }
;;

let property_summary_with_class database property_class ident values =
  Option.map
    (fun definition -> property_summary_from_definition database definition values)
    (property_definition_with_class database property_class ident)
;;

let property_summary database ident values =
  Option.bind (entity_of_ident database "logseq.class/Property") (fun property_class ->
    property_summary_with_class database property_class ident values)
;;

let property_summaries_of_datoms_with_class database property_class datoms =
  match property_class with
  | None -> []
  | Some property_class ->
    datoms
    |> List.map (fun (datom : Datascript.datom) -> datom.a)
    |> List.sort_uniq String.compare
    |> List.filter_map (fun ident ->
      property_summary_with_class
        database
        property_class
        ident
        (values_in_datoms datoms ident))
    |> List.sort (fun (left : Graph.property_summary) right ->
      String.compare left.ident right.ident)
;;

type hydration_cache =
  { uuids : (int, Graph.Uuid.t option) Hashtbl.t
  ; page_titles : (int, string) Hashtbl.t
  ; logical_pages : (string, Types.page_record option) Hashtbl.t
  ; authoritative_blocks : (string, Types.block_record option) Hashtbl.t
  ; uuid_entities : (string, int option) Hashtbl.t
  ; block_presence : (string, bool) Hashtbl.t
  ; append_nodes : (string, (Types.append_node * Graph.Uuid.t) Uuid_map.t) Hashtbl.t
  ; insert_orders : (string, string Uuid_map.t) Hashtbl.t
  ; task_tag_targets : (string, unit Uuid_map.t) Hashtbl.t
  ; property_class : int option
  ; property_definitions : (string, Graph.property_summary option) Hashtbl.t
  ; ident_entities : (string, int) Hashtbl.t
  }

let hydration_cache ?(index_idents = true) database =
  let ident_entities = Hashtbl.create 64 in
  if index_idents
  then
    Datascript.datoms database Datascript.Aevt ~a:"db/ident" ()
    |> Seq.iter (fun (datom : Datascript.datom) ->
      match ident_of_value datom.v with
      | Some ident -> Hashtbl.replace ident_entities ident datom.e
      | None -> ());
  { uuids = Hashtbl.create 64
  ; page_titles = Hashtbl.create 8
  ; logical_pages = Hashtbl.create 8
  ; authoritative_blocks = Hashtbl.create 16
  ; uuid_entities = Hashtbl.create 16
  ; block_presence = Hashtbl.create 8
  ; append_nodes = Hashtbl.create 4
  ; insert_orders = Hashtbl.create 4
  ; task_tag_targets = Hashtbl.create 4
  ; property_class =
      (if index_idents
       then Hashtbl.find_opt ident_entities "logseq.class/Property"
       else entity_of_ident database "logseq.class/Property")
  ; property_definitions = Hashtbl.create 16
  ; ident_entities
  }
;;

let memoized table key load =
  match Hashtbl.find_opt table key with
  | Some value -> value
  | None ->
    let value = load () in
    Hashtbl.add table key value;
    value
;;

let cached_uuid_of_entity database cache entity =
  match Hashtbl.find_opt cache.uuids entity with
  | Some uuid -> uuid
  | None ->
    let uuid = uuid_of_entity database entity in
    Hashtbl.add cache.uuids entity uuid;
    uuid
;;

let cached_entity_of_uuid database cache uuid =
  memoized cache.uuid_entities (Graph.Uuid.to_string uuid) (fun () ->
    entity_of_uuid database uuid)
;;

let property_summary_with_cache database cache ident values =
  match cache.property_class with
  | None -> None
  | Some property_class ->
    let definition =
      match Hashtbl.find_opt cache.property_definitions ident with
      | Some definition -> definition
      | None ->
        let definition =
          Option.bind
            (match Hashtbl.find_opt cache.ident_entities ident with
             | Some _ as entity -> entity
             | None -> entity_of_ident database ident)
            (property_definition_for_entity database property_class ident)
        in
        Hashtbl.add cache.property_definitions ident definition;
        definition
    in
    Option.map
      (fun definition ->
         property_summary_from_definition
           ~uuid_of_ref:(cached_uuid_of_entity database cache)
           database
           definition
           values)
      definition
;;

let property_summaries_of_datoms_with_cache database cache datoms =
  datoms
  |> List.map (fun (datom : Datascript.datom) -> datom.a)
  |> List.sort_uniq String.compare
  |> List.filter_map (fun ident ->
    property_summary_with_cache database cache ident (values_in_datoms datoms ident))
  |> List.sort (fun (left : Graph.property_summary) right ->
    String.compare left.ident right.ident)
;;

let rec insert_property_summary (property : Graph.property_summary) = function
  | [] -> [ property ]
  | (head : Graph.property_summary) :: _ as properties
    when String.compare property.ident head.ident <= 0 -> property :: properties
  | head :: rest -> head :: insert_property_summary property rest
;;

let set_property_values ?cache database ident values properties =
  let existing =
    List.find_opt
      (fun (property : Graph.property_summary) -> String.equal property.ident ident)
      properties
  in
  match values with
  | [] ->
    List.filter
      (fun (property : Graph.property_summary) -> not (String.equal property.ident ident))
      properties
  | _ ->
    (match existing with
     | Some definition ->
       let replacement =
         property_summary_from_definition
           ?uuid_of_ref:
             (Option.map (fun cache -> cached_uuid_of_entity database cache) cache)
           database
           definition
           values
       in
       List.map
         (fun (property : Graph.property_summary) ->
            if String.equal property.ident ident then replacement else property)
         properties
     | None ->
       (match cache with
        | Some cache -> property_summary_with_cache database cache ident values
        | None -> property_summary database ident values)
       |> Option.fold ~none:properties ~some:(fun property ->
         insert_property_summary property properties))
;;

let property_value_of_uuid property_type uuid =
  match property_type with
  | Graph.Node -> Graph.Node_value uuid
  | Asset -> Asset_value uuid
  | Entity -> Entity_value uuid
  | Class -> Class_value uuid
  | Page -> Page_value uuid
  | Default -> Default_value (Graph.Uuid.to_string uuid)
  | Any -> Any_value (Internal_uuid uuid)
  | Property -> Property_value (Graph.Uuid.to_string uuid)
  | Collection -> Collection_value [ Internal_uuid uuid ]
  | Number | Date | Datetime | Checkbox | Url | Keyword | Map | String | Json | Raw_number
    -> Any_value (Internal_uuid uuid)
;;

let created_by_ident = "logseq.property/created-by-ref"

let set_uuid_property_values ?cache database ident uuids properties =
  let existing =
    List.find_opt
      (fun (property : Graph.property_summary) -> String.equal property.ident ident)
      properties
  in
  match uuids with
  | [] ->
    List.filter
      (fun (property : Graph.property_summary) -> not (String.equal property.ident ident))
      properties
  | _ ->
    let definition =
      match existing with
      | Some definition -> Some definition
      | None ->
        (match cache with
         | Some cache -> property_summary_with_cache database cache ident []
         | None -> property_summary database ident [])
    in
    (match definition with
     | None -> properties
     | Some definition ->
       let property =
         Graph.
           { definition with
             values =
               List.map (property_value_of_uuid definition.schema.property_type) uuids
           }
       in
       (match existing with
        | Some _ ->
          List.map
            (fun (current : Graph.property_summary) ->
               if String.equal current.ident ident then property else current)
            properties
        | None -> insert_property_summary property properties))
;;

let asset_reference_matches (record : Types.block_record) expected =
  let values =
    List.concat_map
      (fun (p : Graph.property_summary) ->
         if p.ident = "logseq.property/asset" then p.values else [])
      record.block.properties
  in
  match values, expected with
  | [], None -> true
  | [ Graph.Entity_value actual ], Some expected -> Graph.Uuid.equal actual expected
  | _ -> false
;;

let replacement_reference_matches holder asset =
  match asset with
  | None -> true
  | Some (asset : Types.asset_metadata) ->
    (match asset.replace_reference with
     | None -> true
     | Some previous ->
       Option.fold
         ~none:false
         ~some:(fun holder -> asset_reference_matches holder (Some previous))
         holder)
;;

let imported_block_uuids (tree : Types.block_tree) ~parent asset =
  let rec uuids (tree : Types.block_tree) =
    tree.uuid :: List.concat_map uuids tree.children
  in
  match asset with
  | Some (asset : Types.asset_metadata) when Option.is_some asset.replace_reference ->
    List.sort_uniq Graph.Uuid.compare (parent :: uuids tree)
  | _ -> uuids tree
;;

let set_block_field_properties
      ?cache
      database
      (block : Graph.block)
      ~title
      ~updated_at_ms
      ~refs
  =
  block.Graph.properties
  |> set_property_values ?cache database "block/title" [ Datascript.String title ]
  |> set_property_values
       ?cache
       database
       "block/updated-at"
       [ Datascript.Int64 updated_at_ms ]
  |> set_uuid_property_values ?cache database "block/refs" refs
;;

let page_record_of_entity_with_class ?cache database property_class entity =
  let datoms =
    entity_datoms database entity
    |> List.sort_uniq (fun (left : Datascript.datom) right ->
      compare (left.a, left.v) (right.a, right.v))
  in
  match
    ( Option.bind (one_in_datoms datoms "block/uuid") uuid_of_value
    , Option.bind (one_in_datoms datoms "block/name") string_of_value
    , Option.bind (one_in_datoms datoms "block/title") string_of_value )
  with
  | Some uuid, Some name, Some title ->
    let created_at_ms =
      Option.bind (one_in_datoms datoms "block/created-at") int_of_value
      |> Option.value ~default:0
      |> Int64.of_int
    in
    let updated_at_ms =
      Option.bind (one_in_datoms datoms "block/updated-at") int_of_value
      |> Option.value ~default:0
      |> Int64.of_int
    in
    Some
      Types.
        { page =
            Graph.
              { uuid
              ; name
              ; title
              ; kind = page_kind_of_datoms database datoms
              ; created_at_ms
              ; updated_at_ms
              ; tags =
                  (match cache with
                   | None -> tagged_uuids_of_datoms database datoms
                   | Some cache ->
                     referenced_entities_in_datoms datoms "block/tags"
                     |> List.filter_map (cached_uuid_of_entity database cache)
                     |> List.sort_uniq Graph.Uuid.compare)
              ; properties =
                  (match cache with
                   | Some cache ->
                     property_summaries_of_datoms_with_cache database cache datoms
                   | None ->
                     property_summaries_of_datoms_with_class
                       database
                       property_class
                       datoms)
              ; recycled =
                  Option.is_some (one_in_datoms datoms "logseq.property/deleted-at")
              }
        }
  | _ -> None
;;

let page_record_of_entity ?cache database entity =
  page_record_of_entity_with_class
    ?cache
    database
    (match cache with
     | Some cache -> cache.property_class
     | None -> entity_of_ident database "logseq.class/Property")
    entity
;;

let live_tag_entity database class_entity entity =
  entity_has_ref database entity "block/tags" class_entity
  && one database entity "logseq.property/deleted-at" = None
;;

let is_bot_class database class_entity entity =
  live_tag_entity database class_entity entity
  && one database entity "block/name" = Some (Datascript.String "bot")
;;

let live_bot_page_entity database entity =
  one database entity "block/name" <> None
  && one database entity "logseq.property/deleted-at" = None
  && Option.exists
       (fun tag_class ->
          values database entity "block/tags"
          |> List.exists (function
            | Datascript.Ref tag -> is_bot_class database tag_class tag
            | _ -> false))
       (entity_of_ident database "logseq.class/Tag")
;;

let bot_page_exists database uuid =
  Option.exists (live_bot_page_entity database) (entity_of_uuid database uuid)
;;

let append_block_title (node : Types.append_node) =
  match node.bot_page with
  | None -> node.title
  | Some page -> Graph.prepend_page_reference page node.title
;;

let page_of_database ?cache database uuid =
  Option.bind (entity_of_uuid database uuid) (page_record_of_entity ?cache database)
;;

let entity_datoms_for_ids database entities =
  let entities = List.sort_uniq Int.compare entities in
  let result = Hashtbl.create (List.length entities) in
  let add datom =
    let preceding =
      Hashtbl.find_opt result datom.Datascript.e |> Option.value ~default:[]
    in
    Hashtbl.replace result datom.e (datom :: preceding)
  in
  (match entities with
   | [] -> ()
   | first :: _ ->
     let last = List.hd (List.rev entities) in
     if last - first <= List.length entities * 32
     then (
       let wanted = Hashtbl.create (List.length entities) in
       List.iter (fun entity -> Hashtbl.add wanted entity ()) entities;
       let rec consume sequence =
         match sequence () with
         | Seq.Nil -> ()
         | Seq.Cons (datom, rest) ->
           if datom.Datascript.e > last
           then ()
           else (
             if Hashtbl.mem wanted datom.e then add datom;
             consume rest)
       in
       consume (Datascript.seek_datoms database Datascript.Eavt ~e:first ()))
     else List.iter (fun entity -> List.iter add (entity_datoms database entity)) entities);
  Hashtbl.iter
    (fun entity datoms -> Hashtbl.replace result entity (List.rev datoms))
    result;
  result
;;

let status_entity database = function
  | Types.Status_uuid uuid -> entity_of_uuid database uuid
  | Legacy_status_ident ident -> entity_of_ident database ident
;;

let task_class_ident = "logseq.class/Task"
let todo_status_ident = "logseq.property/status.todo"

let task_class_uuid database =
  Option.bind (entity_of_ident database task_class_ident) (uuid_of_entity database)
;;

let todo_status_uuid database =
  Option.bind (entity_of_ident database todo_status_ident) (uuid_of_entity database)
;;

let initial_task_status database ~task_tag status =
  match status with
  | Some _ as status -> status
  | None when task_tag -> todo_status_uuid database
  | None -> None
;;

let append_task_status database changes_task_tag (node : Types.append_node) =
  initial_task_status database ~task_tag:(changes_task_tag node.uuid) node.task_status
;;

let task_status_of_datoms database datoms =
  match one_in_datoms datoms "logseq.property/status" with
  | Some (Datascript.Ref entity) ->
    Option.map (fun uuid -> Types.Status_uuid uuid) (uuid_of_entity database entity)
  | _ -> None
;;

let task_status_definition database entity =
  let owner = entity_of_ident database "logseq.property/status" in
  let owned =
    match owner with
    | None -> false
    | Some owner ->
      one database entity "logseq.property/created-from-property"
      = Some (Datascript.Ref owner)
      || one database entity "block/closed-value-property" = Some (Datascript.Ref owner)
      || Option.is_some
           (Datascript.find_datom
              database
              Datascript.Eavt
              ~e:owner
              ~a:"logseq.property/closed-values"
              ~v:(Datascript.Ref entity)
              ())
  in
  if
    (not owned)
    || Option.is_some (one database entity "logseq.property/deleted-at")
    || Option.bind (one database entity "db/ident") ident_of_value
       = Some "logseq.property/empty-placeholder"
  then None
  else
    Option.map
      (fun uuid ->
         Graph.
           { uuid
           ; title =
               Option.bind (one database entity "block/title") string_of_value
               |> Option.value ~default:""
           ; ident = Option.bind (one database entity "db/ident") ident_of_value
           ; order =
               Option.bind (one database entity "block/order") string_of_value
               |> Option.value ~default:""
           ; checkbox_state =
               Option.bind
                 (one database entity "logseq.property/choice-checkbox-state")
                 bool_of_value
           })
      (uuid_of_entity database entity)
;;

let cached_page_title database cache entity =
  match Hashtbl.find_opt cache.page_titles entity with
  | Some title -> title
  | None ->
    let title =
      Option.bind (one database entity "block/title") string_of_value
      |> Option.value ~default:""
    in
    Hashtbl.add cache.page_titles entity title;
    title
;;

let block_header database cache field =
  match
    ( Option.bind (field "block/uuid") uuid_of_value
    , Option.bind (field "block/title") string_of_value
    , Option.bind (field "block/parent") reference_of_value
    , Option.bind (field "block/page") reference_of_value
    , Option.bind (field "block/order") string_of_value )
  with
  | Some uuid, Some title, Some parent_entity, Some page_entity, Some order ->
    (match
       ( cached_uuid_of_entity database cache parent_entity
       , cached_uuid_of_entity database cache page_entity )
     with
     | Some parent, Some page -> Some (uuid, title, parent, page, order, page_entity)
     | _ -> None)
  | _ -> None
;;

let reaction_target = "logseq.property.reaction/target"
let reaction_emoji = "logseq.property.reaction/emoji-id"
let created_by_ref = "logseq.property/created-by-ref"

let reaction_summaries database entity =
  let counts = Hashtbl.create 4 in
  Datascript.datoms database Datascript.Avet ~a:reaction_target ~v:(Datascript.Ref entity) ()
  |> Seq.iter (fun (reaction : Datascript.datom) ->
    if one database reaction.e "logseq.property/deleted-at" = None then
      Option.iter (fun emoji ->
        let count = Option.value ~default:0 (Hashtbl.find_opt counts emoji) in
        Hashtbl.replace counts emoji (count + 1))
        (Option.bind (one database reaction.e reaction_emoji) string_of_value));
  Hashtbl.to_seq counts
  |> Seq.map (fun (emoji_id, count) -> Graph.{ emoji_id; count })
  |> List.of_seq
  |> List.sort (fun a b -> String.compare a.Graph.emoji_id b.emoji_id)
;;

let reaction_target_of_datom database (datom : Datascript.datom) =
  match datom.a, datom.v with
  | attribute, Datascript.Ref target when attribute = reaction_target -> Some target
  | attribute, _ when attribute = reaction_emoji || attribute = "logseq.property/deleted-at" ->
    Option.bind (one database datom.e reaction_target) reference_of_value
  | _ -> None
;;

let block_record_of_datoms_with_cache database cache datoms =
  match block_header database cache (one_in_datoms datoms) with
  | None -> None
  | Some (uuid, title, parent, page, order, page_entity) ->
    let created_at_ms =
      Option.bind (one_in_datoms datoms "block/created-at") int_of_value
      |> Option.value ~default:0
      |> Int64.of_int
    in
    let updated_at_ms =
      Option.bind (one_in_datoms datoms "block/updated-at") int_of_value
      |> Option.value ~default:0
      |> Int64.of_int
    in
    let rendered_page_title = cached_page_title database cache page_entity in
    Some
      Types.
        { block =
            Graph.
              { uuid
              ; title
              ; parent
              ; page
              ; order
              ; created_at_ms
              ; updated_at_ms
              ; refs =
                  values_in_datoms datoms "block/refs"
                  |> List.filter_map (fun value ->
                    Option.bind
                      (reference_of_value value)
                      (cached_uuid_of_entity database cache))
                  |> List.sort_uniq Graph.Uuid.compare
              ; tags =
                  values_in_datoms datoms "block/tags"
                  |> List.filter_map (fun value ->
                    Option.bind
                      (reference_of_value value)
                      (cached_uuid_of_entity database cache))
                  |> List.sort_uniq Graph.Uuid.compare
              ; properties = property_summaries_of_datoms_with_cache database cache datoms
              ; reactions =
                  Option.fold ~none:[] ~some:(reaction_summaries database)
                    (cached_entity_of_uuid database cache uuid)
              ; bot_authored =
                  Option.exists (live_bot_page_entity database)
                    (Option.bind (one_in_datoms datoms created_by_ref) reference_of_value)
              }
        ; task_status = task_status_of_datoms database datoms
        ; rendered_page_title
        }
;;

let block_record_of_entity_with_cache database cache entity =
  block_record_of_datoms_with_cache database cache (entity_datoms database entity)
;;

let block_of_database_with_cache database cache uuid =
  memoized cache.authoritative_blocks (Graph.Uuid.to_string uuid) (fun () ->
    Option.bind
      (cached_entity_of_uuid database cache uuid)
      (block_record_of_entity_with_cache database cache))
;;

let block_of_database database uuid =
  block_of_database_with_cache database (hydration_cache database) uuid
;;

let authoritative_block_present database cache uuid =
  match Hashtbl.find_opt cache.authoritative_blocks (Graph.Uuid.to_string uuid) with
  | Some record -> Option.is_some record
  | None ->
    memoized cache.block_presence (Graph.Uuid.to_string uuid) (fun () ->
      Option.bind (cached_entity_of_uuid database cache uuid) (fun entity ->
        block_header database cache (one database entity))
      |> Option.is_some)
;;

let decode_outbox records =
  let rec loop decoded seen previous_sequence maximum_revision = function
    | [] -> Ok (List.rev decoded, maximum_revision)
    | record :: rest ->
      Result.bind (Persistence_outbox_v16.decode record) (fun (record, revision) ->
        if List.exists (Graph.Uuid.equal record.mutation_id) seen
        then Error "duplicate mutation UUID in overlay outbox"
        else if record.sequence <= previous_sequence
        then Error "overlay outbox sequence is not strictly ordered"
        else
          loop
            (record :: decoded)
            (record.mutation_id :: seen)
            record.sequence
            (Int.max maximum_revision revision)
            rest)
  in
  loop [] [] 0 0 records
;;

let read_outbox_with_sqlite sqlite =
  let exec sql =
    let rc = Sqlite3.exec sqlite sql in
    if Sqlite3.Rc.is_success rc then Ok () else Error (Sqlite3.errmsg sqlite)
  in
  Result.bind (exec "BEGIN") (fun () ->
    let result =
      try
        Result.bind (Logseq_db_storage.Sync_outbox_store.read_database sqlite)
          (fun records ->
             Result.map
               (fun revision -> records, revision)
               (Logseq_db_storage.Sync_outbox_store.read_revision sqlite))
      with
      | exn -> Error (Printexc.to_string exn)
    in
    match result with
    | Error _ as error -> ignore (exec "ROLLBACK"); error
    | Ok _ ->
      (match exec "COMMIT" with
       | Ok () -> result
       | Error _ as error -> ignore (exec "ROLLBACK"); error))
;;

let durable_outbox_rows ?stored records =
  List.fold_left
    (fun rows (record : outbox_record) ->
       let mutation_id = Graph.Uuid.to_string record.mutation_id in
       Uuid_map.add mutation_id
         Logseq_db_storage.Sync_outbox_store.
           { mutation_id
           ; sequence = record.sequence
           ; record =
               (match stored with
                | Some stored -> Uuid_map.find mutation_id stored
                | None -> Persistence_outbox_v16.encode ~sync_revision:0 record)
           }
         rows)
    Uuid_map.empty records
;;

let ordered_durable_rows rows =
  Uuid_map.bindings rows |> List.map snd
  |> List.sort
       (fun (left : Logseq_db_storage.Sync_outbox_store.row) right ->
          Int.compare left.sequence right.sequence)
;;

let storage_session_error = function
  | Storage_session.Closed -> "storage session is closed"
  | Fatal message | Stage_failed message | Persistence_failed message -> message
  | Already_consumed -> "staged authoritative transaction was already consumed"
;;

let open_authoritative_writer database previous =
  let operation = "applyAuthoritative" in
  let module D = Logseq_db_types.Failure_diagnostic in
  let restore_error source = D.of_source ~operation ~reason:"restoreFailed" source |> D.encode in
  let ( let* ) = Result.bind in
  let* connection =
    Storage.open_database database.database_path
    |> Result.map_error (Storage.diagnostic_error ~operation)
  in
  let callbacks = Storage.connection_callbacks connection in
  let adopted = ref false in
  Fun.protect
    ~finally:(fun () ->
      if not !adopted then
        match Storage.close callbacks with
        | Ok () -> ()
        | Error _ -> report_warning "journal: phase=cleanup operation=closeSqlite scope=authoritativeWriter code=closePending\n")
    (fun () ->
       let* () =
         match previous with
         | None -> Ok ()
         | Some _ ->
           let* checkpoint, revision, records =
             Storage.read_sync_state connection |> Result.map_error restore_error
           in
           let expected_records =
             ordered_durable_rows database.durable_outbox
             |> List.map (fun (row : Logseq_db_storage.Sync_outbox_store.row) -> row.record)
           in
           if Logseq_db_types.Sync_checkpoint.equal checkpoint database.checkpoint_metadata
              && revision = Some database.durable_sync_revision
              && records = expected_records
           then Ok ()
           else Error (D.create ~operation ~reason:"storageRecoveryStateMismatch" () |> D.encode)
       in
       let* writer =
         try
           Ok
             (Storage_session.create
                ~tail:(Datascript.Storage.restore_tail_groups (Storage.datascript_storage connection))
                ~callbacks)
         with
         | (Invalid_argument _ | Failure _ | Sqlite3.Error _ | Sqlite3.SqliteError _
           | Sqlite3.InternalError _) as error -> Error (restore_error (Printexc.to_string error))
       in
       let* () =
         match previous with
         | None -> Ok ()
         | Some session ->
           (* An attached mirror can keep using its WAL across writer handoff.
              Final graph close still checkpoints it. *)
           Storage_session.retire_after_rollback session |> Result.map_error storage_session_error
       in
       database.storage_session <- Some writer;
       adopted := true;
       Ok writer)
;;

let authoritative_writer database =
  match database.storage_session with
  | Some session when not (Storage_session.can_reopen_after_rollback session) -> Ok session
  | previous -> open_authoritative_writer database previous
;;

let outbox_write_set database ~revision records =
  let rows = durable_outbox_rows records in
  let upserts =
    Uuid_map.fold
      (fun id (row : Logseq_db_storage.Sync_outbox_store.row) changed ->
         match Uuid_map.find_opt id database.durable_outbox with
         | Some before when before = row -> changed
         | _ -> row :: changed)
      rows []
    |> List.sort
         (fun (left : Logseq_db_storage.Sync_outbox_store.row) right ->
            Int.compare left.sequence right.sequence)
  in
  let deletes =
    Uuid_map.fold
      (fun id _ deleted -> if Uuid_map.mem id rows then deleted else id :: deleted)
      database.durable_outbox []
  in
  ( Logseq_db_storage.Sync_outbox_store.
      { expected_revision = database.durable_sync_revision; revision; upserts; deletes }
  , rows )
;;

let with_receipt_database path read =
  try
    let sqlite = Sqlite3.db_open ~mode:`NO_CREATE path in
    Fun.protect
      ~finally:(fun () -> (if not (Sqlite3.db_close sqlite) then report_warning "journal: phase=cleanup operation=closeSqlite scope=temporaryStorageHandle code=closePending recovery=reopen\n" ))
      (fun () -> read sqlite)
  with
  | exn -> Error (Printexc.to_string exn)
;;

let read_durable_receipt path mutation_id =
  let key = Persistence_receipt_v1.receipt_key mutation_id in
  with_receipt_database path (fun sqlite ->
       Result.bind
         (Logseq_db_storage.Mutation_receipt_store.read_mutation sqlite key)
         (function
         | None -> Ok None
         | Some source ->
           Result.map
             Option.some
             (Persistence_receipt_v1.decode_mutation
                ~startup_generation
                ~projection_revision:(projection_revision 0)
                (key, source))))
;;

let read_terminal_batch database batch_id =
  let key = Persistence_receipt_v1.terminal_batch_key batch_id in
  with_receipt_database database.database_path (fun sqlite ->
       Result.bind
         (Logseq_db_storage.Mutation_receipt_store.read_terminal_batch sqlite key)
         (function
         | None -> Ok None
         | Some source ->
           Result.map
             Option.some
             (Persistence_receipt_v1.decode_terminal_batch (key, source))))
;;

let record_is_logically_active (record : outbox_record) =
  Queryable_outbox.logically_active record.transport_state
;;

let record_has_active_dependency_shadows (record : outbox_record) =
  Queryable_outbox.has_active_dependency_shadows record.transport_state
;;

let clear_snapshot_roots (snapshot : snapshot) =
  snapshot.timeline_versions <- empty_timeline_history ();
  snapshot.authoritative_database <- None;
  snapshot.outbox <- None;
  snapshot.block_effects <- None;
  snapshot.page_effects <- None;
  snapshot.children_effects <- None
;;

let initial_snapshot_lease () =
  match Snapshot_lease.initial () with
  | Ok state -> state
  | Error _ -> .
;;

let step_snapshot_lease_locked (snapshot : snapshot) event =
  let transition = Snapshot_lease.step snapshot.read_lease event in
  snapshot.read_lease <- transition.next;
  transition.effects
;;

let run_snapshot_drain_locked (snapshot : snapshot) event =
  List.fold_left
    (fun waiter -> function
       | Snapshot_lease.Unregister ->
         snapshot.owner.snapshots
         <- List.filter (fun candidate -> candidate != snapshot) snapshot.owner.snapshots;
         waiter
       | Clear_roots ->
         clear_snapshot_roots snapshot;
         waiter
       | Register_drain ->
         let promise, resolver = Eio.Promise.create () in
         snapshot.drain_waiters <- resolver :: snapshot.drain_waiters;
         Some promise
       | Resolve_drains ->
         let waiters = snapshot.drain_waiters in
         snapshot.drain_waiters <- [];
         List.iter (fun resolver -> Eio.Promise.resolve resolver ()) waiters;
         waiter
       | Capture_roots | Reject_read _ -> assert false)
    None
    (step_snapshot_lease_locked snapshot event)
;;

let initial_subscription_state () =
  match Live_subscription.initial () with
  | Ok state -> state
  | Error _ -> .
;;

let step_subscription_locked (subscription : subscription) event =
  let transition = Live_subscription.step subscription.subscription_state event in
  subscription.subscription_state <- transition.next;
  transition.effects
;;

let stop_subscription_locked subscription event =
  List.fold_left
    (fun (signal, waiter) -> function
       | Live_subscription.Clear_notify ->
         subscription.notify <- None;
         signal, waiter
       | Register_callback_drain ->
         let promise, resolver = Eio.Promise.create () in
         subscription.callback_waiters <- resolver :: subscription.callback_waiters;
         signal, Some promise
       | Stop_delivery -> true, waiter
       | Start_delivery | Reject_activation _ | Invoke_callback | Resolve_callback_drains ->
         assert false)
    (false, None)
    (step_subscription_locked subscription event)
;;

let signal_subscription_stop subscription =
  while Option.is_some (Eio.Stream.take_nonblocking subscription.events) do
    ()
  done;
  Eio.Stream.add subscription.events None
;;

let close database =
  let current_callback = Eio.Fiber.get current_callback_subscription in
  let shutdown =
    Eio.Mutex.use_rw ~protect:true database.lock (fun () ->
      if database.closed
      then None
      else (
        database.closed <- true;
        database.timeline_versions <- empty_timeline_history ();
        database.release_slot := None;
        let stopped_subscriptions =
          List.map
            (fun subscription ->
               let from_callback =
                 Option.exists (fun current -> current == subscription) current_callback
               in
               subscription, stop_subscription_locked subscription (Close_owner { from_callback }))
            database.subscriptions
        in
        let snapshot_waiters =
          List.filter_map
            (fun snapshot -> run_snapshot_drain_locked snapshot Close_owner)
            database.snapshots
        in
        database.snapshots <- [];
        Datascript.unlisten
          database.authoritative_connection
          database.authoritative_listener;
        Some (stopped_subscriptions, snapshot_waiters)))
  in
  match shutdown with
  | None -> Ok ()
  | Some (stopped_subscriptions, snapshot_waiters) ->
    Eio.Cancel.protect (fun () ->
      List.iter
        (fun (subscription, (signal, _)) ->
           if signal then signal_subscription_stop subscription)
        stopped_subscriptions;
      while
        Eio.Stream.length database.dispatch_stream
        >= database.dependencies.limits.dispatcher_capacity
      do
        match Eio.Stream.take_nonblocking database.dispatch_stream with
        | Some (Dispatch_change (_, queued)) ->
          Eio.Semaphore.release database.dispatch_slots;
          Eio.Promise.resolve queued ()
        | Some Stop_dispatch | None -> ()
      done;
      Eio.Stream.add database.dispatch_stream Stop_dispatch;
      List.iter Eio.Promise.await snapshot_waiters;
      List.iter
        (fun (_, (_, waiter)) -> Option.iter Eio.Promise.await waiter)
        stopped_subscriptions;
      let storage_error error =
        Storage_session.Persistence_failed
          (Storage.diagnostic_error ~operation:"closeDatabase" error)
      in
      let checkpoint_result =
        match database.storage_session with
        | None -> Storage.checkpoint database.reader_callbacks |> Result.map_error storage_error
        | Some session -> Storage_session.close session
      in
      let reader_result =
        Storage.close database.reader_callbacks |> Result.map_error storage_error
      in
      let storage_result = Result.bind checkpoint_result (fun () -> reader_result) in
      let ownership_result = Ownership.release database.ownership in
      match storage_result, ownership_result with
      | Ok (), Ok () -> Ok ()
      | Error error, _ ->
        let reason,source=match error with
          | Logseq_db_storage.Storage_session.Closed -> "databaseClosed",None
          | Fatal s -> "fatalState",Some s | Stage_failed s -> "storageWriteFailed",Some s
          | Persistence_failed s -> "closeFailed",Some s | Already_consumed -> "preparationConsumed",None in
        let module D=Logseq_db_types.Failure_diagnostic in
        let diagnostic=match source with None->D.create ~operation:"closeDatabase" ~reason ()
          | Some source->D.of_source ~operation:"closeDatabase" ~reason source in
        Error (Types.Close_failed(D.encode diagnostic))
      | Ok (), Error message -> Error (Types.Close_failed message))
;;

let index_effects select records =
  List.fold_right
    (fun (record : outbox_record) index ->
       List.fold_left
         (fun index uuid ->
            let key = Graph.Uuid.to_string uuid in
            let current = Uuid_map.find_opt key index |> Option.value ~default:[] in
            Uuid_map.add key (record :: current) index)
         index
         (select record))
    records
    Uuid_map.empty
;;

let index_ordered_effects select records =
  index_effects select records |> Uuid_map.map Rrbvec.of_list
;;

let children_effect_parents record =
  List.filter_map
    (function
      | Types.Children_interest parent -> Some parent
      | Page_tree_interest _ | Journal_index_interest -> None)
    record.effect_footprint.structure_interests
  @
  if record_has_active_dependency_shadows record
  then List.map (fun shadow -> shadow.shadow_parent) record.dependency_shadows.shadow_blocks
  else []
;;

let index_children_effects records = index_effects children_effect_parents records

let frozen_outbox (records : outbox_record list) =
  List.map
    (fun (record : outbox_record) -> { record with mutation_id = record.mutation_id })
    records
;;

let page_projection_effects (record:outbox_record) =
  match record.mutation with
  | Types.Append_journal _ when not record.append_create -> []
  | _ -> record.effect_footprint.page_uuids
;;

let queryable_outbox_root (records : outbox_record list) =
  let outbox = frozen_outbox records in
  ( outbox
  , index_ordered_effects
      (fun record ->
         record.effect_footprint.block_uuids
         @
         if record_has_active_dependency_shadows record
         then
           List.map
             (fun shadow -> shadow.shadow_block_uuid)
             record.dependency_shadows.shadow_blocks
         else [])
      outbox
  , index_ordered_effects
      (fun record ->
         page_projection_effects record
         @
         if record_has_active_dependency_shadows record
         then
           List.map
             (fun shadow -> shadow.shadow_page_uuid)
             record.dependency_shadows.shadow_pages
         else [])
      outbox
  , index_children_effects outbox )
;;

let snapshot_of_database database =
  { owner = database
  ; version =
      { Types.generation = database.generation
      ; projection_revision = projection_revision database.projection
      }
  ; timeline_versions = database.timeline_versions
  ; timeline_proof_available = database.timeline_proof_available
  ; authoritative_database = Some (authoritative_database database)
  ; outbox = Some database.queryable_outbox
  ; block_effects = Some database.queryable_block_effects
  ; page_effects = Some database.queryable_page_effects
  ; children_effects = Some database.queryable_children_effects
  ; read_lease = initial_snapshot_lease ()
  ; drain_waiters = []
  }
;;

let snapshot_for_sources database authoritative_database outbox =
  let outbox, block_effects, page_effects, children_effects =
    queryable_outbox_root outbox
  in
  { owner = database
  ; version =
      { Types.generation = database.generation
      ; projection_revision = projection_revision database.projection
      }
  ; timeline_versions = database.timeline_versions
  ; timeline_proof_available = database.timeline_proof_available
  ; authoritative_database = Some authoritative_database
  ; outbox = Some outbox
  ; block_effects = Some block_effects
  ; page_effects = Some page_effects
  ; children_effects = Some children_effects
  ; read_lease = initial_snapshot_lease ()
  ; drain_waiters = []
  }
;;

let current_snapshot database =
  Eio.Mutex.use_rw ~protect:true database.lock (fun () ->
    if database.closed
    then Error Types.Database_closed
    else (
      let snapshot = snapshot_of_database database in
      database.snapshots <- snapshot :: database.snapshots;
      Ok snapshot))
;;

let snapshot_version snapshot = snapshot.version

let release_snapshot (snapshot : snapshot) =
  let waiter =
    Eio.Mutex.use_rw ~protect:true snapshot.owner.lock (fun () ->
      run_snapshot_drain_locked snapshot Release)
  in
  Option.iter Eio.Promise.await waiter
;;

let with_snapshot_read (snapshot : snapshot) read =
  let captured =
    Eio.Mutex.use_rw ~protect:true snapshot.owner.lock (fun () ->
      let event = Snapshot_lease.Begin_read { owner_closed = snapshot.owner.closed } in
      match step_snapshot_lease_locked snapshot event with
      | [ Reject_read error ] -> Error error
      | [ Capture_roots ] ->
        Ok { snapshot with read_lease = initial_snapshot_lease (); drain_waiters = [] }
      | _ -> assert false)
  in
  match captured with
  | Error _ as error -> error
  | Ok captured ->
    Fun.protect
      ~finally:(fun () ->
        Eio.Mutex.use_rw ~protect:true snapshot.owner.lock (fun () ->
          ignore (run_snapshot_drain_locked snapshot Finish_read)))
      (fun () -> read captured)
;;

let graph_info snapshot =
  with_snapshot_read snapshot (fun snapshot ->
    let journal_title_format =
      Option.bind snapshot.authoritative_database (fun database ->
        Option.bind (entity_of_ident database "logseq.class/Journal") (fun entity ->
          Option.bind
            (one database entity "logseq.property.journal/title-format")
            string_of_value))
    in
    Ok
      { Types.graph_uuid = snapshot.owner.graph_uuid
      ; graph_name = snapshot.owner.graph_name
      ; schema = snapshot.owner.schema
      ; admission_facts = snapshot.owner.admission_facts
      ; journal_title_format
      ; limits = snapshot.owner.dependencies.limits
      ; version = snapshot.version
      })
;;

let inspect_admission database =
  Eio.Mutex.use_rw ~protect:true database.lock (fun () ->
    if database.closed
    then Error Types.Admission_database_closed
    else (
      let active_bytes =
        database.outbox
        |> List.map (Persistence_outbox_v16.encode ~sync_revision:database.sync_revision)
        |> List.fold_left (fun total record -> total + String.length record) 0
      in
      let protected_wire_bytes =
        List.fold_left
          (fun total (record : outbox_record) ->
             total + Option.fold ~none:0 ~some:String.length record.protected_transaction)
          0
          database.outbox
      in
      let retained_origin_evidence_bytes =
        List.fold_left
          (fun total (record : outbox_record) ->
             total
             + Option.fold
                 ~none:0
                 ~some:(fun cursor ->
                   String.length (Persistence_json.server_cursor_to_string cursor))
                 record.observed_origin_cursor)
          0
          database.outbox
      in
      Ok
        { Types.active_records = List.length database.outbox
        ; active_bytes
        ; protected_wire_bytes
        ; retained_origin_evidence_bytes
        ; maximum_records = database.dependencies.limits.outbox_max_records
        ; maximum_bytes = database.dependencies.limits.outbox_max_bytes
        }))
;;

let state_digest value =
  Marshal.to_string value [ Marshal.No_sharing ] |> Digest.string |> Digest.to_hex
;;

let block_write_state =
  Option.map (fun (record : Types.block_record) ->
    { record with block = { record.block with reactions = []; bot_authored = false } })
;;

let logical_block_revision uuid value =
  token
    Types.Block_state_revision.of_string
    ("block-state:v1:" ^ Graph.Uuid.to_string uuid ^ ":" ^ state_digest (block_write_state value))
;;

let logical_page_revision uuid value =
  token
    Types.Page_state_revision.of_string
    ("page-state:v1:" ^ Graph.Uuid.to_string uuid ^ ":" ^ state_digest value)
;;

let assigned_orders (record : outbox_record) =
  match record.mutation with
  | Types.Insert_blocks _ | Append_journal _ ->
    Sync_tx_codec.inserted_orders record.normalized_transaction
    |> Result.get_ok
    |> List.to_seq
    |> Uuid_map.of_seq
  | _ -> Uuid_map.empty
;;

let assigned_order orders uuid = Uuid_map.find (Graph.Uuid.to_string uuid) orders

let cached_insert_orders cache (record:outbox_record) =
  memoized cache.insert_orders (Graph.Uuid.to_string record.mutation_id)(fun()->assigned_orders record)
;;

let insert_temp_id uuid = "overlay-insert:" ^ Graph.Uuid.to_string uuid

let record_changes_task_tag ?cache ?(submitted = false) (record : outbox_record) =
  let targets () =
    let module J = Transit_core.Json in
    let source =
      if submitted then Option.value record.protected_transaction ~default:record.normalized_transaction
      else record.normalized_transaction
    in
    match Transit_native.Transit.Json.of_string source with
    | J.Array operations ->
      List.fold_left
        (fun targets -> function
           | J.Array [J.Keyword "db/add"; J.String target; J.Keyword "block/tags"; J.Keyword tag]
           | J.Array [J.Keyword "db/retract"; J.Array [J.Keyword "block/uuid"; J.Uuid target];
                      J.Keyword "block/tags"; J.Keyword tag]
             when String.equal tag task_class_ident -> Uuid_map.add target () targets
           | _ -> targets)
        Uuid_map.empty operations
    | _ -> invalid_arg "invalid outbox transaction shape"
  in
  let targets = lazy (match cache with
    | None -> targets ()
    | Some cache -> memoized cache.task_tag_targets (Graph.Uuid.to_string record.mutation_id) targets)
  in
  fun uuid ->
    let target =
      match record.mutation with
      | Types.Append_journal _ | Insert_blocks _ -> insert_temp_id uuid
      | _ -> Graph.Uuid.to_string uuid
    in
    Uuid_map.mem target (Lazy.force targets)
;;

let cached_append_node cache (record:outbox_record) root uuid =
  let nodes=memoized cache.append_nodes (Graph.Uuid.to_string record.mutation_id)(fun()->
    let rec index parent found (node:Types.append_node) =
      let found=Uuid_map.add(Graph.Uuid.to_string node.uuid)(node,parent)found in
      Rrbvec.fold_left(index node.uuid)found node.children in
    index(List.hd record.effect_footprint.page_uuids)Uuid_map.empty root) in
  Uuid_map.find_opt(Graph.Uuid.to_string uuid)nodes
;;

let rec tree_children parent (tree : Types.block_tree) =
  if Graph.Uuid.equal tree.uuid parent
  then tree.children
  else List.concat_map (tree_children parent) tree.children
;;

let rec tree_children_interests (tree : Types.block_tree) =
  match tree.children with
  | [] -> []
  | children ->
    Types.Children_interest tree.uuid :: List.concat_map tree_children_interests children
;;

let append_uuids root =
  Overlay_planner.append_nodes root |> Rrbvec.map(fun(node:Types.append_node)->node.uuid)
  |> Rrbvec.to_list
;;

let append_interests root =
  Overlay_planner.append_nodes root |> Rrbvec.filter_map(fun(node:Types.append_node)->
    if Rrbvec.is_empty node.children then None else Some(Types.Children_interest node.uuid))
  |> Rrbvec.to_list
;;

let rec inserted_block
          ?cache
          database
          ~target
          ~parent
          ~page
          ~orders
          ~now
          (tree : Types.block_tree)
  =
  if Graph.Uuid.equal target tree.uuid
  then (
    let order = assigned_order orders tree.uuid in
    let properties =
      []
      |> set_property_values
           ?cache
           database
           "block/title"
           [ Datascript.String tree.title ]
      |> set_uuid_property_values ?cache database "block/parent" [ parent ]
      |> set_uuid_property_values ?cache database "block/page" [ page ]
      |> set_property_values ?cache database "block/order" [ Datascript.String order ]
      |> set_property_values ?cache database "block/created-at" [ Datascript.Int64 now ]
      |> set_property_values ?cache database "block/updated-at" [ Datascript.Int64 now ]
    in
    Some
      Types.
        { block =
            Graph.
              { uuid = tree.uuid
              ; title = tree.title
              ; parent
              ; page
              ; order
              ; created_at_ms = now
              ; updated_at_ms = now
              ; refs = []
              ; tags = []
              ; properties
              ; reactions = []
              ; bot_authored = false
              }
        ; task_status = None
        ; rendered_page_title = ""
        })
  else
    tree.children
    |> List.find_map (fun child ->
      inserted_block ?cache database ~target ~parent:tree.uuid ~page ~orders ~now child)
;;

let page_record_of_shadow shadow =
  Types.
    { page =
        Graph.
          { uuid = shadow.shadow_page_uuid
          ; name = shadow.shadow_name
          ; title = shadow.shadow_page_title
          ; kind = shadow.shadow_page_kind
          ; created_at_ms = shadow.shadow_page_created_at_ms
          ; updated_at_ms = shadow.shadow_page_updated_at_ms
          ; tags = []
          ; properties = []
          ; recycled = shadow.shadow_recycled
          }
    }
;;

let block_record_of_shadow shadow =
  Types.
    { block =
        Graph.
          { uuid = shadow.shadow_block_uuid
          ; title = shadow.shadow_title
          ; parent = shadow.shadow_parent
          ; page = shadow.shadow_page
          ; order = shadow.shadow_order
          ; created_at_ms = shadow.shadow_created_at_ms
          ; updated_at_ms = shadow.shadow_updated_at_ms
          ; refs = []
          ; tags = []
          ; properties = []
          ; reactions = []
          ; bot_authored = false
          }
    ; task_status = shadow.shadow_task_status
    ; rendered_page_title = ""
    }
;;

let logical_page_at ?cache ?initial (snapshot : snapshot) uuid =
  let authoritative = Option.get snapshot.authoritative_database in
  let effects =
    Uuid_map.find_opt (Graph.Uuid.to_string uuid) (Option.get snapshot.page_effects)
    |> Option.value ~default:Rrbvec.empty
  in
  let initial =
    match initial with
    | Some initial -> initial
    | None ->
      (match page_of_database ?cache authoritative uuid with
       | Some _ as page -> page
       | None ->
         Rrbvec.find_map
           (fun (record : outbox_record) ->
              if record_has_active_dependency_shadows record
              then
                List.find_opt
                  (fun shadow -> Graph.Uuid.equal shadow.shadow_page_uuid uuid)
                  record.dependency_shadows.shadow_pages
                |> Option.map page_record_of_shadow
              else None)
           effects)
  in
  Rrbvec.fold_left
    (fun current (record : outbox_record) ->
       if not (record_is_logically_active record)
       then current
       else (
         match record.mutation with
         | Types.Append_journal { title; journal_day; _ }
           when record.append_create && record.effect_footprint.page_uuids=[uuid] ->
           let page=uuid in
           let properties =
             []
             |> set_property_values
                  ?cache
                  authoritative
                  "block/title"
                  [ Datascript.String title ]
             |> set_property_values
                  ?cache
                  authoritative
                  "block/created-at"
                  [ Datascript.Int64 record.intent_time_ms ]
             |> set_property_values
                  ?cache
                  authoritative
                  "block/updated-at"
                  [ Datascript.Int64 record.intent_time_ms ]
             |> set_property_values
                  ?cache
                  authoritative
                  "block/journal-day"
                  [ Datascript.Int64 (Int64.of_int journal_day) ]
           in
           Some
             Types.
               { page =
                   Graph.
                     { uuid = page
                     ; name = String.lowercase_ascii title
                     ; title
                     ; kind = Journal_page { journal_day }
                     ; created_at_ms = record.intent_time_ms
                     ; updated_at_ms = record.intent_time_ms
                     ; tags =
                         Option.bind
                           (entity_of_ident authoritative "logseq.class/Journal")
                           (uuid_of_entity authoritative)
                         |> Option.to_list
                     ; properties
                     ; recycled = false
                     }
               }
         | Types.Create_journal_page { page; title; journal_day; _ }
           when Graph.Uuid.equal page uuid ->
           let properties =
             []
             |> set_property_values
                  ?cache
                  authoritative
                  "block/title"
                  [ Datascript.String title ]
             |> set_property_values
                  ?cache
                  authoritative
                  "block/created-at"
                  [ Datascript.Int64 record.intent_time_ms ]
             |> set_property_values
                  ?cache
                  authoritative
                  "block/updated-at"
                  [ Datascript.Int64 record.intent_time_ms ]
             |> set_property_values
                  ?cache
                  authoritative
                  "block/journal-day"
                  [ Datascript.Int64 (Int64.of_int journal_day) ]
           in
           Some
             Types.
               { page =
                   Graph.
                     { uuid = page
                     ; name = String.lowercase_ascii title
                     ; title
                     ; kind = Journal_page { journal_day }
                     ; created_at_ms = record.intent_time_ms
                     ; updated_at_ms = record.intent_time_ms
                     ; tags =
                         Option.bind
                           (entity_of_ident authoritative "logseq.class/Journal")
                           (uuid_of_entity authoritative)
                         |> Option.to_list
                     ; properties
                     ; recycled = false
                     }
               }
         | Delete_blocks _ ->
           (match record.delete_artifacts with
            | None -> current
            | Some artifacts ->
              let property_patch =
                List.find_opt
                  (fun patch -> Graph.Uuid.equal patch.holder_uuid uuid)
                  artifacts.property_patches
              in
              let page_patch =
                List.find_opt
                  (fun patch -> Graph.Uuid.equal patch.page_uuid uuid)
                  artifacts.page_patches
              in
              Option.map
                (fun (value : Types.page_record) ->
                   let properties =
                     match property_patch with
                     | None -> value.page.properties
                     | Some patch ->
                       set_uuid_property_values
                         ?cache
                         authoritative
                         patch.property_ident
                         [ patch.replacement_uuid ]
                         value.page.properties
                   in
                   match page_patch with
                   | None -> Types.{ page = Graph.{ value.page with properties } }
                   | Some patch ->
                     let properties =
                       set_property_values
                         ?cache
                         authoritative
                         "block/updated-at"
                         [ Datascript.Int64 patch.updated_at_ms ]
                         properties
                     in
                     Types.
                       { page =
                           Graph.
                             { value.page with
                               updated_at_ms = patch.updated_at_ms
                             ; properties
                             }
                       })
                current)
         | _ -> current))
    initial
    effects
;;

let cached_logical_page snapshot cache uuid =
  memoized cache.logical_pages (Graph.Uuid.to_string uuid) (fun () ->
    logical_page_at ~cache snapshot uuid)
;;

let logical_block_at ?cache ?initial (snapshot : snapshot) uuid =
  let authoritative = Option.get snapshot.authoritative_database in
  let effects =
    Uuid_map.find_opt (Graph.Uuid.to_string uuid) (Option.get snapshot.block_effects)
    |> Option.value ~default:Rrbvec.empty
  in
  let authoritative_initial =
    match initial, cache with
    | Some initial, _ -> initial
    | None, None -> block_of_database authoritative uuid
    | None, Some cache -> block_of_database_with_cache authoritative cache uuid
  in
  let initial =
    match authoritative_initial with
    | Some _ as block -> block
    | None ->
      Rrbvec.find_map
        (fun (record : outbox_record) ->
           if record_has_active_dependency_shadows record
           then
             List.find_opt
               (fun shadow -> Graph.Uuid.equal shadow.shadow_block_uuid uuid)
               record.dependency_shadows.shadow_blocks
             |> Option.map block_record_of_shadow
           else None)
        effects
  in
  let value =
    Rrbvec.fold_left
      (fun current (record : outbox_record) ->
         if not (record_is_logically_active record)
         then current
         else (
           match record.mutation with
           | Types.Set_asset_reference { block; asset; _ }
             when Graph.Uuid.equal block uuid ->
             Option.map
               (fun (value : Types.block_record) ->
                  let properties =
                    set_uuid_property_values
                      ?cache
                      authoritative
                      "logseq.property/asset"
                      [ asset ]
                      value.block.properties
                    |> set_property_values
                         ?cache
                         authoritative
                         "block/updated-at"
                         [ Datascript.Int64 record.intent_time_ms ]
                  in
                  { value with
                    block =
                      { value.block with
                        properties
                      ; updated_at_ms = record.intent_time_ms
                      }
                  })
               current
           | Types.Publish_asset { block; version; _ } when Graph.Uuid.equal block uuid ->
             Option.map
               (fun (value : Types.block_record) ->
                  let properties =
                    value.block.properties
                    |> set_property_values
                         ?cache
                         authoritative
                         "logseq.property.asset/remote-metadata"
                         [ Datascript.Map
                             [ Keyword "checksum", String version.checksum
                             ; Keyword "type", String version.file_type
                             ]
                         ]
                    |> set_property_values
                         ?cache
                         authoritative
                         "block/updated-at"
                         [ Datascript.Int64 record.intent_time_ms ]
                  in
                  Types.
                    { value with
                      block =
                        Graph.
                          { value.block with
                            properties
                          ; updated_at_ms = record.intent_time_ms
                          }
                    })
               current
           | Types.Save_block { block; title; _ } when Graph.Uuid.equal block uuid ->
             Option.map
               (fun (value : Types.block_record) ->
                  let properties =
                    set_block_field_properties
                      ?cache
                      authoritative
                      value.block
                      ~title
                      ~updated_at_ms:record.intent_time_ms
                      ~refs:value.block.refs
                  in
                  Types.
                    { value with
                      block =
                        Graph.
                          { value.block with
                            title
                          ; updated_at_ms = record.intent_time_ms
                          ; properties
                          }
                    })
               current
           | Append_journal {root;asset;_} ->
             let page=List.hd record.effect_footprint.page_uuids in
             let node=match cache with
               | Some cache->cached_append_node cache record root uuid
               | None->Overlay_planner.append_parent ~parent:page ~target:uuid root in
             (match node with
              | None->current
              | Some(node,parent)->
                let leaf:Types.block_tree={uuid=node.uuid;title=append_block_title node;children=[]} in
                let inserted=inserted_block ?cache authoritative ~target:uuid ~parent ~page
                  ~orders:(match cache with Some cache->cached_insert_orders cache record|None->assigned_orders record)
                  ~now:record.intent_time_ms leaf |> Option.get in
                let properties =
                  if Graph.Uuid.equal parent page && Option.is_some node.bot_page
                  then
                    set_property_values
                      ?cache
                      authoritative
                      "block/collapsed?"
                      [ Datascript.Bool true ]
                      inserted.block.properties
                  else inserted.block.properties
                in
                let changes_task_tag = record_changes_task_tag ?cache ~submitted:true record in
                let task_status = append_task_status authoritative changes_task_tag node in
                let properties=match task_status with None->properties
                  |Some status->(match status_entity authoritative (Types.Status_uuid status) with None->properties
                    |Some entity->set_property_values ?cache authoritative "logseq.property/status"
                      [Datascript.Ref entity] properties) in
                let properties =
                  match record.append_creator with
                  | None -> properties
                  | Some creator ->
                    set_uuid_property_values ?cache authoritative created_by_ident [creator] properties
                in
                let refs = Option.to_list node.bot_page in
                let tags = inserted.block.tags in
                let tags =
                  if not (changes_task_tag uuid)
                  then tags
                  else
                    (match task_class_uuid authoritative with
                     | None -> tags
                     | Some task -> task :: tags)
                  |> List.sort_uniq Graph.Uuid.compare
                in
                let properties, tags = match asset with
                  | None -> properties, tags
                  | Some asset ->
                    let properties =
                      properties
                      |> set_property_values ?cache authoritative "logseq.property.asset/type"
                           [Datascript.String asset.version.file_type]
                      |> set_property_values ?cache authoritative "logseq.property.asset/checksum"
                           [Datascript.String asset.version.checksum]
                      |> set_property_values ?cache authoritative "logseq.property.asset/size"
                           [Datascript.Int64 asset.size]
                    in
                    let tags = match entity_of_ident authoritative "logseq.class/Asset" with
                      | None -> tags
                      | Some entity -> (match uuid_of_entity authoritative entity with
                          | None -> tags | Some asset_class -> asset_class :: tags)
                    in
                    properties, List.sort_uniq Graph.Uuid.compare tags
                in
                Some{inserted with block={inserted.block with properties; tags; refs};task_status=Option.map(fun id->Types.Status_uuid id)task_status})
           | Insert_blocks { parent; tree; asset; initial_task_status = selected_status; _ } ->
             let page =
               match record.effect_footprint.page_uuids with
               | page :: _ -> page
               | [] -> parent
             in
             (match
                inserted_block
                  ?cache
                  authoritative
                  ~target:uuid
                  ~parent
                  ~page
                  ~orders:(assigned_orders record)
                  ~now:record.intent_time_ms
                  tree
              with
              | Some inserted ->
                (match asset with
                 | None when Graph.Uuid.equal tree.uuid uuid ->
                   let task_tag = record_changes_task_tag ?cache ~submitted:true record uuid in
                   let status = initial_task_status authoritative ~task_tag selected_status in
                   (match Option.bind status (entity_of_uuid authoritative) with
                   | None -> Some inserted
                   | Some status ->
                   let properties =
                     set_property_values ?cache authoritative "logseq.property/status"
                       [ Datascript.Ref status ] inserted.block.properties
                   in
                   let tags =
                     (if task_tag then Option.to_list (task_class_uuid authoritative) else [])
                     @ inserted.block.tags
                     |> List.sort_uniq Graph.Uuid.compare
                   in
                   Some { inserted with
                     block = { inserted.block with properties; tags }
                   ; task_status = Option.map (fun id -> Types.Status_uuid id)
                         (uuid_of_entity authoritative status)
                   })
                 | None -> Some inserted
                 | Some asset ->
                   let properties =
                     inserted.block.properties
                     |> set_property_values
                          ?cache
                          authoritative
                          "logseq.property.asset/type"
                          [ Datascript.String asset.version.file_type ]
                     |> set_property_values
                          ?cache
                          authoritative
                          "logseq.property.asset/checksum"
                          [ Datascript.String asset.version.checksum ]
                     |> set_property_values
                          ?cache
                          authoritative
                          "logseq.property.asset/size"
                          [ Datascript.Int64 asset.size ]
                   in
                   let tags =
                     Option.bind
                       (entity_of_ident authoritative "logseq.class/Asset")
                       (uuid_of_entity authoritative)
                     |> Option.to_list
                   in
                   Some
                     Types.
                       { inserted with
                         block = Graph.{ inserted.block with properties; tags }
                       })
              | None when Graph.Uuid.equal parent uuid ->
                (match asset with
                 | Some asset when Option.is_some asset.replace_reference ->
                   Option.map
                     (fun (value : Types.block_record) ->
                        let properties =
                          value.block.properties
                          |> set_uuid_property_values
                               ?cache
                               authoritative
                               "logseq.property/asset"
                               [ tree.uuid ]
                          |> set_property_values
                               ?cache
                               authoritative
                               "block/updated-at"
                               [ Datascript.Int64 record.intent_time_ms ]
                        in
                        { value with
                          block =
                            { value.block with
                              properties
                            ; updated_at_ms = record.intent_time_ms
                            }
                        })
                     current
                 | _ -> current)
              | None -> current)
           | Delete_blocks _ ->
             (match record.delete_artifacts with
              | None -> None
              | Some artifacts when List.exists (Graph.Uuid.equal uuid) artifacts.frontier
                -> None
              | Some artifacts ->
                (match
                   List.find_opt
                     (fun patch -> Graph.Uuid.equal patch.holder_uuid uuid)
                     artifacts.property_patches
                 with
                 | Some patch ->
                   Option.map
                     (fun (value : Types.block_record) ->
                        let properties =
                          set_uuid_property_values
                            ?cache
                            authoritative
                            patch.property_ident
                            [ patch.replacement_uuid ]
                            value.block.properties
                          |> set_property_values
                               ?cache
                               authoritative
                               "block/updated-at"
                               [ Datascript.Int64 patch.updated_at_ms ]
                        in
                        Types.
                          { value with
                            block =
                              Graph.
                                { value.block with
                                  updated_at_ms = patch.updated_at_ms
                                ; properties
                                }
                          })
                     current
                 | None ->
                   (match
                      List.find_opt
                        (fun patch -> Graph.Uuid.equal patch.block_uuid uuid)
                        artifacts.block_patches
                    with
                    | None -> current
                    | Some patch ->
                      Option.map
                        (fun (value : Types.block_record) ->
                           let properties =
                             set_block_field_properties
                               ?cache
                               authoritative
                               value.block
                               ~title:patch.title
                               ~updated_at_ms:patch.updated_at_ms
                               ~refs:patch.refs
                           in
                           Types.
                             { value with
                               block =
                                 Graph.
                                   { value.block with
                                     title = patch.title
                                   ; refs = patch.refs
                                   ; updated_at_ms = patch.updated_at_ms
                                   ; properties
                                   }
                             })
                        current)))
           | Set_task_status { block; status; _ } when Graph.Uuid.equal block uuid ->
             Option.map
               (fun (value : Types.block_record) ->
                  let properties =
                    let properties =
                      set_property_values
                        ?cache
                        authoritative
                        "block/updated-at"
                        [ Datascript.Int64 record.intent_time_ms ]
                        value.block.properties
                    in
                    match status_entity authoritative status with
                    | None -> properties
                    | Some status_entity ->
                      set_property_values
                        ?cache
                        authoritative
                        "logseq.property/status"
                        [ Datascript.Ref status_entity ]
                        properties
                  in
                  Types.
                    { value with
                      block =
                        Graph.
                          { value.block with
                            updated_at_ms = record.intent_time_ms
                          ; properties
                          }
                    ; task_status = Some status
                    })
               current
           | Clear_task_status { block; _ } when Graph.Uuid.equal block uuid ->
             Option.map
               (fun (value : Types.block_record) ->
                  let properties =
                    value.block.properties
                    |> set_property_values
                         ?cache
                         authoritative
                         "logseq.property/status"
                         []
                    |> set_property_values
                         ?cache
                         authoritative
                         "block/updated-at"
                         [ Datascript.Int64 record.intent_time_ms ]
                  in
                  Types.
                    { value with
                      block =
                        Graph.
                          { value.block with
                            updated_at_ms = record.intent_time_ms
                          ; properties
                          ; tags =
                              (if not (record_changes_task_tag ?cache ~submitted:true record uuid)
                               then value.block.tags
                               else match task_class_uuid authoritative with
                               | None -> value.block.tags
                               | Some task ->
                                 List.filter (fun tag -> not (Graph.Uuid.equal tag task)) value.block.tags)
                          }
                    ; task_status = None
                    })
               current
           | Save_block _
           | Create_journal_page _
           | Set_task_status _
           | Clear_task_status _
           | Publish_asset _
           | Set_asset_reference _ -> current))
      initial
      effects
  in
  Option.map
    (fun (value : Types.block_record) ->
       let rendered_page_title =
         (match cache with
          | None -> logical_page_at snapshot value.block.page
          | Some cache -> cached_logical_page snapshot cache value.block.page)
         |> Option.map (fun (page : Types.page_record) -> page.page.title)
         |> Option.value ~default:""
       in
       let task_status =
         Option.bind value.task_status (function
           | Types.Status_uuid uuid -> Some (Types.Status_uuid uuid)
           | Legacy_status_ident ident ->
             Option.bind (entity_of_ident authoritative ident) (fun entity ->
               Option.map
                 (fun uuid -> Types.Status_uuid uuid)
                 (uuid_of_entity authoritative entity)))
       in
       let properties =
         match value.task_status, task_status with
         | Some _, Some (Status_uuid uuid) ->
           set_uuid_property_values
             ?cache
             authoritative
             "logseq.property/status"
             [ uuid ]
             value.block.properties
         | Some (Legacy_status_ident ident), None ->
           set_property_values
             ?cache
             authoritative
             "logseq.property/status"
             [ Datascript.String ident ]
             value.block.properties
         | _ -> value.block.properties
       in
       Types.{ rendered_page_title; task_status; block = { value.block with properties } })
    value
;;

type read_context =
  { read_snapshot : snapshot
  ; metadata : hydration_cache Lazy.t
  ; blocks : (string, Types.block_record option) Hashtbl.t
  ; siblings : (string, string * string option) Hashtbl.t
  }

let read_context snapshot =
  { read_snapshot = snapshot
  ; metadata =
      lazy
        (hydration_cache ~index_idents:false (Option.get snapshot.authoritative_database))
  ; blocks = Hashtbl.create 16
  ; siblings = Hashtbl.create 4
  }
;;

let read_block context uuid =
  memoized context.blocks (Graph.Uuid.to_string uuid) (fun () ->
    logical_block_at ~cache:(Lazy.force context.metadata) context.read_snapshot uuid)
;;

let read_page context uuid =
  cached_logical_page context.read_snapshot (Lazy.force context.metadata) uuid
;;

let get_outline_blocks snapshot uuids =
  with_snapshot_read snapshot (fun snapshot ->
    let context = lazy (read_context snapshot) in
    Ok
      (List.map
         (fun uuid ->
            let value = read_block (Lazy.force context) uuid in
            let revision = logical_block_revision uuid value in
            match value with
            | Some value -> Types.Present_block { value; revision }
            | None -> Missing_block { uuid; revision })
         uuids))
;;

let get_pages snapshot uuids =
  with_snapshot_read snapshot (fun snapshot ->
    let context = lazy (read_context snapshot) in
    Ok
      (List.map
         (fun uuid ->
            let value = read_page (Lazy.force context) uuid in
            let revision = logical_page_revision uuid value in
            match value with
            | Some value -> Types.Present_page { value; revision }
            | None -> Missing_page { uuid; revision })
         uuids))
;;

let scope_key = function
  | Types.Children_revision parent -> "children:" ^ Graph.Uuid.to_string parent
;;

let block_is_tombstoned (snapshot : snapshot) uuid =
  Uuid_map.find_opt (Graph.Uuid.to_string uuid) (Option.get snapshot.block_effects)
  |> Option.value ~default:Rrbvec.empty
  |> Rrbvec.exists (fun (record : outbox_record) ->
    record_is_logically_active record
    &&
    match record.mutation, record.delete_artifacts with
    | Types.Delete_blocks _, Some artifacts ->
      List.exists (Graph.Uuid.equal uuid) artifacts.frontier
    | ( ( Save_block _
        | Insert_blocks _
        | Append_journal _
        | Delete_blocks _
        | Create_journal_page _
        | Set_task_status _
        | Clear_task_status _
        | Publish_asset _
        | Set_asset_reference _ )
      , _ ) -> false)
;;

let structural_fields_reader database =
  let cursor = ref Seq.empty in
  let head = ref None in
  let previous = ref None in
  let peek () =
    match !head with
    | Some _ as datom -> datom
    | None ->
      (match !cursor () with
       | Seq.Nil -> None
       | Seq.Cons (datom, rest) ->
         cursor := rest;
         head := Some datom;
         Some datom)
  in
  let read entity attribute =
    let compare_target (datom : Datascript.datom) =
      let comparison = Int.compare datom.e entity in
      if comparison = 0 then String.compare datom.a attribute else comparison
    in
    (match peek () with
     | Some datom when compare_target datom >= 0 -> ()
     | _ ->
       cursor := Datascript.seek_datoms database Datascript.Eavt ~e:entity ~a:attribute ();
       head := None);
    match peek () with
    | Some datom when compare_target datom = 0 ->
      head := None;
      (match peek () with
       | Some next when compare_target next = 0 -> None
       | Some _ | None -> Some datom.v)
    | Some _ | None -> None
  in
  fun entity ->
    match !previous with
    | Some (preceding, fields) when preceding = entity -> fields
    | _ ->
      let order = read entity "block/order" in
      let uuid = read entity "block/uuid" in
      let fields = uuid, order in
      previous := Some (entity, fields);
      fields
;;

let authoritative_child_entity_facts ?datoms_by_uuid (snapshot : snapshot) parent =
  let database = Option.get snapshot.authoritative_database in
  match entity_of_uuid database parent with
  | None -> Seq.empty
  | Some parent_entity ->
    let entities =
      Datascript.datoms
        database
        Datascript.Avet
        ~a:"block/parent"
        ~v:(Datascript.Ref parent_entity)
        ()
      |> Seq.map (fun (datom : Datascript.datom) -> datom.e)
    in
    let fields =
      match datoms_by_uuid with
      | None ->
        let read = structural_fields_reader database in
        Seq.map
          (fun entity ->
             let uuid, order = read entity in
             entity, None, uuid, order)
          entities
      | Some _ ->
        let entities = List.of_seq entities in
        let datoms_by_entity = entity_datoms_for_ids database entities in
        entities
        |> List.to_seq
        |> Seq.map (fun entity ->
          let datoms =
            Hashtbl.find_opt datoms_by_entity entity |> Option.value ~default:[]
          in
          ( entity
          , Some datoms
          , one_in_datoms datoms "block/uuid"
          , one_in_datoms datoms "block/order" ))
    in
    fields
    |> Seq.filter_map (fun (entity, datoms, uuid, order) ->
      match Option.bind uuid uuid_of_value, Option.bind order string_of_value with
      | Some uuid, Some order when not (block_is_tombstoned snapshot uuid) ->
        Option.iter
          (fun table ->
             Hashtbl.replace table (Graph.Uuid.to_string uuid) (Option.get datoms))
          datoms_by_uuid;
        Some (order, uuid, entity)
      | _ -> None)
;;

let authoritative_child_facts snapshot parent =
  authoritative_child_entity_facts snapshot parent
  |> Seq.map (fun (order, uuid, _) -> order, uuid)
;;

let local_child_facts ?cache (snapshot : snapshot) parent =
  Uuid_map.find_opt (Graph.Uuid.to_string parent) (Option.get snapshot.children_effects)
  |> Option.value ~default:[]
  |> List.concat_map (fun (record : outbox_record) ->
    if not (record_is_logically_active record)
    then []
    else (
      let inserted =
        match record.mutation with
        | Types.Append_journal{root;_} ->
          let children=if record.effect_footprint.page_uuids=[parent] then Rrbvec.singleton root
            else Overlay_planner.append_children root parent in
          let orders=assigned_orders record in
          Rrbvec.map(fun(child:Types.append_node)->assigned_order orders child.uuid,child.uuid)children |> Rrbvec.to_list
        | Types.Insert_blocks { parent = candidate; tree; _ } ->
          let children =
            if Graph.Uuid.equal parent candidate
            then [ tree ]
            else tree_children parent tree
          in
          let orders = assigned_orders record in
          List.map
            (fun (child : Types.block_tree) ->
               assigned_order orders child.uuid, child.uuid)
            children
        | Save_block _
        | Delete_blocks _
        | Create_journal_page _
        | Set_task_status _
        | Clear_task_status _
        | Publish_asset _
        | Set_asset_reference _ -> []
      in
      let shadows =
        if record_has_active_dependency_shadows record
        then
          record.dependency_shadows.shadow_blocks
          |> List.filter (fun shadow ->
            let database = Option.get snapshot.authoritative_database in
            let cache =
              match cache with
              | Some cache -> cache
              | None -> hydration_cache ~index_idents:false database
            in
            not (authoritative_block_present database cache shadow.shadow_block_uuid))
          |> List.map (fun shadow -> shadow.shadow_order, shadow.shadow_block_uuid)
        else []
      in
      inserted @ shadows))
  |> List.filter (fun (_, uuid) -> not (block_is_tombstoned snapshot uuid))
  |> List.sort_uniq compare
;;

let xor_digest accumulator value =
  let digest = Digestif.SHA256.digest_string value |> Digestif.SHA256.to_raw_string in
  for index = 0 to Bytes.length accumulator - 1 do
    Bytes.set
      accumulator
      index
      (Char.chr (Char.code (Bytes.get accumulator index) lxor Char.code digest.[index]))
  done
;;

let sibling_summary ?cache snapshot parent =
  let accumulator = Bytes.make 32 '\000' in
  let maximum = ref None in
  let add (order, uuid) =
    xor_digest accumulator (Graph.Uuid.to_string uuid ^ "\000" ^ order);
    maximum
    := Some
         (Option.fold
            ~none:order
            ~some:(fun preceding ->
              if String.compare order preceding > 0 then order else preceding)
            !maximum)
  in
  Seq.iter add (authoritative_child_facts snapshot parent);
  List.iter add (local_child_facts ?cache snapshot parent);
  ( Bytes.to_string accumulator |> Digestif.SHA256.of_raw_string |> Digestif.SHA256.to_hex
  , !maximum )
;;

let read_siblings context parent =
  memoized context.siblings (Graph.Uuid.to_string parent) (fun () ->
    sibling_summary ~cache:(Lazy.force context.metadata) context.read_snapshot parent)
;;

let scope_revision_from_members scope members =
  let key = scope_key scope in
  let digest = String.concat "\000" members |> Digest.string |> Digest.to_hex in
  token Types.Scope_revision.of_string (Printf.sprintf "scope:v1:%s:%s" digest key)
;;

let projection_number revision =
  Types.Projection_revision.to_string revision
  |> String.split_on_char ':'
  |> List.rev
  |> List.hd
  |> int_of_string
;;

let maximum_cursor_offset = Query_cursor.maximum_offset
let maximum_read_page_size = 200
let valid_page_limit limit = limit >= 1 && limit <= maximum_read_page_size

let checked_add_nonnegative left right =
  if left < 0 || right < 0 || right > Int.max_int - left then None else Some (left + right)
;;

type journal_candidate =
  { day : int
  ; uuid : Graph.Uuid.t
  ; entity : int option
  }

let compare_journal_candidates left right =
  let day = Int.compare right.day left.day in
  if day <> 0 then day else Graph.Uuid.compare left.uuid right.uuid
;;

let journal_cursor snapshot ~from_day ~through_day candidate =
  Printf.sprintf
    "journal:v1:%d:%d:%d:%d:%s"
    (projection_number snapshot.version.projection_revision)
    from_day
    through_day
    candidate.day
    (Graph.Uuid.to_string candidate.uuid)
  |> Graph.Cursor.of_string
  |> Result.get_ok
;;

let journal_cursor_position snapshot ~from_day ~through_day cursor =
  let invalid () =
    Error (Types.Invalid_read_request "invalid journal cursor or date bounds")
  in
  match Graph.Cursor.to_string cursor |> String.split_on_char ':' with
  | [ "journal"; "v1"; projection; lower; upper; day; uuid ] ->
    (match
       ( int_of_string_opt projection
       , int_of_string_opt lower
       , int_of_string_opt upper
       , int_of_string_opt day
       , Graph.Uuid.of_string uuid )
     with
     | Some projection, Some lower, Some upper, Some day, Ok uuid
       when lower = from_day && upper = through_day && day >= lower && day <= upper ->
       if projection <> projection_number snapshot.version.projection_revision
       then Error Types.Stale_read_cursor
       else Ok (Some { day; uuid; entity = None })
     | _ -> invalid ())
  | _ -> invalid ()
;;

let local_journal_candidates (snapshot : snapshot) =
  List.fold_left
    (fun candidates (record : outbox_record) ->
       match record.mutation with
       | Types.Append_journal{journal_day;_} when record_is_logically_active record ->
         let page=List.hd record.effect_footprint.page_uuids in
         Uuid_map.add(Graph.Uuid.to_string page){day=journal_day;uuid=page;entity=None} candidates
       | Types.Create_journal_page { page; journal_day; _ }
         when record_is_logically_active record ->
         Uuid_map.add
           (Graph.Uuid.to_string page)
           { day = journal_day; uuid = page; entity = None }
           candidates
       | _ -> candidates)
    Uuid_map.empty
    (Option.get snapshot.outbox)
;;

let indexed_journal_candidates (snapshot : snapshot) ~from_day ~upper_day ~locals =
  let database = Option.get snapshot.authoritative_database in
  let attribute = "block/journal-day" in
  let one entity attribute =
    match values database entity attribute |> List.sort_uniq compare with
    | [ value ] -> Some value
    | _ -> None
  in
  let candidate day entity =
    match
      ( Option.bind (one entity "block/uuid") uuid_of_value
      , Option.bind (one entity "block/name") string_of_value
      , Option.bind (one entity "block/title") string_of_value )
    with
    | Some uuid, Some _, Some _
      when (not (Uuid_map.mem (Graph.Uuid.to_string uuid) locals))
           && Option.bind (one entity attribute) int_of_value = Some day
           && Option.bind (one entity "logseq.property/built-in?") bool_of_value
              <> Some true -> Some { day; uuid; entity = Some entity }
    | _ -> None
  in
  let rec dates sequence () =
    match sequence () with
    | Seq.Nil -> Seq.Nil
    | Seq.Cons (datom, rest) when String.equal datom.Datascript.a attribute ->
      (match int_of_value datom.v with
       | Some day when day < from_day -> Seq.Nil
       | Some day ->
         let entities = Hashtbl.create 8 in
         Hashtbl.add entities datom.e ();
         let rec group sequence =
           match sequence () with
           | Seq.Cons (next, rest)
             when String.equal next.Datascript.a attribute && next.v = datom.v ->
             Hashtbl.replace entities next.e ();
             group rest
           | node -> fun () -> node
         in
         let remaining = group rest in
         let candidates =
           Hashtbl.fold
             (fun entity () acc ->
                match candidate day entity with
                | None -> acc
                | Some value -> value :: acc)
             entities
             []
           |> List.sort_uniq compare_journal_candidates
         in
         Seq.append (List.to_seq candidates) (dates remaining) ()
       | None -> dates rest ())
    | Seq.Cons _ -> Seq.Nil
  in
  Datascript.rseek_datoms
    database
    Datascript.Avet
    ~a:attribute
    ~v:(Datascript.Int64 (Int64.of_int upper_day))
    ~e:Int.max_int
    ~tx:Int.max_int
    ()
  |> dates
  |> Seq.memoize
;;

let task_status_at snapshot uuid =
  let database = Option.get snapshot.authoritative_database in
  Option.bind (entity_of_uuid database uuid) (fun entity ->
    Option.bind (task_status_definition database entity) (fun definition ->
      let effects =
        Uuid_map.find_opt (Graph.Uuid.to_string uuid) (Option.get snapshot.block_effects)
        |> Option.value ~default:Rrbvec.empty
      in
      Rrbvec.fold_left
        (fun current (record : outbox_record) ->
           if not (record_is_logically_active record)
           then current
           else (
             match record.mutation with
             | Types.Save_block { block; title; _ } when Graph.Uuid.equal block uuid ->
               Option.map (fun definition -> { definition with Graph.title }) current
             | Delete_blocks _ ->
               (match record.delete_artifacts with
                | Some artifacts
                  when List.exists (Graph.Uuid.equal uuid) artifacts.frontier -> None
                | _ -> current)
             | _ -> current))
        (Some definition)
        effects))
;;

let get_task_status_definitions snapshot uuids =
  with_snapshot_read snapshot (fun snapshot ->
    if List.length uuids > 200
    then Error Types.Read_limit_exceeded
    else Ok (List.map (task_status_at snapshot) uuids))
;;

let get_catalog_page snapshot ~bot_pages ~prefix ~limit ~cursor =
  with_snapshot_read snapshot (fun snapshot ->
    let module Catalog = Logseq_db_types.Tag_catalog in
    let exception Read_error of Types.read_error in
    let invalid message = raise (Read_error (Types.Invalid_read_request message)) in
    let exceeded () = raise (Read_error Types.Read_limit_exceeded) in
    try
      if not (valid_page_limit limit) then invalid "limit must be between 1 and 200";
      if String.length prefix > 1024 then invalid "tag prefix exceeds 1024 bytes";
      let prefix = Catalog.normalize prefix in
      let version = state_digest (snapshot.owner.graph_uuid, snapshot.version) in
      let prefix_key = state_digest prefix in
      let catalog_key = state_digest (version, bot_pages) in
      let cursor_kind = if bot_pages then "bot-pages" else "timeline-tags" in
      let offset = match cursor with
        | None -> None
        | Some cursor ->
          (match String.split_on_char ':' (Graph.Cursor.to_string cursor) with
           | [ kind; "v1"; previous; key; offset ] when kind = cursor_kind && key = prefix_key ->
             if previous <> version then raise (Read_error Types.Stale_read_cursor);
             (match int_of_string_opt offset with
              | Some offset -> Some offset
              | None -> invalid "invalid tag cursor offset")
           | _ -> invalid "invalid tag cursor") in
      let catalog =
        match Atomic.get snapshot.owner.tag_catalog_cache with
        | Some (key, catalog) when key = catalog_key -> catalog
        | _ ->
          let database = Option.get snapshot.authoritative_database in
          let context = lazy (read_context snapshot) in
          let candidates =
            match entity_of_ident database "logseq.class/Tag" with
            | None -> Seq.empty
            | Some class_entity ->
              let tagged tag =
                Datascript.datoms database Datascript.Avet ~a:"block/tags"
                  ~v:(Datascript.Ref tag) ()
              in
              if bot_pages then
                Datascript.datoms database Datascript.Avet ~a:"block/name"
                  ~v:(Datascript.String "bot") ()
                |> Seq.filter (fun (tag : Datascript.datom) -> is_bot_class database class_entity tag.e)
                |> Seq.flat_map (fun (tag : Datascript.datom) -> tagged tag.e)
              else tagged class_entity in
          let examined = ref 0 in
          let text_bytes = ref 0 in
          let seen = Hashtbl.create 16 in
          let candidates = Seq.filter_map (fun (datom : Datascript.datom) ->
            incr examined;
            if !examined > 10_000 then exceeded ();
            if Hashtbl.mem seen datom.e then None else (
              Hashtbl.add seen datom.e ();
              Option.bind (uuid_of_entity database datom.e) (fun uuid ->
                match read_page (Lazy.force context) uuid with
                | Some { page = { kind; title; recycled = false; _ } }
                  when bot_pages || kind = Graph.Class_page || kind = Graph.Built_in_page ->
                  let ident =
                    if bot_pages then None
                    else Option.bind (one database datom.e "db/ident") ident_of_value
                  in
                  let bytes = String.length title + Option.fold ~none:0 ~some:String.length ident in
                  if bytes > 65_536 || bytes > (8 * 1024 * 1024) - !text_bytes then exceeded ();
                  text_bytes := !text_bytes + bytes;
                  Some Graph.{ uuid; title; ident }
                | _ -> None))) candidates in
          (match Catalog.create ~maximum_candidates:10_000 candidates with
           | Error _ -> exceeded ()
           | Ok catalog ->
             Atomic.set snapshot.owner.tag_catalog_cache (Some (catalog_key, catalog));
             catalog) in
      let after = Option.map (fun offset -> match Catalog.resume catalog ~prefix offset with
        | Ok after -> after
        | Error _ -> invalid "tag cursor outside matching range") offset in
      let budget = max 1 (snapshot.owner.dependencies.limits.response_budget_bytes - 8192) in
      let rec read limit =
        match Catalog.search catalog ~prefix ~limit ~after with
        | Error _ -> invalid "invalid tag search"
        | Ok (items, next) ->
          let bytes = List.fold_left (fun bytes (tag : Graph.tag_summary) ->
            bytes + String.length (Yojson.Safe.to_string (Graph.tag_summary_to_yojson tag)) + 1) 0 items in
          if bytes > budget then (if limit = 1 then exceeded () else read (limit / 2))
          else Ok (items, Option.map (fun next ->
            token Graph.Cursor.of_string
              (Printf.sprintf "%s:v1:%s:%s:%d" cursor_kind version prefix_key (Catalog.cursor_offset next))) next) in
      read limit
    with Read_error error -> Error error)
;;

let get_timeline_filter_tags snapshot ~prefix ~limit ~cursor =
  get_catalog_page snapshot ~bot_pages:false ~prefix ~limit ~cursor
;;

let get_bot_pages snapshot ~limit ~cursor =
  get_catalog_page snapshot ~bot_pages:true ~prefix:"" ~limit ~cursor
  |> Result.map (fun (items, next) ->
    List.map (fun (item : Graph.tag_summary) -> Graph.{ uuid = item.uuid; title = item.title }) items,
    next)
;;

let get_task_statuses snapshot ~limit ~cursor =
  with_snapshot_read snapshot (fun snapshot ->
    let exception Read_error of Types.read_error in
    let invalid message = raise (Read_error (Types.Invalid_read_request message)) in
    try
      if not (valid_page_limit limit) then invalid "limit must be between 1 and 200";
      let version = state_digest snapshot.version in
      let offset =
        match cursor with
        | None -> 0
        | Some cursor ->
          (match String.split_on_char ':' (Graph.Cursor.to_string cursor) with
           | [ "task-statuses"; "v1"; previous; offset ]
             when String.length previous = 32
                  && String.for_all
                       (function
                         | '0' .. '9' | 'a' .. 'f' -> true
                         | _ -> false)
                       previous ->
             if previous <> version then raise (Read_error Types.Stale_read_cursor);
             (match int_of_string_opt offset with
              | Some n when n >= 0 && n <= 10000 -> n
              | _ -> invalid "invalid status cursor offset")
           | _ -> invalid "invalid status cursor")
      in
      let catalog =
        match Atomic.get snapshot.owner.task_catalog_cache with
        | Some catalog when catalog.catalog_version = version -> catalog
        | _ ->
          let database = Option.get snapshot.authoritative_database in
          let owner = entity_of_ident database "logseq.property/status" in
          let entities = Hashtbl.create 32 in
          let add entity =
            if Hashtbl.length entities >= 10000 && not (Hashtbl.mem entities entity)
            then raise (Read_error Types.Read_limit_exceeded);
            Hashtbl.replace entities entity ()
          in
          Option.iter
            (fun owner ->
               List.iter
                 (fun attribute ->
                    Datascript.datoms
                      database
                      Datascript.Avet
                      ~a:attribute
                      ~v:(Datascript.Ref owner)
                      ()
                    |> Seq.iter (fun (d : Datascript.datom) -> add d.e))
                 [ "logseq.property/created-from-property"
                 ; "block/closed-value-property"
                 ];
               Datascript.datoms
                 database
                 Datascript.Eavt
                 ~e:owner
                 ~a:"logseq.property/closed-values"
                 ()
               |> Seq.iter (fun (d : Datascript.datom) ->
                 match d.v with
                 | Datascript.Ref entity -> add entity
                 | _ -> ()))
            owner;
          let items =
            Hashtbl.to_seq_keys entities
            |> Seq.filter_map (uuid_of_entity database)
            |> Seq.filter_map (task_status_at snapshot)
            |> Array.of_seq
          in
          Array.sort
            (fun (a : Graph.task_status_definition) b ->
               let c = String.compare a.order b.order in
               if c = 0 then Graph.Uuid.compare a.uuid b.uuid else c)
            items;
          let default =
            Option.bind owner (fun owner ->
              Option.bind
                (Option.bind
                   (one database owner "logseq.property/default-value")
                   reference_of_value)
                (fun entity ->
                   Option.bind (uuid_of_entity database entity) (fun uuid ->
                     Option.map
                       (fun (d : Graph.task_status_definition) -> d.uuid)
                       (task_status_at snapshot uuid))))
          in
          let catalog =
            { catalog_version = version
            ; catalog_property = Option.bind owner (uuid_of_entity database)
            ; catalog_default = default
            ; catalog_items = items
            }
          in
          Atomic.set snapshot.owner.task_catalog_cache (Some catalog);
          catalog
      in
      let count = Array.length catalog.catalog_items in
      if offset > count then invalid "status cursor past catalog";
      let budget =
        max 1 (snapshot.owner.dependencies.limits.response_budget_bytes - 8192)
      in
      let rec page position remaining bytes reversed =
        if remaining = 0 || position = count
        then position, List.rev reversed
        else (
          let item = catalog.catalog_items.(position) in
          let size =
            String.length
              (Yojson.Safe.to_string (Graph.task_status_definition_to_yojson item))
            + 1
          in
          if bytes + size > budget
          then
            if reversed = []
            then raise (Read_error Types.Read_limit_exceeded)
            else position, List.rev reversed
          else page (position + 1) (remaining - 1) (bytes + size) (item :: reversed))
      in
      let next, items = page offset limit 0 [] in
      let next_cursor =
        if next < count
        then
          Some
            (Graph.Cursor.of_string (Printf.sprintf "task-statuses:v1:%s:%d" version next)
             |> Result.get_ok)
        else None
      in
      Ok
        Types.
          { property_uuid = catalog.catalog_property
          ; default_status = catalog.catalog_default
          ; items
          ; next_cursor
          }
    with
    | Read_error error -> Error error)
;;

let get_favorites snapshot ~limit ~cursor =
  with_snapshot_read snapshot (fun snapshot ->
    let exception Read_error of Types.read_error in
    try
      let reject message = raise (Read_error (Types.Invalid_read_request message)) in
      if not (valid_page_limit limit) then reject "limit must be between 1 and 200";
      let version_key = state_digest snapshot.version in
      let offset =
        match cursor with
        | None -> 0
        | Some cursor ->
          (match String.split_on_char ':' (Graph.Cursor.to_string cursor) with
           | [ "favorites"; "v1"; version; offset ]
             when String.length version = 32
                  && String.for_all
                       (function
                         | '0' .. '9' | 'a' .. 'f' -> true
                         | _ -> false)
                       version ->
             (match int_of_string_opt offset with
              | Some offset when offset >= 0 && offset <= maximum_cursor_offset ->
                if version <> version_key then raise (Read_error Types.Stale_read_cursor);
                offset
              | _ -> reject "invalid favorites offset")
           | _ -> reject "invalid favorites cursor")
      in
      let database = Option.get snapshot.authoritative_database in
      let context = read_context snapshot in
      let favorites_page =
        match
          Datascript.find_datom
            database
            Datascript.Avet
            ~a:"block/name"
            ~v:(Datascript.String "$$$favorites")
            ()
        with
        | None -> None
        | Some datom -> uuid_of_entity database datom.e
      in
      let rec live seen depth uuid =
        if depth > 256 then raise (Read_error Types.Read_limit_exceeded);
        let key = Graph.Uuid.to_string uuid in
        if List.mem key seen
        then raise (Read_error (Types.Fatal_read_state "cyclic favorite ancestry"));
        if block_is_tombstoned snapshot uuid
        then false
        else (
          let recycled =
            Option.bind (entity_of_uuid database uuid) (fun entity ->
              one database entity "logseq.property/deleted-at")
            |> Option.is_some
          in
          if recycled
          then false
          else (
            match read_page context uuid with
            | Some page -> not page.page.recycled
            | None ->
              (match read_block context uuid with
               | None -> false
               | Some block -> live (key :: seen) (depth + 1) block.block.parent)))
      in
      let candidates =
        match favorites_page with
        | None -> []
        | Some page ->
          let raw_count =
            match entity_of_uuid database page with
            | None -> 0
            | Some entity ->
              Datascript.datoms
                database
                Datascript.Avet
                ~a:"block/parent"
                ~v:(Datascript.Ref entity)
                ()
              |> Seq.take (maximum_cursor_offset + 1)
              |> Seq.length
          in
          if raw_count > maximum_cursor_offset
          then raise (Read_error Types.Read_limit_exceeded);
          let remote = authoritative_child_facts snapshot page |> List.of_seq in
          let local = local_child_facts snapshot page in
          if List.length remote + List.length local > maximum_cursor_offset
          then raise (Read_error Types.Read_limit_exceeded);
          List.sort_uniq compare (remote @ local)
      in
      if offset > List.length candidates
      then reject "favorites offset exceeds membership count";
      let selected =
        candidates |> List.to_seq |> Seq.drop offset |> Seq.take limit |> List.of_seq
      in
      let items =
        List.filter_map
          (fun (order, membership_uuid) ->
             let target_uuid =
               Option.bind (entity_of_uuid database membership_uuid) (fun entity ->
                 Option.bind (one database entity "block/link") reference_of_value)
               |> fun target -> Option.bind target (uuid_of_entity database)
             in
             match target_uuid with
             | Some uuid when live [] 0 uuid ->
               let target =
                 match read_page context uuid with
                 | Some page ->
                   Some
                     (Types.Favorite_page
                        { uuid
                        ; title = page.page.title
                        ; revision = logical_page_revision uuid (Some page)
                        })
                 | None ->
                   Option.map
                     (fun (block : Types.block_record) ->
                        Types.Favorite_block
                          { uuid
                          ; title = block.block.title
                          ; task_status = block.task_status
                          ; revision = logical_block_revision uuid (Some block)
                          })
                     (read_block context uuid)
               in
               Option.map
                 (fun target ->
                    Types.
                      { membership_uuid
                      ; membership_order = order
                      ; membership_revision =
                          token
                            Types.Block_state_revision.of_string
                            ("block-state:v1:"
                             ^ Graph.Uuid.to_string membership_uuid
                             ^ ":"
                             ^ state_digest (membership_uuid, order, uuid))
                      ; target
                      })
                 target
             | Some _ | None -> None)
          selected
      in
      let consumed = offset + List.length selected in
      let next_cursor =
        if consumed < List.length candidates
        then
          Some
            (token
               Graph.Cursor.of_string
               (Printf.sprintf "favorites:v1:%s:%d" version_key consumed))
        else None
      in
      let result =
        Types.{ favorites_page; version = snapshot.version; items; next_cursor }
      in
      if
        String.length (Marshal.to_string result [])
        > snapshot.owner.dependencies.limits.response_budget_bytes
      then Error Types.Read_limit_exceeded
      else Ok result
    with
    | Read_error error -> Error error)
;;

let get_journals snapshot ~from_day ~through_day ~limit ~cursor =
  with_snapshot_read snapshot (fun snapshot ->
    if not (valid_page_limit limit)
    then Error (Types.Invalid_read_request "limit must be between 1 and 200")
    else (
      let position =
        match cursor with
        | None -> Ok None
        | Some cursor -> journal_cursor_position snapshot ~from_day ~through_day cursor
      in
      Result.bind position (fun position ->
        let database = Option.get snapshot.authoritative_database in
        let indexed =
          match List.assoc_opt "block/journal-day" (Datascript.schema database) with
          | Some attribute -> attribute.Datascript.indexed
          | None -> false
        in
        if not indexed
        then Error (Types.Invalid_read_request "block/journal-day must be indexed")
        else if from_day > through_day
        then Ok Types.{ items = []; next_cursor = None }
        else (
          let after candidate =
            candidate.day >= from_day
            && candidate.day <= through_day
            &&
            match position with
            | None -> true
            | Some previous -> compare_journal_candidates candidate previous > 0
          in
          let locals = local_journal_candidates snapshot in
          let local_items =
            Uuid_map.bindings locals
            |> List.map snd
            |> List.filter after
            |> List.sort compare_journal_candidates
          in
          let upper_day =
            match position with
            | None -> through_day
            | Some c -> c.day
          in
          let authoritative =
            indexed_journal_candidates snapshot ~from_day ~upper_day ~locals
            |> Seq.filter after
            |> Seq.memoize
          in
          let rec merge locals authoritative () =
            match locals, authoritative () with
            | [], node -> node
            | values, Seq.Nil -> List.to_seq values ()
            | local :: tail, Seq.Cons (remote, rest) ->
              if compare_journal_candidates local remote < 0
              then Seq.Cons (local, merge tail authoritative)
              else Seq.Cons (remote, merge locals rest)
          in
          let rec select remaining reversed sequence =
            match sequence () with
            | Seq.Nil -> List.rev reversed, false
            | Seq.Cons (_, _) when remaining = 0 -> List.rev reversed, true
            | Seq.Cons (candidate, rest) ->
              select (remaining - 1) (candidate :: reversed) rest
          in
          let selected, has_more = select limit [] (merge local_items authoritative) in
          let cache = lazy (hydration_cache ~index_idents:false database) in
          let items =
            List.map
              (fun candidate ->
                 let cache = Lazy.force cache in
                 let initial =
                   Option.bind candidate.entity (page_record_of_entity ~cache database)
                 in
                 let page =
                   let value =
                     match initial with
                     | Some page -> logical_page_at ~cache ~initial:(Some page) snapshot candidate.uuid
                     | None -> logical_page_at ~cache snapshot candidate.uuid
                   in
                   Option.get value
                 in
                 Types.
                   { page
                   ; journal_day = candidate.day
                   ; revision = logical_page_revision candidate.uuid (Some page)
                   })
              selected
          in
          let next_cursor =
            if has_more
            then
              Some
                (journal_cursor
                   snapshot
                   ~from_day
                   ~through_day
                   (List.hd (List.rev selected)))
            else None
          in
          Ok Types.{ items; next_cursor }))))
;;

let child_items context parent =
  let snapshot = context.read_snapshot in
  let cache = Lazy.force context.metadata in
  let authoritative =
    match
      cached_entity_of_uuid (Option.get snapshot.authoritative_database) cache parent
    with
    | None -> []
    | Some parent_entity ->
      Datascript.datoms
        (Option.get snapshot.authoritative_database)
        Datascript.Avet
        ~a:"block/parent"
        ~v:(Datascript.Ref parent_entity)
        ()
      |> List.of_seq
      |> List.filter_map (fun (datom : Datascript.datom) ->
        cached_uuid_of_entity (Option.get snapshot.authoritative_database) cache datom.e)
  in
  let inserted = local_child_facts ~cache snapshot parent |> List.map snd in
  List.sort_uniq Graph.Uuid.compare (authoritative @ inserted)
  |> List.filter_map (fun uuid ->
    match read_block context uuid with
    | Some record when Graph.Uuid.equal record.block.parent parent ->
      Some
        Types.
          { block = record
          ; revision = logical_block_revision record.block.uuid (Some record)
          }
    | Some _ | None -> None)
  |> List.sort (fun (left : Types.child_member) (right : Types.child_member) ->
    String.compare left.block.block.order right.block.block.order)
;;

let structure_cursor snapshot offset =
  let projection = projection_number snapshot.version.projection_revision in
  Query_cursor.create ~projection ~offset
;;

let structure_cursor_offset snapshot cursor =
  Query_cursor.offset
    ~projection:(projection_number snapshot.version.projection_revision)
    cursor
  |> Result.map_error (function
    | Query_cursor.Invalid -> Types.Invalid_read_request "invalid structure cursor"
    | Stale -> Types.Stale_read_cursor)
;;

type tree_candidate =
  { tree_uuid : Graph.block_uuid
  ; tree_parent : Graph.Uuid.t
  ; tree_order : string
  }

type tree_read_cache =
  { hydration : hydration_cache
  ; entities : (string, int option) Hashtbl.t
  ; fields : (int, Datascript.datom list) Hashtbl.t
  ; authoritative_candidates : (string, tree_candidate option) Hashtbl.t
  ; logical_candidates : (string, tree_candidate option) Hashtbl.t
  }

let tree_entity snapshot cache uuid =
  let key = Graph.Uuid.to_string uuid in
  match Hashtbl.find_opt cache.entities key with
  | Some entity -> entity
  | None ->
    let entity = entity_of_uuid (Option.get snapshot.authoritative_database) uuid in
    Hashtbl.add cache.entities key entity;
    entity
;;

let tree_identity_fields =
  [ "block/uuid"; "block/title"; "block/parent"; "block/page"; "block/order" ]
;;

let authoritative_tree_candidate snapshot cache uuid =
  let key = Graph.Uuid.to_string uuid in
  match Hashtbl.find_opt cache.authoritative_candidates key with
  | Some candidate -> candidate
  | None ->
    let database = Option.get snapshot.authoritative_database in
    let candidate =
      Option.bind (tree_entity snapshot cache uuid) (fun entity ->
        let fields = ref [] in
        let b_uuid = ref None and c_uuid = ref 0 in
        let b_title = ref None and c_title = ref 0 in
        let b_parent = ref None and c_parent = ref 0 in
        let b_page = ref None and c_page = ref 0 in
        let b_order = ref None and c_order = ref 0 in
        let record_single cell count parse value =
          incr count;
          if !count = 1 then cell := parse value else cell := None
        in
        Datascript.datoms database Datascript.Eavt ~e:entity ()
        |> Seq.iter (fun (datom : Datascript.datom) ->
          match datom.a with
          | "block/uuid" ->
            fields := datom :: !fields;
            record_single b_uuid c_uuid uuid_of_value datom.v
          | "block/title" ->
            fields := datom :: !fields;
            record_single b_title c_title string_of_value datom.v
          | "block/parent" ->
            fields := datom :: !fields;
            record_single b_parent c_parent reference_of_value datom.v
          | "block/page" ->
            fields := datom :: !fields;
            record_single b_page c_page reference_of_value datom.v
          | "block/order" ->
            fields := datom :: !fields;
            record_single b_order c_order string_of_value datom.v
          | _ -> ());
        Hashtbl.add cache.fields entity (List.rev !fields);
        match !b_uuid, !b_title, !b_parent, !b_page, !b_order with
        | Some tree_uuid, Some _, Some parent, Some page, Some tree_order ->
          (match
             ( cached_uuid_of_entity database cache.hydration parent
             , cached_uuid_of_entity database cache.hydration page )
           with
           | Some tree_parent, Some _ -> Some { tree_uuid; tree_parent; tree_order }
           | _ -> None)
        | _ -> None)
    in
    Hashtbl.add cache.authoritative_candidates key candidate;
    candidate
;;

let tree_insert_orders cache record = cached_insert_orders cache.hydration record
;;

let logical_tree_candidate snapshot cache uuid =
  let key = Graph.Uuid.to_string uuid in
  match Hashtbl.find_opt cache.logical_candidates key with
  | Some candidate -> candidate
  | None ->
    let effects =
      Uuid_map.find_opt key (Option.get snapshot.block_effects)
      |> Option.value ~default:Rrbvec.empty
    in
    let initial =
      match authoritative_tree_candidate snapshot cache uuid with
      | Some _ as candidate -> candidate
      | None ->
        Rrbvec.find_map
          (fun (record : outbox_record) ->
             if record_has_active_dependency_shadows record
             then
               List.find_opt
                 (fun shadow -> Graph.Uuid.equal shadow.shadow_block_uuid uuid)
                 record.dependency_shadows.shadow_blocks
               |> Option.map (fun shadow ->
                 { tree_uuid = shadow.shadow_block_uuid
                 ; tree_parent = shadow.shadow_parent
                 ; tree_order = shadow.shadow_order
                 })
             else None)
          effects
    in
    let candidate =
      Rrbvec.fold_left
        (fun current (record : outbox_record) ->
           if not (record_is_logically_active record)
           then current
           else (
             match record.mutation with
             | Types.Append_journal{root;_} ->
               (match cached_append_node cache.hydration record root uuid with
                | Some(_,parent)->Some{tree_uuid=uuid;tree_parent=parent;tree_order=assigned_order(tree_insert_orders cache record)uuid}
                | None->current)
             | Types.Insert_blocks { parent; tree; _ } ->
               let rec find parent (tree : Types.block_tree) =
                 if Graph.Uuid.equal tree.uuid uuid
                 then
                   Some
                     { tree_uuid = uuid
                     ; tree_parent = parent
                     ; tree_order = assigned_order (tree_insert_orders cache record) uuid
                     }
                 else List.find_map (find tree.uuid) tree.children
               in
               (match find parent tree with
                | Some _ as inserted -> inserted
                | None -> current)
             | Delete_blocks _ ->
               (match record.delete_artifacts with
                | None -> None
                | Some artifacts
                  when List.exists (Graph.Uuid.equal uuid) artifacts.frontier -> None
                | Some _ -> current)
             | Save_block _
             | Create_journal_page _
             | Set_task_status _
             | Clear_task_status _
             | Publish_asset _
             | Set_asset_reference _ -> current))
        initial
        effects
    in
    Hashtbl.add cache.logical_candidates key candidate;
    candidate
;;

let tree_child_uuids snapshot cache parent =
  let database = Option.get snapshot.authoritative_database in
  let authoritative =
    match tree_entity snapshot cache parent with
    | None -> Seq.empty
    | Some entity ->
      Datascript.datoms
        database
        Datascript.Avet
        ~a:"block/parent"
        ~v:(Datascript.Ref entity)
        ()
      |> Seq.filter_map (fun (d : Datascript.datom) ->
        cached_uuid_of_entity database cache.hydration d.e)
  in
  let local =
    Uuid_map.find_opt (Graph.Uuid.to_string parent) (Option.get snapshot.children_effects)
    |> Option.value ~default:[]
    |> List.to_seq
    |> Seq.flat_map (fun (record : outbox_record) ->
      if not (record_is_logically_active record)
      then Seq.empty
      else (
        let inserted =
          match record.mutation with
          | Types.Append_journal{root;_} ->
            (if record.effect_footprint.page_uuids=[parent] then Rrbvec.singleton root
             else Overlay_planner.append_children root parent)
            |> Rrbvec.map(fun(tree:Types.append_node)->tree.uuid) |> Rrbvec.to_list
          | Types.Insert_blocks { parent = candidate; tree; _ } ->
            (if Graph.Uuid.equal parent candidate
             then [ tree ]
             else tree_children parent tree)
            |> List.map (fun (tree : Types.block_tree) -> tree.uuid)
          | Save_block _
          | Delete_blocks _
          | Create_journal_page _
          | Set_task_status _
          | Clear_task_status _
          | Publish_asset _
          | Set_asset_reference _ -> []
        in
        let shadows =
          if record_has_active_dependency_shadows record
          then
            record.dependency_shadows.shadow_blocks
            |> List.filter_map (fun shadow ->
              if
                Graph.Uuid.equal shadow.shadow_parent parent
                && Option.is_none
                     (authoritative_tree_candidate
                        snapshot
                        cache
                        shadow.shadow_block_uuid)
              then Some shadow.shadow_block_uuid
              else None)
          else []
        in
        Seq.append (List.to_seq inserted) (List.to_seq shadows)))
    |> Seq.filter (fun uuid -> not (block_is_tombstoned snapshot uuid))
  in
  Seq.append authoritative local
;;

let ordered_tree_children snapshot cache parent =
  tree_child_uuids snapshot cache parent
  |> List.of_seq
  |> List.sort_uniq Graph.Uuid.compare
  |> List.filter_map (fun uuid ->
    match logical_tree_candidate snapshot cache uuid with
    | Some candidate when Graph.Uuid.equal candidate.tree_parent parent -> Some candidate
    | Some _ | None -> None)
  |> List.stable_sort (fun left right -> String.compare left.tree_order right.tree_order)
;;

let paginate_page_tree snapshot ~page ~maximum_depth ~limit ~offset =
  let database = Option.get snapshot.authoritative_database in
  let cache =
    { hydration = hydration_cache ~index_idents:false database
    ; entities = Hashtbl.create 64
    ; fields = Hashtbl.create 64
    ; authoritative_candidates = Hashtbl.create 64
    ; logical_candidates = Hashtbl.create 64
    }
  in
  let rec walk depth parent () =
    ordered_tree_children snapshot cache parent
    |> List.to_seq
    |> Seq.flat_map (fun candidate ->
      Seq.cons
        (candidate, depth)
        (if depth < maximum_depth then walk (depth + 1) candidate.tree_uuid else Seq.empty))
    |> fun sequence -> sequence ()
  in
  let rec select skip remaining reversed sequence =
    match sequence () with
    | Seq.Nil -> List.rev reversed, false
    | Seq.Cons (item, rest) ->
      if skip > 0
      then select (skip - 1) remaining reversed rest
      else if remaining = 0
      then List.rev reversed, true
      else select 0 (remaining - 1) (item :: reversed) rest
  in
  let selected, has_more = select offset limit [] (walk 0 page) in
  match checked_add_nonnegative offset (List.length selected) with
  | None -> Error (Types.Invalid_read_request "structure cursor offset overflow")
  | Some consumed when has_more && consumed > maximum_cursor_offset ->
    Error Types.Read_limit_exceeded
  | Some consumed ->
    let items =
      List.map
        (fun (candidate, depth) ->
           let uuid = candidate.tree_uuid in
           let initial =
             Option.bind (tree_entity snapshot cache uuid) (fun entity ->
               let fields = Hashtbl.find cache.fields entity in
               let remaining =
                 entity_datoms database entity
                 |> List.filter (fun (datom : Datascript.datom) ->
                   not (List.mem datom.a tree_identity_fields))
               in
               block_record_of_datoms_with_cache
                 database
                 cache.hydration
                 (fields @ remaining))
           in
           let block =
             logical_block_at ~cache:cache.hydration ~initial snapshot uuid |> Option.get
           in
           Types.
             { block
             ; revision = logical_block_revision uuid (Some block)
             ; depth
             ; parent = candidate.tree_parent
             })
        selected
    in
    Ok (items, if has_more then Some (structure_cursor snapshot consumed) else None)
;;

let paginate_children snapshot ~parent ~limit ~offset =
  let local = local_child_facts snapshot parent in
  let requested =
    Option.bind (checked_add_nonnegative offset limit) (fun requested ->
      checked_add_nonnegative requested (List.length local))
  in
  match requested with
  | None -> Error (Types.Invalid_read_request "children pagination bound overflow")
  | Some requested ->
    let membership_accumulator = Bytes.make 32 '\000' in
    let add_to_membership_digest ((order, uuid) as fact) =
      xor_digest membership_accumulator (Graph.Uuid.to_string uuid ^ "\000" ^ order);
      fact
    in
    let authoritative_datoms = Hashtbl.create requested in
    let authoritative_facts =
      authoritative_child_entity_facts
        ~datoms_by_uuid:authoritative_datoms
        snapshot
        parent
      |> Seq.map (fun (order, uuid, _) -> order, uuid)
    in
    let facts, total =
      Overlay_read.bounded_members
        ~maximum:requested
        (Seq.append authoritative_facts (List.to_seq local)
         |> Seq.map add_to_membership_digest)
    in
    let rec drop count values =
      match count, values with
      | 0, _ | _, [] -> values
      | count, _ :: rest -> drop (count - 1) rest
    in
    let cache = hydration_cache (Option.get snapshot.authoritative_database) in
    let rec take count reversed = function
      | [] -> List.rev reversed
      | _ when count = 0 -> List.rev reversed
      | (_, uuid) :: rest ->
        let reversed =
          let initial =
            Option.bind
              (Hashtbl.find_opt authoritative_datoms (Graph.Uuid.to_string uuid))
              (block_record_of_datoms_with_cache
                 (Option.get snapshot.authoritative_database)
                 cache)
          in
          match logical_block_at ~cache ~initial snapshot uuid with
          | Some block ->
            Types.{ block; revision = logical_block_revision uuid (Some block) }
            :: reversed
          | None -> reversed
        in
        take (count - 1) reversed rest
    in
    let items = take limit [] (drop offset facts) in
    (match checked_add_nonnegative offset (List.length items) with
     | None -> Error (Types.Invalid_read_request "children cursor offset overflow")
     | Some consumed when consumed < total && consumed > maximum_cursor_offset ->
       Error Types.Read_limit_exceeded
     | Some consumed ->
       let next_cursor =
         if consumed < total then Some (structure_cursor snapshot consumed) else None
       in
       let membership_digest =
         Bytes.to_string membership_accumulator
         |> Digestif.SHA256.of_raw_string
         |> Digestif.SHA256.to_hex
       in
       Ok (items, next_cursor, membership_digest))
;;

let get_structure snapshot request =
  with_snapshot_read snapshot (fun snapshot ->
    match request with
    | Types.Children { parent; limit; cursor } ->
      (match () with
       | () when not (valid_page_limit limit) ->
         Error (Types.Invalid_read_request "limit must be between 1 and 200")
       | () ->
         let revision_scope = Types.Children_revision parent in
         let offset_result =
           match cursor with
           | None -> Ok 0
           | Some cursor -> structure_cursor_offset snapshot cursor
         in
         Result.bind offset_result (fun offset ->
           Result.map
             (fun (items, next_cursor, membership_digest) ->
                Types.Children_result
                  { parent
                  ; revision_scope
                  ; scope_revision =
                      scope_revision_from_members revision_scope [ membership_digest ]
                  ; items
                  ; next_cursor
                  })
             (paginate_children snapshot ~parent ~limit ~offset)))
    | Types.Page_tree { page; maximum_depth; limit; cursor } ->
      (match () with
       | () when (not (valid_page_limit limit)) || maximum_depth < 0 ->
         Error (Types.Invalid_read_request "invalid page-tree bounds")
       | () ->
         let offset_result =
           match cursor with
           | None -> Ok 0
           | Some cursor -> structure_cursor_offset snapshot cursor
         in
         Result.bind offset_result (fun offset ->
           Result.map
             (fun (items, next_cursor) ->
                Types.Page_tree_result { page; maximum_depth; items; next_cursor })
             (paginate_page_tree snapshot ~page ~maximum_depth ~limit ~offset))))
;;

let timeline_version_at (snapshot : snapshot) scope =
  if not snapshot.timeline_proof_available then Error Types.Read_limit_exceeded
  else
    let key = timeline_scope_key scope in
    let history = snapshot.timeline_versions.(timeline_bucket key) in
    let kind, serial = match Uuid_map.find_opt key history.versions with
      | Some serial -> "written", serial
      | None -> "retained", history.retirement in
    Ok (Printf.sprintf "timeline:v2:%s:%s:%d"
      (Types.Generation.to_string snapshot.version.generation) kind serial)
;;

let timeline_scope_version snapshot scope =
  with_snapshot_read snapshot (fun snapshot -> timeline_version_at snapshot scope)
;;

let get_timeline_journals snapshot ~from_day ~through_day ~limit ~after =
  Result.bind (timeline_scope_version snapshot Journal_index) (fun version ->
    let cursor = match after with
      | None -> Ok None
      | Some position ->
        (match String.split_on_char '|' position with
         | ["tj1"; previous; lower; upper; day; uuid]
           when int_of_string_opt lower = Some from_day && int_of_string_opt upper = Some through_day ->
           if previous <> version then Error Types.Stale_read_cursor
           else (match int_of_string_opt day, Graph.Uuid.of_string uuid with
             | Some day, Ok uuid when day >= from_day && day <= through_day ->
               Ok (Some (journal_cursor snapshot ~from_day ~through_day {day; uuid; entity=None}))
             | _ -> Error (Types.Invalid_read_request "invalid timeline date position"))
         | _ -> Error (Types.Invalid_read_request "timeline date position belongs to another query"))
    in
    Result.bind cursor (fun cursor ->
      Result.map (fun (result : Types.journal_list_result) ->
        let next = match result.next_cursor with
          | None -> None
          | Some cursor ->
            (match journal_cursor_position snapshot ~from_day ~through_day cursor with
             | Ok (Some position) -> Some (Printf.sprintf "tj1|%s|%d|%d|%d|%s"
                 version from_day through_day position.day (Graph.Uuid.to_string position.uuid))
             | _ -> assert false)
        in result.items, next)
        (get_journals snapshot ~from_day ~through_day ~limit ~cursor)))
;;

let timeline_member_offset scope version = function
  | None -> Ok 0
  | Some position ->
    (match String.split_on_char '|' position with
     | ["tm1"; key; previous; offset] when key = timeline_scope_key scope ->
       if previous <> version then Error Types.Stale_read_cursor
       else (match int_of_string_opt offset with
         | Some offset when offset >= 0 && offset <= maximum_cursor_offset -> Ok offset
         | _ -> Error (Types.Invalid_read_request "invalid timeline member offset"))
     | _ -> Error (Types.Invalid_read_request "timeline member position belongs to another query"))
;;

let timeline_tree_cache database =
  { hydration = hydration_cache ~index_idents:false database
  ; entities = Hashtbl.create 64
  ; fields = Hashtbl.create 64
  ; authoritative_candidates = Hashtbl.create 64
  ; logical_candidates = Hashtbl.create 64
  }
;;

let compare_timeline_candidates left right =
  match String.compare left.tree_order right.tree_order with
  | 0 -> Graph.Uuid.compare left.tree_uuid right.tree_uuid
  | c -> c
;;

let timeline_root_prefix snapshot parent ~count =
  let database = Option.get snapshot.authoritative_database in
  if count > maximum_read_page_size
     || not (Datascript.Schema.schema_attr_is_avet_accessible database.schema "block/order")
  then None
  else
    Option.bind (entity_of_uuid database parent) (fun entity ->
      let members = Hashtbl.create 64 in
      let examined =
        Datascript.datoms database Datascript.Avet ~a:"block/parent" ~v:(Datascript.Ref entity) ()
        |> Seq.take (maximum_cursor_offset + 1)
        |> Seq.fold_left (fun n (d : Datascript.datom) ->
          Hashtbl.replace members d.e ();
          n + 1) 0
      in
      if examined <= maximum_read_page_size || examined > maximum_cursor_offset then None
      else
        let cache = timeline_tree_cache database in
        let candidate (d : Datascript.datom) =
          if not (Hashtbl.mem members d.e) then None
          else
            Option.bind (cached_uuid_of_entity database cache.hydration d.e) (fun uuid ->
              Hashtbl.replace cache.entities (Graph.Uuid.to_string uuid) (Some d.e);
              match authoritative_tree_candidate snapshot cache uuid with
              | Some candidate when Graph.Uuid.equal candidate.tree_parent parent -> Some candidate
              | _ -> None)
        in
        let prefix =
          Datascript.datoms database Datascript.Avet ~a:"block/order" ()
          |> Seq.take examined
          |> Seq.filter_map candidate
          |> Seq.take (count + 1)
          |> List.of_seq
        in
        match List.rev prefix with
        | next :: last :: _ when List.length prefix = count + 1 && next.tree_order <> last.tree_order ->
          Some (Rrbvec.of_list prefix |> Rrbvec.sort compare_timeline_candidates)
        | _ -> None)
;;

let timeline_direct_candidates ?(charge = fun _ -> ()) ~truncate snapshot parent =
        let database = Option.get snapshot.authoritative_database in
        let cache = timeline_tree_cache database in
        let identities = Hashtbl.create 64 in
        let examined = ref 0 in
        let remember uuid = Hashtbl.replace identities (Graph.Uuid.to_string uuid) uuid in
        let consume legacy_limit use value =
          incr examined;
          if not truncate && !examined > legacy_limit then raise Exit;
          use value;
          if truncate && !examined = maximum_cursor_offset then raise Exit
        in
        let add = consume (maximum_cursor_offset * 2) remember in
        let complete = try
          (match tree_entity snapshot cache parent with
           | None -> ()
           | Some entity ->
             Datascript.datoms database Datascript.Avet ~a:"block/parent" ~v:(Datascript.Ref entity) ()
             |> Seq.iter (consume maximum_cursor_offset (fun (datom : Datascript.datom) ->
               Option.iter (fun uuid ->
                 Hashtbl.replace cache.entities (Graph.Uuid.to_string uuid) (Some datom.e);
                 remember uuid)
                 (cached_uuid_of_entity database cache.hydration datom.e))));
          Uuid_map.find_opt (Graph.Uuid.to_string parent) (Option.get snapshot.children_effects)
          |> Option.value ~default:[]
          |> List.iter (fun (record : outbox_record) ->
            if record_is_logically_active record then List.iter add record.effect_footprint.block_uuids;
            if record_has_active_dependency_shadows record then
              List.iter (fun shadow ->
                if truncate then
                  consume maximum_cursor_offset (fun shadow ->
                    if Graph.Uuid.equal shadow.shadow_parent parent then remember shadow.shadow_block_uuid) shadow
                else if Graph.Uuid.equal shadow.shadow_parent parent then add shadow.shadow_block_uuid)
                record.dependency_shadows.shadow_blocks);
          Hashtbl.length identities <= maximum_cursor_offset
          with Exit -> false
        in
        charge !examined;
        if not (complete || truncate) then None else
          Some (Hashtbl.to_seq_values identities |> Rrbvec.of_seq
            |> Rrbvec.filter_map (fun uuid -> match logical_tree_candidate snapshot cache uuid with
              | Some candidate when Graph.Uuid.equal candidate.tree_parent parent -> Some candidate
              | _ -> None)
            |> Rrbvec.sort compare_timeline_candidates)
;;

let timeline_direct_members ?(preview_fallback=false) snapshot scope ~parent ~limit ~after =
  with_snapshot_read snapshot (fun snapshot ->
    if not (valid_page_limit limit) then Error (Types.Invalid_read_request "limit must be between 1 and 200")
    else
      let version = Result.bind (timeline_version_at snapshot scope) (fun parent_version ->
        if preview_fallback then
          timeline_version_at snapshot Journal_root_and_descendant_membership
          |> Result.map (fun depth_version -> parent_version ^ "/" ^ depth_version)
        else Ok parent_version) in
      Result.bind version (fun version ->
      Result.bind (timeline_member_offset scope version after) (fun offset ->
        let prefix =
          match scope, snapshot.outbox with
          | Page_roots _, Some [] -> timeline_root_prefix snapshot parent ~count:(offset + limit)
          | _ -> None
        in
        let candidates =
          match prefix with
          | Some _ -> prefix
          | None ->
            match timeline_direct_candidates ~truncate:false snapshot parent with
            | None when preview_fallback -> timeline_direct_candidates ~truncate:true snapshot parent
            | result -> result
        in
        match candidates with
        | None -> Error Types.Read_limit_exceeded
        | Some candidates ->
          let total = Rrbvec.length candidates in
          if offset > total then Error (Types.Invalid_read_request "timeline offset exceeds scope")
          else
            let selected = Rrbvec.to_seq candidates |> Seq.drop offset |> Seq.take limit |> List.of_seq in
            let context = read_context snapshot in
            let items = List.filter_map (fun candidate ->
              Option.map (fun block -> Types.{block; revision=logical_block_revision candidate.tree_uuid (Some block)})
                (read_block context candidate.tree_uuid)) selected in
            let consumed = offset + List.length selected in
            let next = if consumed < total then Some (Printf.sprintf "tm1|%s|%s|%d" (timeline_scope_key scope) version consumed) else None in
            Ok (items,next))))
;;

let get_timeline_children snapshot ~parent ~limit ~after =
  timeline_direct_members snapshot (Parent_children parent) ~parent ~limit ~after
;;

let get_timeline_filtered_preview_children snapshot ~parent ~limit ~after =
  timeline_direct_members ~preview_fallback:true snapshot (Parent_children parent) ~parent ~limit ~after
;;

let get_timeline_roots snapshot ~page ~limit ~after =
  Result.map (fun (items,next) ->
    List.map (fun (item : Types.child_member) -> Types.{block=item.block; revision=item.revision;depth=0;parent=page}) items,next)
    (timeline_direct_members snapshot (Page_roots page) ~parent:page ~limit ~after)
;;

let timeline_filter_matches ~tags ~statuses (record : Types.block_record) =
  List.exists (fun tag -> List.exists (Graph.Uuid.equal tag) tags) record.block.tags
  || match record.task_status with
     | Some (Status_uuid uuid) -> List.exists (Graph.Uuid.equal uuid) statuses
     | Some (Legacy_status_ident _) | None -> false
;;

let get_timeline_roots_through_grandchildren snapshot ~page ~tags ~statuses ~limit ~after =
  let ( let* ) = Result.bind in
  let invalid = Error (Types.Invalid_read_request "invalid filtered Timeline position or limits") in
  if not (valid_page_limit limit) || List.compare_length_with tags 200 > 0
     || List.compare_length_with statuses 200 > 0 then invalid else
  let root_scope = Page_roots page in
  let* roots_version = timeline_scope_version snapshot root_scope in
  let* coverage = timeline_scope_version snapshot Journal_root_and_descendant_membership in
  let query = Digest.to_hex (Digest.string (String.concat ":"
    (Graph.Uuid.to_string page :: List.map Graph.Uuid.to_string tags @ ["status"]
     @ List.map Graph.Uuid.to_string statuses))) in
  let position root child grandchild =
    Printf.sprintf "tf1|%s|%s|%s|%d|%d|%d" query roots_version coverage root child grandchild in
  let* root, child, grandchild = match after with
    | None -> Ok (0, -1, -1)
    | Some cursor ->
      (match String.split_on_char '|' cursor with
       | ["tf1"; key; roots; membership; root; child; grandchild] when key = query ->
         if roots <> roots_version || membership <> coverage then Error Types.Stale_read_cursor
         else (match int_of_string_opt root, int_of_string_opt child, int_of_string_opt grandchild with
           | Some root, Some child, Some grandchild
             when root >= 0 && root <= maximum_cursor_offset && child >= -1
               && child <= maximum_cursor_offset && grandchild >= -1
               && grandchild <= maximum_cursor_offset -> Ok (root, child, grandchild)
           | _ -> invalid)
       | _ -> invalid) in
  let ordinary_steps = 16 and wide_steps = 256 in
  let wide = ref false and examined_total = ref 0 in
  let candidate_budget = (3 * maximum_cursor_offset) + wide_steps in
  let exception Candidate_budget_spent in
  let context = lazy (read_context snapshot) in
  let read cache parent offset =
    let candidates = match !cache with
      | Some (previous, result) when Graph.Uuid.equal previous parent -> result
      | _ ->
        if !examined_total + maximum_cursor_offset > candidate_budget then
          raise_notrace Candidate_budget_spent;
        let charge examined =
          wide := !wide || examined = maximum_cursor_offset;
          examined_total := !examined_total + examined in
        let result = timeline_direct_candidates ~charge ~truncate:true snapshot parent in
        cache := Some (parent, result);
        result in
    match candidates with
    | None -> Error Types.Read_limit_exceeded
    | Some candidates ->
      let total = Rrbvec.length candidates in
      if offset > total then invalid else
      let one = Option.bind (Rrbvec.nth_opt candidates offset) (fun candidate ->
        Option.map (fun block -> Types.{block; revision=logical_block_revision candidate.tree_uuid (Some block)})
          (read_block (Lazy.force context) candidate.tree_uuid)) in
      Ok (one, offset + 1 < total) in
  let roots_cache = ref None and children_cache = ref None and grandchildren_cache = ref None in
  let matches = timeline_filter_matches ~tags ~statuses in
  let resume = ref ([], root, child, grandchild) in
  let rec scan fuel remaining items root child grandchild =
    resume := (items, root, child, grandchild);
    if remaining = 0 || fuel = 0
       || (fuel <= wide_steps - ordinary_steps && not !wide)
    then Ok (List.rev items, Some (position root child grandchild))
    else
      let* item, more_roots = read roots_cache page root in
      let advance items remaining =
        if more_roots then scan (fuel - 1) remaining items (root + 1) (-1) (-1)
        else Ok (List.rev items, None) in
      match item with
      | None -> advance items remaining
      | Some root_item when not (Graph.Uuid.equal root_item.block.block.page page) -> advance items remaining
      | Some root_item ->
        let hit () = advance
          (Types.{block=root_item.block;revision=root_item.revision;depth=0;parent=page} :: items)
          (remaining - 1) in
        if child = -1 && matches root_item.block then hit () else
        let child = max 0 child in
        let parent = root_item.block.block.uuid in
        let* item, siblings = read children_cache parent child in
        let advance_child () =
          if siblings then scan (fuel - 1) remaining items root (child + 1) (-1)
          else advance items remaining in
        match item with
        | None -> advance_child ()
        | Some item when not (Graph.Uuid.equal item.block.block.page page) -> advance_child ()
        | Some item ->
          if grandchild = -1 && matches item.block then hit () else
          let grandchild = max 0 grandchild in
          let parent = item.block.block.uuid in
          let* item, more = read grandchildren_cache parent grandchild in
          match item with
          | Some item when Graph.Uuid.equal item.block.block.page page && matches item.block -> hit ()
          | _ when more -> scan (fuel - 1) remaining items root child (grandchild + 1)
          | _ -> advance_child () in
  with_snapshot_read snapshot (fun _ ->
    try scan wide_steps limit [] root child grandchild with
    | Candidate_budget_spent ->
      let items, root, child, grandchild = !resume in
      Ok (List.rev items, Some (position root child grandchild)))
;;

let ordinary_timeline_block ~page (block : Graph.block) =
  Graph.Uuid.equal block.page page
  && not (List.exists (fun (property : Graph.property_summary) ->
    property.ident = "logseq.property/created-from-property" && property.values <> [])
    block.properties)
;;

let visible_timeline_root (block : Graph.block) =
  String.trim block.title <> "" || block.tags <> []
  || List.exists (fun (property : Graph.property_summary) ->
    List.exists (function
      | Graph.Asset_value _ -> true
      | Node_value _ | Entity_value _ -> property.ident = "logseq.property/asset"
      | String_value value -> property.ident = "logseq.property.asset/type" && String.trim value <> ""
      | _ -> false) property.values) block.properties
;;

let maximum_unread_blocks = 10_000

let logical_unread_roots snapshot ~page ~since_ms ~tags ~statuses ~block_budget =
  let context = read_context snapshot in
  let cache = timeline_tree_cache (Option.get snapshot.authoritative_database) in
  let remaining = ref block_budget and roots = ref Rrbvec.empty in
  let seen = Hashtbl.create 64 in
  let children parent =
    if !remaining = 0 then Seq.empty
    else
      tree_child_uuids snapshot cache parent
      |> Seq.filter_map (fun uuid ->
        if Hashtbl.mem seen uuid then None
        else match logical_tree_candidate snapshot cache uuid with
          | Some candidate when Graph.Uuid.equal candidate.tree_parent parent ->
            Hashtbl.add seen uuid ();
            (match read_block context uuid with
             | Some record when Graph.Uuid.equal record.block.page page ->
               decr remaining;
               if !remaining mod maximum_read_page_size = 0 then Eio.Fiber.yield ();
               Some record
             | _ -> None)
          | _ -> None) in
  let visit_group (root : Types.block_record) =
    let changed = ref false and matches = ref (tags = [] && statuses = []) in
    let inspect depth ordinary (record : Types.block_record) =
      if depth <= 2 && timeline_filter_matches ~tags ~statuses record then matches := true;
      if ordinary && record.block.updated_at_ms > since_ms then changed := true in
    let rec visit = function
      | [] -> ()
      | _ when !remaining = 0 -> ()
      | (depth, ordinary, candidates) :: rest ->
        match candidates () with
        | Seq.Nil -> visit rest
        | Seq.Cons ((record : Types.block_record), siblings) ->
          let pending = (depth, ordinary, siblings) :: rest in
          let ordinary = ordinary && ordinary_timeline_block ~page record.block in
          inspect depth ordinary record;
          if ordinary || depth < 2 then
            visit ((depth + 1, ordinary, children record.block.uuid) :: pending)
          else visit pending in
    inspect 0 true root;
    visit [1, true, children root.block.uuid];
    if !changed && !matches then roots := Rrbvec.push_back !roots root.block.uuid in
  let rec visit_roots candidates =
    if !remaining > 0 then
      match candidates () with
      | Seq.Nil -> ()
      | Seq.Cons ((root : Types.block_record), siblings) ->
        if ordinary_timeline_block ~page root.block && visible_timeline_root root.block then
          visit_group root;
        visit_roots siblings in
  visit_roots (children page);
  !roots, !remaining
;;

let indexed_unread_roots snapshot ~page ~since_ms ~block_budget page_entity =
  let database = Option.get snapshot.authoritative_database in
  let members () =
    Datascript.datoms database Datascript.Avet ~a:"block/page" ~v:(Datascript.Ref page_entity) ()
    |> Seq.take block_budget in
  let selected = Hashtbl.create 64 in
  members () |> Seq.iter (fun (d : Datascript.datom) -> Hashtbl.replace selected d.e ());
  let context = read_context snapshot in
  let roots = ref Rrbvec.empty and seen = Hashtbl.create 64 in
  let rec ascend ~first entity =
    if Hashtbl.mem selected entity && not (Hashtbl.mem seen entity) then (
      let datoms = entity_datoms database entity in
      let field = one_in_datoms datoms in
      let changed () =
        let updated = Option.bind (field "block/updated-at") int_of_value in
        Int64.of_int (Option.value updated ~default:0) > since_ms in
      if not first || changed () then (
        Hashtbl.add seen entity ();
        if Hashtbl.length seen mod maximum_read_page_size = 0 then Eio.Fiber.yield ();
        match field "block/page", field "block/parent", field "block/uuid",
              field "block/title", field "block/order" with
        | Some (Ref owner), Some (Ref parent), Some (Uuid raw), Some (String title), Some (String _)
          when owner = page_entity ->
          let root = parent = page_entity in
          let visible uuid =
            if (root && String.trim title = "")
               || values_in_datoms datoms "logseq.property/created-from-property" <> []
            then (match read_block context uuid with
              | Some record -> ordinary_timeline_block ~page record.block
                               && (not root || visible_timeline_root record.block)
              | None -> false)
            else true in
          (match Graph.Uuid.of_string raw with
           | Ok uuid when visible uuid ->
             if root then roots := Rrbvec.push_back !roots uuid else ascend ~first:false parent
           | _ -> ())
        | _ -> ())) in
  let updates =
    Datascript.seek_datoms database Datascript.Avet ~a:"block/updated-at"
      ~v:(Datascript.Int64 (Int64.succ since_ms)) ()
    |> Seq.take_while (fun (d : Datascript.datom) -> d.a = "block/updated-at") in
  let rec scan_updates fuel candidates =
    match candidates () with
    | Seq.Nil -> ()
    | Seq.Cons _ when fuel = 0 ->
      members () |> Seq.iter (fun (d : Datascript.datom) -> ascend ~first:true d.e)
    | Seq.Cons ((datom : Datascript.datom), rest) ->
      ascend ~first:true datom.e;
      scan_updates (fuel - 1) rest in
  scan_updates maximum_unread_blocks updates;
  !roots, block_budget - Hashtbl.length selected
;;

let get_timeline_unread_roots snapshot ~page ~since_ms ~tags ~statuses ~block_budget ~limit ~after =
  let ( let* ) = Result.bind in
  if not (valid_page_limit limit) || block_budget <= 0 || block_budget > maximum_unread_blocks
     || List.compare_length_with tags 200 > 0 || List.compare_length_with statuses 200 > 0
  then Error (Types.Invalid_read_request "invalid Timeline unread limits")
  else with_snapshot_read snapshot (fun snapshot ->
    let scope = Page_roots page in
    let* _ = timeline_version_at snapshot scope in
    let database = Option.get snapshot.authoritative_database in
    let version = state_digest (snapshot.version, page, since_ms, tags, statuses, block_budget) in
    let logical_version = "logical:" ^ version in
    let indexed_version = "indexed:" ^ version in
    let can_index =
      tags = [] && statuses = [] && snapshot.outbox = Some []
      && since_ms >= 0L && since_ms < Int64.max_int
      && List.for_all (Datascript.Schema.schema_attr_is_avet_accessible database.schema)
           ["block/updated-at"; "block/page"] in
    let resume_logical =
      Option.is_some after && Result.is_ok (timeline_member_offset scope logical_version after) in
    let indexed_page = if can_index && not resume_logical then entity_of_uuid database page else None in
    let version = if Option.is_some indexed_page then indexed_version else logical_version in
    let* offset = timeline_member_offset scope version after in
    let cache = snapshot.owner.unread_continuation in
    let roots, remaining = match after, Atomic.get cache with
      | Some _, Some (key, results) when key = version -> results
      | _ ->
        let results = match indexed_page with
          | Some entity -> indexed_unread_roots snapshot ~page ~since_ms ~block_budget entity
          | None -> logical_unread_roots snapshot ~page ~since_ms ~tags ~statuses ~block_budget in
        if Rrbvec.length (fst results) > limit then Atomic.set cache (Some (version, results));
        results in
    let total = Rrbvec.length roots in
    if offset > total then Error (Types.Invalid_read_request "unread offset exceeds scope")
    else
      let count = min limit (total - offset) in
      let items = List.init count (fun i -> Rrbvec.nth roots (offset + i)) in
      let consumed = offset + count in
      let next = if consumed < total then Some (Printf.sprintf "tm1|%s|%s|%d"
        (timeline_scope_key scope) version consumed) else None in
      Ok (items, next, remaining))
;;

exception Timeline_proof_limit

let maintain_timeline_scopes database (before : snapshot) (after : snapshot) =
  if database.timeline_proof_available then (
    let old_db = Option.get before.authoritative_database in
    let new_db = Option.get after.authoritative_database in
    let visited = Hashtbl.create 64 in
    let ancestry_visited = Hashtbl.create 64 in
    let pending = ref [] in
    let enqueue sequence = pending := sequence :: !pending in
    let entity_jobs db datoms forced =
      Seq.filter_map (fun (datom : Datascript.datom) ->
        Option.map (fun uuid -> uuid, forced) (uuid_of_entity db datom.e)) datoms
    in
    let changed_datoms =
      if old_db == new_db then Seq.empty
      else !(database.authoritative_reports) |> List.to_seq
        |> Seq.filter (fun (report : Datascript.tx_report) -> report.db_after.max_tx > old_db.max_tx)
        |> Seq.flat_map (fun (report : Datascript.tx_report) -> List.to_seq report.tx_data)
    in
    let raw_parents = Hashtbl.create 16 in
    let add_raw_parent uuid =
      let key = Graph.Uuid.to_string uuid in
      if not (Hashtbl.mem raw_parents key) then (
        Hashtbl.add raw_parents key ();
        enqueue (Seq.return (uuid, false))) in
    let add_authoritative_parent db entity =
      Option.iter add_raw_parent (uuid_of_entity db entity) in
    Seq.iter (fun (datom : Datascript.datom) ->
      List.iter (fun db ->
        match datom.a, datom.v with
        | "block/parent", Datascript.Ref entity -> add_authoritative_parent db entity
        | "block/uuid", _ ->
          add_authoritative_parent db datom.e;
          (match one db datom.e "block/parent" with
           | Some (Datascript.Ref entity) -> add_authoritative_parent db entity
           | _ -> ())
        | _ -> ()) [old_db; new_db]) changed_datoms;
    let revoked_identities = Hashtbl.create 16 in
    Seq.iter (fun (datom : Datascript.datom) ->
      if datom.a = "block/uuid" && not datom.added then
        Option.iter (fun uuid -> Hashtbl.replace revoked_identities (Graph.Uuid.to_string uuid) ())
          (uuid_of_entity old_db datom.e)) changed_datoms;
    enqueue (entity_jobs old_db changed_datoms false);
    enqueue (entity_jobs new_db changed_datoms false);
    let reaction_jobs db =
      Seq.filter_map
        (fun (datom : Datascript.datom) ->
          Option.bind (reaction_target_of_datom db datom) (fun target ->
            Option.map (fun uuid -> uuid, false) (uuid_of_entity db target)))
        changed_datoms
    in
    enqueue (reaction_jobs old_db);
    enqueue (reaction_jobs new_db);
    let index records = List.fold_left (fun map (record : outbox_record) ->
      Uuid_map.add (Graph.Uuid.to_string record.mutation_id) record map) Uuid_map.empty records in
    let old_records = index (Option.get before.outbox) and new_records = index (Option.get after.outbox) in
    let record_jobs (record : outbox_record) =
      Seq.map (fun uuid -> uuid, false)
        (Seq.append (List.to_seq record.effect_footprint.block_uuids)
           (List.to_seq record.effect_footprint.page_uuids))
    in
    let raw_overlay_source = function
      | None -> None
      | Some (record : outbox_record) ->
        let blocks = if record_is_logically_active record then record.effect_footprint.block_uuids else [] in
        let shadows = if record_has_active_dependency_shadows record
          then List.map (fun shadow -> shadow.shadow_parent, shadow.shadow_block_uuid)
            record.dependency_shadows.shadow_blocks else [] in
        if blocks = [] && shadows = [] then None
        else Some (children_effect_parents record, blocks, shadows) in
    Uuid_map.merge (fun _ old current ->
      if old <> current then (
        Option.iter (fun record -> enqueue (record_jobs record)) old;
        Option.iter (fun record -> enqueue (record_jobs record)) current;
        let old_source = raw_overlay_source old and new_source = raw_overlay_source current in
        if old_source <> new_source then
          List.iter (Option.iter (fun (parents, _, _) -> List.iter add_raw_parent parents))
            [old_source; new_source]);
      None) old_records new_records |> ignore;
    if old_db != new_db then (
      let add_logical_dependents _ (record : outbox_record) =
        if record_is_logically_active record then enqueue (record_jobs record);
        if record_has_active_dependency_shadows record then (
          enqueue (List.to_seq record.dependency_shadows.shadow_blocks
            |> Seq.map (fun shadow -> shadow.shadow_block_uuid, false));
          enqueue (List.to_seq record.dependency_shadows.shadow_pages
            |> Seq.map (fun shadow -> shadow.shadow_page_uuid, false)))
      in
      Uuid_map.iter add_logical_dependents old_records;
      Uuid_map.iter add_logical_dependents new_records);
    let reference_attributes db = Datascript.schema db |> List.filter_map (fun (attribute,(schema : Datascript.schema_attr)) ->
      if schema.value_type = Some Datascript.RefType && attribute <> "block/parent" && attribute <> "block/page"
      then Some attribute else None) in
    let databases = [old_db, reference_attributes old_db; new_db, reference_attributes new_db] in
    let old_context = ref (read_context before) and new_context = ref (read_context after) in
    let batch_size = 128 in
    let in_batch = ref 0 in
    let next_contexts () =
      if !in_batch = batch_size then (
        old_context := read_context before;
        new_context := read_context after;
        in_batch := 0);
      incr in_batch;
      !old_context, !new_context
    in
    try
      if database.timeline_serial = Int.max_int then raise Timeline_proof_limit;
      let serial = database.timeline_serial + 1 in
      let versions = Array.copy database.timeline_versions in
      let mark scope =
        let key = timeline_scope_key scope in
        let bucket = timeline_bucket key in
        let history = versions.(bucket) in
        if Uuid_map.find_opt key history.versions <> Some serial then (
          let present = Uuid_map.mem key history.versions in
          let history =
            if not present && history.count = 64 then
              { versions = Uuid_map.empty; count = 0; retirement = serial }
            else history in
          versions.(bucket) <-
            { history with
              versions = Uuid_map.add key serial history.versions
            ; count = history.count + if present then 0 else 1 })
      in
      let mark_parent parent = mark (Parent_children parent); mark (Page_roots parent) in
      let parent_of = function None -> None | Some (record : Types.block_record) -> Some record.block.parent in
      let tag_titles context tags = List.filter_map (fun uuid ->
        Option.map (fun (page : Types.page_record) -> uuid,page.page.title) (read_page context uuid)) tags in
      let block_dto context value = Option.map (fun (record : Types.block_record) -> record,tag_titles context record.block.tags) value in
      let journal_dto context = function
        | Some (page : Types.page_record) when not page.page.recycled ->
          (match page.page.kind with Graph.Journal_page _ -> Some (page,tag_titles context page.page.tags) | _ -> None)
        | _ -> None in
      let rec take () =
        match !pending with
        | [] -> None
        | sequence :: rest ->
          (match sequence () with
           | Seq.Nil -> pending := rest; take ()
           | Seq.Cons (job, tail) -> pending := tail :: rest; Some job)
      in
      let rec drain () =
        match take () with
        | None -> ()
        | Some (uuid, forced) ->
          let key = Graph.Uuid.to_string uuid in
          let fresh = not (Hashtbl.mem visited key) in
          let fresh_ancestry = forced && not (Hashtbl.mem ancestry_visited key) in
          if fresh || fresh_ancestry then (
            let old_context, new_context = next_contexts () in
            let old_block = read_block old_context uuid and new_block = read_block new_context uuid in
            let old_page = read_page old_context uuid and new_page = read_page new_context uuid in
            if fresh then (
              Hashtbl.add visited key ();
              let revoked = Hashtbl.mem revoked_identities key in
              if revoked || block_dto old_context old_block <> block_dto new_context new_block then
                List.iter mark_parent (List.filter_map Fun.id [parent_of old_block;parent_of new_block]);
              let candidate context = function
                | Some (record : Types.block_record) ->
                  let page = record.block.page in
                  let rec path remaining parent ancestors =
                    if Graph.Uuid.equal parent page then Some ancestors
                    else if remaining = 0 then None
                    else match read_block context parent with
                      | Some ancestor when Graph.Uuid.equal ancestor.block.page page ->
                        path (remaining - 1) ancestor.block.parent (parent :: ancestors)
                      | _ -> None in
                  Option.bind (path 2 record.block.parent []) (fun ancestors ->
                    Option.map (fun _ -> page, ancestors, record.block.order, record.block.tags, record.task_status)
                      (journal_dto context (read_page context page)))
                | _ -> None in
              let old_candidate = candidate old_context old_block
              and new_candidate = candidate new_context new_block in
              let changed old_candidate new_candidate =
                old_candidate <> new_candidate
                || (revoked && (Option.is_some old_candidate || Option.is_some new_candidate)) in
              let root_only = function Some (_, [], _, _, _) as candidate -> candidate | _ -> None in
              if changed old_candidate new_candidate then mark Journal_root_and_descendant_membership;
              if changed (root_only old_candidate) (root_only new_candidate) then mark Journal_root_membership;
              let old_journal = journal_dto old_context old_page
              and new_journal = journal_dto new_context new_page in
              let scans_children journal = function
                | Some (_, ([] | [_]), _, _, _) -> true
                | _ -> Option.is_some journal in
              if Hashtbl.mem raw_parents key
                 && (scans_children old_journal old_candidate || scans_children new_journal new_candidate)
              then mark Journal_root_and_descendant_membership;
              if old_journal <> new_journal
                 || (revoked && (Option.is_some old_journal || Option.is_some new_journal))
              then (mark Journal_index; mark Journal_root_membership; mark Journal_root_and_descendant_membership));
            let rendered_title = function None -> None | Some (page : Types.page_record) -> Some page.page.title in
            let title_changed = rendered_title old_page <> rendered_title new_page in
            let deleted db = Option.bind (entity_of_uuid db uuid) (fun entity -> one db entity "logseq.property/deleted-at") in
            let ancestry block = Option.map (fun (record : Types.block_record) -> record.block.parent,record.block.page) block in
            let ancestor_changed = deleted old_db <> deleted new_db || ancestry old_block <> ancestry new_block in
            let expand_ancestry = (forced || ancestor_changed) && not (Hashtbl.mem ancestry_visited key) in
            if expand_ancestry then Hashtbl.add ancestry_visited key ();
            let entity_payload db = Option.map (entity_datoms db) (entity_of_uuid db uuid) in
            let is_bot_author db = bot_page_exists db uuid in
            let expand_references = fresh && (old_block <> new_block || old_page <> new_page
              || (Option.is_none old_block && Option.is_none new_block
                  && Option.is_none old_page && Option.is_none new_page)
              || Hashtbl.mem revoked_identities key || entity_payload old_db <> entity_payload new_db
              || is_bot_author old_db <> is_bot_author new_db) in
            List.iter (fun (db, attributes) ->
              match entity_of_uuid db uuid with None -> () | Some entity ->
                if expand_references then (
                  let inspect_refs attribute = enqueue (entity_jobs db
                    (Datascript.datoms db Datascript.Avet ~a:attribute ~v:(Datascript.Ref entity) ()) false) in
                  List.iter inspect_refs attributes;
                  if title_changed then inspect_refs "block/page";
                  Option.iter (fun ident -> enqueue (entity_jobs db
                    (Datascript.datoms db Datascript.Aevt ~a:ident ()) false))
                    (Option.bind (one db entity "db/ident") ident_of_value));
                if expand_ancestry then (
                  let children = Datascript.datoms db Datascript.Avet ~a:"block/parent" ~v:(Datascript.Ref entity) () in
                  (match children () with
                   | Seq.Nil -> ()
                   | Seq.Cons _ ->
                     mark_parent uuid;
                     List.iter mark_parent (List.filter_map Fun.id [parent_of old_block;parent_of new_block]));
                  enqueue (entity_jobs db children true))) databases);
          drain ()
      in
      drain ();
      database.timeline_versions <- versions;
      database.timeline_serial <- serial
    with Timeline_proof_limit -> database.timeline_proof_available <- false)
;;

let refresh_queryable_outbox database =
  let before = { (snapshot_of_database database) with authoritative_database = Some database.timeline_authoritative } in
  let outbox, block_effects, page_effects, children_effects = queryable_outbox_root database.outbox in
  database.queryable_outbox <- outbox;
  database.queryable_block_effects <- block_effects;
  database.queryable_page_effects <- page_effects;
  database.queryable_children_effects <- children_effects;
  let after = snapshot_of_database database in
  maintain_timeline_scopes database before after;
  database.timeline_authoritative <- authoritative_database database
;;

let listen database =
  Eio.Mutex.use_rw ~protect:true database.lock (fun () ->
    if database.closed
    then Error Types.Listen_database_closed
    else (
      let subscription =
        { owner = database
        ; events = Eio.Stream.create database.dependencies.limits.dispatcher_capacity
        ; subscription_state = initial_subscription_state ()
        ; notify = None
        ; callback_waiters = []
        }
      in
      database.subscriptions <- subscription :: database.subscriptions;
      let snapshot = snapshot_of_database database in
      database.snapshots <- snapshot :: database.snapshots;
      Ok (subscription, snapshot)))
;;

let finish_subscription_callback (subscription : subscription) =
  let waiters =
    Eio.Mutex.use_rw ~protect:true subscription.owner.lock (fun () ->
      match step_subscription_locked subscription Finish_callback with
      | [ Resolve_callback_drains ] ->
        let waiters = subscription.callback_waiters in
        subscription.callback_waiters <- [];
        waiters
      | _ -> assert false)
  in
  List.iter (fun resolver -> Eio.Promise.resolve resolver ()) waiters
;;

let rec deliver_subscription subscription =
  match Eio.Stream.take subscription.events with
  | None -> ()
  | Some change ->
    let callback =
      Eio.Mutex.use_rw ~protect:true subscription.owner.lock (fun () ->
        match step_subscription_locked subscription Admit_callback with
        | [ Invoke_callback ] -> Some (Option.get subscription.notify)
        | [] -> None
        | _ -> assert false)
    in
    Option.iter
      (fun callback ->
         Fun.protect ~finally:(fun () -> finish_subscription_callback subscription) (fun () ->
           Eio.Fiber.with_binding current_callback_subscription subscription (fun () ->
             try callback change with
             | _ -> ())))
      callback;
    if Live_subscription.is_live subscription.subscription_state
    then deliver_subscription subscription
;;

let activate_subscription (subscription : subscription) ~notify =
  Eio.Mutex.use_rw ~protect:true subscription.owner.lock (fun () ->
    let event = Live_subscription.Activate { owner_closed = subscription.owner.closed } in
    match step_subscription_locked subscription event with
    | [ Reject_activation error ] -> Error error
    | [ Start_delivery ] ->
      subscription.notify <- Some notify;
      Eio.Fiber.fork_daemon ~sw:subscription.owner.sw (fun () ->
        deliver_subscription subscription;
        `Stop_daemon);
      Ok ()
    | _ -> assert false)
;;

let unlisten (subscription : subscription) =
  let from_callback =
    Option.exists
      (fun current -> current == subscription)
      (Eio.Fiber.get current_callback_subscription)
  in
  let signal, waiter =
    Eio.Mutex.use_rw ~protect:true subscription.owner.lock (fun () ->
      stop_subscription_locked subscription (Unlisten { from_callback }))
  in
  if signal then signal_subscription_stop subscription;
  Option.iter Eio.Promise.await waiter
;;

let duplicate_by equal values =
  let rec loop seen = function
    | [] -> None
    | value :: rest ->
      if List.exists (equal value) seen then Some value else loop (value :: seen) rest
  in
  loop [] values
;;

let equal_scope (Types.Children_revision left) (Types.Children_revision right) =
  Graph.Uuid.equal left right
;;

let write_precondition ~blocks ~pages ~scopes =
  match duplicate_by (fun (left, _) (right, _) -> Graph.Uuid.equal left right) blocks with
  | Some (uuid, _) -> Error (Types.Duplicate_block_precondition uuid)
  | None ->
    (match
       duplicate_by (fun (left, _) (right, _) -> Graph.Uuid.equal left right) pages
     with
     | Some (uuid, _) -> Error (Types.Duplicate_page_precondition uuid)
     | None ->
       (match
          duplicate_by (fun (left, _) (right, _) -> equal_scope left right) scopes
        with
        | Some (scope, _) -> Error (Types.Duplicate_scope_precondition scope)
        | None -> Ok { blocks; pages; scopes }))
;;

let mutation_introduced_uuids (record:outbox_record) = match record.mutation with
  | Types.Append_journal{root;_}->
    (if record.append_create then record.effect_footprint.page_uuids else [])
    @ (append_uuids root)
  | Types.Insert_blocks { tree; _ } -> Outliner.Tree.uuids tree
  | Create_journal_page { page; _ } -> [ page ]
  | Save_block _
  | Publish_asset _
  | Set_asset_reference _
  | Delete_blocks _
  | Set_task_status _
  | Clear_task_status _ -> []
;;

let append_identity_present (snapshot:snapshot) uuid =
  let introduced index =
    Uuid_map.find_opt(Graph.Uuid.to_string uuid)index |> Option.value ~default:Rrbvec.empty
    |> Rrbvec.exists(fun(record:outbox_record)->record_is_logically_active record
      && List.exists(Graph.Uuid.equal uuid)(mutation_introduced_uuids record)) in
  entity_of_uuid (Option.get snapshot.authoritative_database)uuid<>None
  || introduced(Option.get snapshot.block_effects) || introduced(Option.get snapshot.page_effects)
;;

let authoritative_append_page snapshot day =
  indexed_journal_candidates snapshot ~from_day:day ~upper_day:day ~locals:Uuid_map.empty
  |> Seq.find_map(fun candidate->
    match page_of_database (Option.get snapshot.authoritative_database)candidate.uuid with
    | Some page when not page.page.recycled ->Some candidate.uuid
    | _->None)
;;

let resolve_append_page snapshot ~candidate ~day =
  match authoritative_append_page snapshot day with
  | Some page->page
  | None->
    let chosen=Uuid_map.fold(fun _ effects chosen->
      Rrbvec.fold_left(fun chosen (record:outbox_record)->
        let page=match record.mutation with
          | Types.Create_journal_page{page;journal_day;_} when record_is_logically_active record && journal_day=day ->Some page
          | Append_journal{journal_day;_} when record_is_logically_active record && journal_day=day ->
            Some(List.hd record.effect_footprint.page_uuids)
          | _->None in
        match page with
        | Some page when Option.exists(fun(value:Types.page_record)->not value.page.recycled)(logical_page_at snapshot page)->
          (match chosen with None->Some page|Some old->Some(if Graph.Uuid.compare old page<0 then old else page))
        | _->chosen) chosen effects) (Option.get snapshot.page_effects) None in
    Option.value chosen ~default:candidate
;;

let mutation_id = Overlay_planner.mutation_id
let operation_of_mutation = Overlay_planner.operation

let uuid_lookup uuid =
  Datascript.Lookup_ref ("block/uuid", Datascript.Uuid (Graph.Uuid.to_string uuid))
;;

let uuid_temp prefix uuid = Datascript.Temp_id (prefix ^ ":" ^ Graph.Uuid.to_string uuid)

let tree_orders lower tree =
  let rec assign orders order (tree:Types.block_tree) =
    let orders=Uuid_map.add(Graph.Uuid.to_string tree.uuid)order orders in
    List.fold_left2 assign orders
      (Outliner_order.generate_n ~lower:None ~upper:None(List.length tree.children))tree.children in
  assign Uuid_map.empty(Outliner_order.generate ~lower ~upper:None)tree
;;

let append_orders lower root =
  let rec assign orders order (node:Types.append_node) =
    let orders=Uuid_map.add(Graph.Uuid.to_string node.uuid)order orders in
    fst(Rrbvec.fold_left(fun(orders,lower)child->
      let order=Outliner_order.generate ~lower ~upper:None in assign orders order child,Some order)
      (orders,None)node.children) in
  assign Uuid_map.empty(Outliner_order.generate ~lower ~upper:None)root
;;

let insertion_orders ?append_parent context = function
  | Types.Append_journal{page;journal_day;root;_}->
    let lower=match append_parent with Some(_,lower)->lower|None->
      let parent=resolve_append_page context.read_snapshot ~candidate:page ~day:journal_day in
      snd(read_siblings context parent) in
    append_orders lower root
  | Types.Insert_blocks{parent;tree;_}->tree_orders(snd(read_siblings context parent))tree
  | _->Uuid_map.empty
;;

module Asset_descriptor = Logseq_db_types.Asset_descriptor

let authoritative_asset_descriptor_at snapshot uuid =
  let database = Option.get snapshot.authoritative_database in
  match entity_of_uuid database uuid, entity_of_ident database "logseq.class/Asset" with
  | Some entity, Some asset_class
    when (not (block_is_tombstoned snapshot uuid))
         && one database entity "logseq.property/deleted-at" = None
         && entity_has_ref database entity "block/tags" asset_class ->
    let text field =
      Option.bind (one database entity ("logseq.property.asset/" ^ field)) string_of_value
    in
    let number field =
      Option.bind (one database entity ("logseq.property.asset/" ^ field)) int_of_value
    in
    let remote =
      match one database entity "logseq.property.asset/remote-metadata" with
      | None -> Ok None
      | Some (Datascript.Map fields) ->
        (match
           ( List.assoc_opt (Datascript.Keyword "checksum") fields
           , List.assoc_opt (Datascript.Keyword "type") fields )
         with
         | Some (String checksum), Some (String file_type) ->
           Asset_descriptor.version ~checksum ~file_type |> Result.map Option.some
         | _ -> Error "Malformed remote asset metadata")
      | Some _ -> Error "Malformed remote asset metadata"
    in
    let source =
      match text "external-url" with
      | Some url when url <> "" -> Ok (Asset_descriptor.External url)
      | Some _ | None ->
        Result.map (fun version -> Asset_descriptor.Managed version) remote
    in
    Result.bind source (fun source ->
      Asset_descriptor.create
        ~uuid
        ~source
        ~current_checksum:(text "checksum")
        ~size:(Option.map Int64.of_int (number "size"))
        ~dimensions:
          (match number "width", number "height" with
           | Some w, Some h -> Some (w, h)
           | _ -> None))
    |> Result.map Option.some
    |> Result.map_error (fun message ->
      Types.Invalid_read_request ("Asset " ^ Graph.Uuid.to_string uuid ^ ": " ^ message))
  | _ -> Ok None
;;

let asset_descriptor_at snapshot uuid =
  if block_is_tombstoned snapshot uuid
  then Ok None
  else (
    let effects =
      Uuid_map.find_opt (Graph.Uuid.to_string uuid) (Option.get snapshot.block_effects)
      |> Option.value ~default:Rrbvec.empty
    in
    Rrbvec.fold_left
      (fun current (record : outbox_record) ->
         if not (record_is_logically_active record)
         then current
         else (
           match record.mutation with
           | Types.Insert_blocks { tree; asset = Some asset; _ }
             when Graph.Uuid.equal tree.uuid uuid ->
             Asset_descriptor.create
               ~uuid
               ~source:(Managed None)
               ~current_checksum:(Some asset.version.checksum)
               ~size:(Some asset.size)
               ~dimensions:None
             |> Result.map Option.some
             |> Result.map_error (fun message -> Types.Invalid_read_request message)
           | Types.Append_journal { root; asset = Some asset; _ }
             when Graph.Uuid.equal root.uuid uuid ->
             Asset_descriptor.create
               ~uuid
               ~source:(Managed None)
               ~current_checksum:(Some asset.version.checksum)
               ~size:(Some asset.size)
               ~dimensions:None
             |> Result.map Option.some
             |> Result.map_error (fun message -> Types.Invalid_read_request message)
           | Types.Publish_asset { block; version; _ } when Graph.Uuid.equal block uuid ->
             Result.bind current (function
               | Some descriptor when descriptor.current_checksum = Some version.checksum
                 ->
                 Asset_descriptor.create
                   ~uuid
                   ~source:(Managed (Some version))
                   ~current_checksum:descriptor.current_checksum
                   ~size:descriptor.size
                   ~dimensions:descriptor.dimensions
                 |> Result.map Option.some
                 |> Result.map_error (fun message -> Types.Invalid_read_request message)
               | other -> Ok other)
           | _ -> current))
      (authoritative_asset_descriptor_at snapshot uuid)
      effects)
;;

let authoritative_asset_version database uuid =
  Option.bind (entity_of_uuid database uuid) (fun entity ->
    match
      ( one database entity "logseq.property.asset/type"
      , one database entity "logseq.property.asset/checksum" )
    with
    | Some (Datascript.String file_type), Some (Datascript.String checksum) ->
      Result.to_option (Asset_descriptor.version ~checksum ~file_type)
    | _ -> None)
;;

let current_asset_version snapshot uuid =
  let effects =
    Uuid_map.find_opt (Graph.Uuid.to_string uuid) (Option.get snapshot.block_effects)
    |> Option.value ~default:Rrbvec.empty
  in
  Rrbvec.fold_left
    (fun version (record : outbox_record) ->
       if not (record_is_logically_active record)
       then version
       else (
         match record.mutation with
         | Types.Insert_blocks { tree; asset = Some asset; _ }
           when Graph.Uuid.equal tree.uuid uuid -> Some asset.version
         | Types.Append_journal { root; asset = Some asset; _ }
           when Graph.Uuid.equal root.uuid uuid -> Some asset.version
         | _ -> version))
    (authoritative_asset_version (Option.get snapshot.authoritative_database) uuid)
    effects
;;

let published_asset_matches descriptor version =
  match descriptor with
  | Ok (Some { Asset_descriptor.source = Managed (Some actual); _ }) -> actual = version
  | _ -> false
;;

let existing_capture_creator database creator =
  match page_of_database database creator with
  | Some { page = { recycled = false; _ } } -> Some creator
  | _ -> None
;;

let rec local_operations
      ?(changes_task_tag = fun _ -> true)
      ?(bot_follow_up = fun _ -> false)
      ?append_creator
      ~append_create
      ~fingerprint:_
      ~intent_time_ms
      ~next_tx
      ~orders
      ~(effect_footprint : effect_footprint)
      ~delete_artifacts
      mutation
  =
  let now = Int64.to_int intent_time_ms in
  let operations =
    match mutation with
    | Types.Set_asset_reference { block; asset; _ } ->
      [ Datascript.RetractAttr (uuid_lookup block, "logseq.property/asset")
      ; Add (uuid_lookup block, "logseq.property/asset", Ref_to (uuid_lookup asset))
      ; Add (uuid_lookup block, "block/updated-at", Int64 (Int64.of_int now))
      ; Add (uuid_lookup block, "block/tx-id", Int64 (Int64.of_int next_tx))
      ]
    | Types.Publish_asset { block; version; _ } ->
      [ Datascript.Add
          ( uuid_lookup block
          , "logseq.property.asset/remote-metadata"
          , Map
              [ Keyword "checksum", String version.checksum
              ; Keyword "type", String version.file_type
              ] )
      ; Add (uuid_lookup block, "block/updated-at", Int64 (Int64.of_int now))
      ; Add (uuid_lookup block, "block/tx-id", Int64 (Int64.of_int next_tx))
      ]
    | Types.Append_journal{mutation_id;page=_;title;journal_day;root;asset}->
      let page=List.hd effect_footprint.page_uuids in
      let run mutation=local_operations ~append_create:false ~fingerprint:""
        ~intent_time_ms ~next_tx ~orders ~effect_footprint ~delete_artifacts:None mutation in
      let creation=if append_create then run(Types.Create_journal_page{mutation_id;page;title;journal_day}) else [] in
      let creator_ref = Option.map uuid_lookup append_creator in
      let rec add_tree root_node parent_ref (node:Types.append_node) =
        let node_ref=Datascript.Temp_id (insert_temp_id node.uuid) in
        let fields=Datascript.[
          Add(node_ref,"block/uuid",Uuid(Graph.Uuid.to_string node.uuid));Add(node_ref,"block/title",String (append_block_title node));
          Add(node_ref,"block/parent",Ref_to parent_ref);Add(node_ref,"block/page",Ref_to(uuid_lookup page));
          Add(node_ref,"block/order",String(assigned_order orders node.uuid));
          Add(node_ref,"block/created-at",Int64 intent_time_ms);Add(node_ref,"block/updated-at",Int64 intent_time_ms);
          Add(node_ref,"block/tx-id",Int64(Int64.of_int next_tx))] in
        let fields = match creator_ref with
          | None -> fields
          | Some reference ->
            Datascript.Add (node_ref, created_by_ident, Ref_to reference) :: fields
        in
        let fields = match node.bot_page with
          | None -> fields
          | Some page ->
            let fields =
              if root_node
              then Datascript.Add (node_ref, "block/collapsed?", Datascript.Bool true) :: fields
              else fields
            in
            Datascript.Add (node_ref, "block/refs", Ref_to (uuid_lookup page)) :: fields
        in
        let fields = match root_node, asset with
          | true, Some asset ->
            fields
            @ [ Datascript.Add (node_ref, "block/tags", Ref_to (Ident "logseq.class/Asset"))
              ; Add (node_ref, "logseq.property.asset/type", String asset.version.file_type)
              ; Add (node_ref, "logseq.property.asset/checksum", String asset.version.checksum)
              ; Add (node_ref, "logseq.property.asset/size", Int64 asset.size)
              ]
          | _ -> fields
        in
        let fields = match node.task_status with
          | None when bot_follow_up node.uuid ->
            Datascript.
              (Add (node_ref, "block/tags", Ref_to (Ident task_class_ident))
               :: Add (node_ref, "logseq.property/status", Ref_to (Ident todo_status_ident))
               :: fields)
          | None -> fields
          | Some _ when changes_task_tag node.uuid ->
            Datascript.Add (node_ref, "block/tags", Ref_to (Ident task_class_ident)) :: fields
          | Some _ -> fields
        in
        Seq.append(List.to_seq fields)(Rrbvec.to_seq node.children |> Seq.flat_map(add_tree false node_ref)) in
      let insertion=add_tree true (uuid_lookup page)root |> List.of_seq in
      let statuses=Overlay_planner.append_nodes root |> Rrbvec.to_seq
        |> Seq.flat_map(fun(node:Types.append_node)->match node.task_status with
          |None->Seq.empty
          |Some status->run(Types.Set_task_status{mutation_id;block=node.uuid;status=Types.Status_uuid status}) |> List.to_seq)
        |> List.of_seq in
      let operations=creation@insertion@statuses in
      if not append_create then operations else
        let page_ref=uuid_temp "overlay-page" page in
        List.map(function
          | Datascript.Add(entity,attribute,Ref_to reference) when reference=uuid_lookup page ->
            Datascript.Add(entity,attribute,Ref_to page_ref)
          | operation->operation)operations
    | Types.Save_block { block; title; _ } ->
      let entity = uuid_lookup block in
      [ Datascript.Add (entity, "block/title", String title)
      ; Add (entity, "block/updated-at", Int64 (Int64.of_int now))
      ; Add (entity, "block/tx-id", Int64 (Int64.of_int next_tx))
      ]
    | Insert_blocks { tree; parent; asset; initial_task_status; _ } ->
      let page =
        match effect_footprint.page_uuids with
        | page :: _ -> page
        | [] -> parent
      in
      let page_ref = uuid_lookup page in
      let rec add_tree ~parent_ref (tree : Types.block_tree) =
        let order = assigned_order orders tree.uuid in
        let entity = uuid_temp "overlay-insert" tree.uuid in
        [ Datascript.Add (entity, "block/uuid", Uuid (Graph.Uuid.to_string tree.uuid))
        ; Add (entity, "block/title", String tree.title)
        ; Add (entity, "block/parent", Ref_to parent_ref)
        ; Add (entity, "block/page", Ref_to page_ref)
        ; Add (entity, "block/order", String order)
        ; Add (entity, "block/created-at", Int64 (Int64.of_int now))
        ; Add (entity, "block/updated-at", Int64 (Int64.of_int now))
        ; Add (entity, "block/tx-id", Int64 (Int64.of_int next_tx))
        ]
        @ (tree.children
           |> List.map (fun child -> add_tree ~parent_ref:entity child)
           |> List.concat)
      in
      add_tree ~parent_ref:(uuid_lookup parent) tree
      @
        (match asset with
        | None ->
          let entity = uuid_temp "overlay-insert" tree.uuid in
          let task_tag = bot_follow_up tree.uuid in
          let status_ref =
            match initial_task_status with
            | Some status -> Some (uuid_lookup status)
            | None when task_tag -> Some (Datascript.Ident todo_status_ident)
            | None -> None
          in
          (if task_tag then
             [ Datascript.Add (entity, "block/tags", Ref_to (Ident task_class_ident)) ]
           else [])
          @ Option.to_list (Option.map
            (fun status -> Datascript.Add (entity, "logseq.property/status", Ref_to status))
            status_ref)
        | Some asset ->
          let entity = uuid_temp "overlay-insert" tree.uuid in
          [ Datascript.Add (entity, "block/tags", Ref_to (Ident "logseq.class/Asset"))
          ; Add (entity, "logseq.property.asset/type", String asset.version.file_type)
          ; Add (entity, "logseq.property.asset/checksum", String asset.version.checksum)
          ; Add (entity, "logseq.property.asset/size", Int64 asset.size)
          ]
          @
            (match asset.replace_reference with
            | None -> []
            | Some _ ->
              [ Datascript.RetractAttr (uuid_lookup parent, "logseq.property/asset")
              ; Add (uuid_lookup parent, "logseq.property/asset", Ref_to entity)
              ; Add (uuid_lookup parent, "block/updated-at", Int64 (Int64.of_int now))
              ; Add (uuid_lookup parent, "block/tx-id", Int64 (Int64.of_int next_tx))
              ]))
    | Delete_blocks _ ->
      let artifacts = Option.get delete_artifacts in
      let block_patch_operations patch =
        let entity = uuid_lookup patch.block_uuid in
        [ Datascript.RetractAttr (entity, "block/refs")
        ; Add (entity, "block/title", String patch.title)
        ; Add (entity, "block/updated-at", Int64 patch.updated_at_ms)
        ; Add (entity, "block/tx-id", Int64 (Int64.of_int next_tx))
        ]
        @ List.map
            (fun target ->
               Datascript.Add (entity, "block/refs", Ref_to (uuid_lookup target)))
            patch.refs
      in
      List.concat_map block_patch_operations artifacts.block_patches
      @ List.concat_map
          (fun patch ->
             let holder = uuid_lookup patch.holder_uuid in
             [ Datascript.RetractAttr (holder, patch.property_ident)
             ; Add
                 ( holder
                 , patch.property_ident
                 , Ref_to (uuid_lookup patch.replacement_uuid) )
             ; Add (holder, "block/updated-at", Int64 patch.updated_at_ms)
             ; Add (holder, "block/tx-id", Int64 (Int64.of_int next_tx))
             ])
          artifacts.property_patches
      @ List.map
          (fun uuid -> Datascript.RetractEntity (uuid_lookup uuid))
          artifacts.frontier
      @ List.map
          (fun patch ->
             Datascript.Add
               (uuid_lookup patch.page_uuid, "block/updated-at", Int64 patch.updated_at_ms))
          artifacts.page_patches
      @ List.map
          (fun patch ->
             Datascript.Add
               (uuid_lookup patch.page_uuid, "block/tx-id", Int64 (Int64.of_int next_tx)))
          artifacts.page_patches
    | Create_journal_page { page; title; journal_day; _ } ->
      let entity = uuid_temp "overlay-page" page in
      [ Datascript.Add (entity, "block/uuid", Uuid (Graph.Uuid.to_string page))
      ; Add (entity, "block/title", String title)
      ; Add (entity, "block/name", String (String.lowercase_ascii title))
      ; Add (entity, "block/created-at", Int64 (Int64.of_int now))
      ; Add (entity, "block/updated-at", Int64 (Int64.of_int now))
      ; Add (entity, "block/journal-day", Int64 (Int64.of_int journal_day))
      ; Add (entity, "block/tags", Ref_to (Ident "logseq.class/Journal"))
      ; Add (entity, "block/tx-id", Int64 (Int64.of_int next_tx))
      ]
    | Set_task_status { block; status; _ } ->
      [ Datascript.Add
          ( uuid_lookup block
          , "logseq.property/status"
          , Ref_to
              (match status with
               | Types.Status_uuid uuid -> uuid_lookup uuid
               | Legacy_status_ident ident -> Ident ident) )
      ; Add (uuid_lookup block, "block/updated-at", Int64 (Int64.of_int now))
      ; Add (uuid_lookup block, "block/tx-id", Int64 (Int64.of_int next_tx))
      ]
    | Clear_task_status { block; _ } ->
      [ Datascript.RetractAttr (uuid_lookup block, "logseq.property/status")
      ; Add (uuid_lookup block, "block/updated-at", Int64 (Int64.of_int now))
      ; Add (uuid_lookup block, "block/tx-id", Int64 (Int64.of_int next_tx))
      ]
      @ (if changes_task_tag block
         then [Retract (uuid_lookup block, "block/tags", Some (Ref_to (Ident task_class_ident)))]
         else [])
  in
  operations
;;

let record_bot_follow_up (record : outbox_record) =
  match record.mutation with
  | Types.Insert_blocks { asset = None; _ } | Append_journal { asset = None; _ } -> record_changes_task_tag record
  | _ -> fun _ -> false
;;

let record_operations (record : outbox_record) =
  local_operations
    ~changes_task_tag:(record_changes_task_tag record)
    ~bot_follow_up:(record_bot_follow_up record)
    ?append_creator:record.append_creator
    ~append_create:record.append_create
    ~fingerprint:record.fingerprint
    ~intent_time_ms:record.intent_time_ms
    ~next_tx:record.planned_tx
    ~orders:(assigned_orders record)
    ~effect_footprint:record.effect_footprint
    ~delete_artifacts:record.delete_artifacts
    record.mutation
;;

let normalized_transaction_in
      ?changes_task_tag
      ?bot_follow_up
      ?append_creator
      ~append_create
      authoritative_database
      ~fingerprint
      ~intent_time_ms
      ~planned_tx
      ~orders
      ~effect_footprint
      ~delete_artifacts
      mutation
  =
  local_operations
    ?changes_task_tag
    ?bot_follow_up
    ?append_creator
    ~append_create
    ~fingerprint
    ~intent_time_ms
    ~next_tx:planned_tx
    ~orders
    ~effect_footprint
    ~delete_artifacts
    mutation
  |> Sync_tx_codec.encode ~db:authoritative_database
  |> Result.get_ok
;;

let fingerprint = Overlay_planner.fingerprint

let dependency_shadows_are_canonical ~effect_footprint mutation shadows =
  let find_block uuid =
    List.find_opt
      (fun shadow -> Graph.Uuid.equal shadow.shadow_block_uuid uuid)
      shadows.shadow_blocks
  in
  let find_page uuid =
    List.find_opt
      (fun shadow -> Graph.Uuid.equal shadow.shadow_page_uuid uuid)
      shadows.shadow_pages
  in
  let add_page pages uuid =
    if List.exists (Graph.Uuid.equal uuid) pages then pages else uuid :: pages
  in
  let rec add_block blocks pages uuid =
    if List.exists (Graph.Uuid.equal uuid) blocks
    then Some (blocks, pages)
    else (
      match find_block uuid with
      | None -> None
      | Some shadow ->
        let blocks = uuid :: blocks in
        let pages = add_page pages shadow.shadow_page in
        if
          Graph.Uuid.equal shadow.shadow_parent shadow.shadow_page
          || Graph.Uuid.equal shadow.shadow_parent shadow.shadow_block_uuid
        then Some (blocks, pages)
        else add_parent blocks pages shadow.shadow_parent)
  and add_parent blocks pages uuid =
    if
      List.exists (Graph.Uuid.equal uuid) blocks
      || List.exists (Graph.Uuid.equal uuid) pages
    then Some (blocks, pages)
    else (
      match find_block uuid, find_page uuid with
      | Some _, _ -> add_block blocks pages uuid
      | None, Some _ -> Some (blocks, uuid :: pages)
      | None, None -> None)
  in
  let expected =
    match mutation with
    | Types.Set_asset_reference { block; _ }
    | Types.Publish_asset { block; _ }
    | Types.Save_block { block; _ }
    | Set_task_status { block; _ }
    | Clear_task_status { block; _ } -> add_block [] [] block
    | Append_journal{journal_day;_} ->
      if List.length effect_footprint.page_uuids=1 && List.for_all(fun shadow->
        not shadow.shadow_recycled && shadow.shadow_page_kind=Graph.Journal_page{journal_day})shadows.shadow_pages
      then Some([],effect_footprint.page_uuids) else None
    | Insert_blocks { parent; _ } -> add_parent [] [] parent
    | Delete_blocks _ | Create_journal_page _ -> Some ([], [])
  in
  let actual_blocks =
    List.map (fun shadow -> shadow.shadow_block_uuid) shadows.shadow_blocks
  in
  let actual_pages =
    List.map (fun shadow -> shadow.shadow_page_uuid) shadows.shadow_pages
  in
  match expected with
  | None -> false
  | Some (expected_blocks, expected_pages) ->
    List.sort_uniq Graph.Uuid.compare expected_blocks = actual_blocks
    && List.sort_uniq Graph.Uuid.compare expected_pages = actual_pages
;;

let outbox_record_is_canonical (record : outbox_record) =
  let submission_shape =
    match
      record.submission_t_before, record.submission_ordinal, record.submission_count
    with
    | None, None, None -> Some None
    | Some t_before, Some ordinal, Some count
      when count > 0 && ordinal >= 0 && ordinal < count ->
      Result.to_option (advance_cursor t_before (ordinal + 1)) |> Option.map Option.some
    | _ -> None
  in
  let origin_is_canonical =
    match submission_shape, record.observed_origin_cursor with
    | Some None, None -> true
    | Some (Some expected), Some observed -> Types.Server_cursor.equal observed expected
    | Some (Some _), None -> true
    | None, _ | Some None, Some _ -> false
  in
  let transport_is_canonical =
    match record.transport_state, submission_shape with
    | Types.Queued, Some None ->
      Option.is_none record.protected_transaction
      && Option.is_none record.acceptance_barrier
      && Option.is_none record.blocked_prior_state
      && Option.is_none record.blocked_reason
    | Submitted _, Some (Some _) ->
      Option.is_some record.protected_transaction
      && Option.is_none record.acceptance_barrier
      && Option.is_none record.blocked_prior_state
      && Option.is_none record.blocked_reason
    | Accepted_pending_authoritative _, Some (Some _) ->
      Option.is_some record.protected_transaction
      && Option.is_some record.acceptance_barrier
      && Option.is_none record.blocked_prior_state
      && Option.is_none record.blocked_reason
    | Stale_rejected_pending_authoritative _, Some (Some _) ->
      Option.is_some record.protected_transaction
      && Option.is_none record.acceptance_barrier
      && Option.is_none record.blocked_prior_state
      && Option.is_none record.blocked_reason
    | Blocked, Some _ ->
      Option.is_some record.blocked_prior_state && Option.is_some record.blocked_reason
    | ( ( Queued
        | Submitted _
        | Accepted_pending_authoritative _
        | Stale_rejected_pending_authoritative _
        | Blocked )
      , _ ) -> false
  in
  let dependency_shadows_are_state_canonical =
    match record.transport_state with
    | Types.Queued | Blocked -> record.dependency_shadows = empty_dependency_shadows
    | Submitted _
    | Accepted_pending_authoritative _
    | Stale_rejected_pending_authoritative _ ->
      dependency_shadows_are_canonical ~effect_footprint:record.effect_footprint record.mutation record.dependency_shadows
  in
  Result.is_ok (Sync_tx_codec.protected_values record.normalized_transaction)
  && String.equal record.fingerprint (fingerprint record.mutation)
  && Graph.Uuid.equal record.mutation_id (mutation_id record.mutation)
  && origin_is_canonical
  && transport_is_canonical
  && dependency_shadows_are_state_canonical
  && record.dependency_shadows.shadow_blocks
     = List.sort_uniq
         (fun left right ->
            Graph.Uuid.compare left.shadow_block_uuid right.shadow_block_uuid)
         record.dependency_shadows.shadow_blocks
  && record.dependency_shadows.shadow_pages
     = List.sort_uniq
         (fun left right ->
            Graph.Uuid.compare left.shadow_page_uuid right.shadow_page_uuid)
         record.dependency_shadows.shadow_pages
  &&
  match record.mutation, record.delete_artifacts with
  | Types.Delete_blocks { root; _ }, Some artifacts ->
    ((List.exists (Graph.Uuid.equal root) artifacts.frontier
      && Option.is_none artifacts.property_guard)
     || (artifacts.frontier = [] && Option.is_some artifacts.property_guard))
    && artifacts.frontier = List.sort_uniq Graph.Uuid.compare artifacts.frontier
    && artifacts.property_patches
       = List.sort_uniq
           (fun (left : delete_property_patch) right ->
              Graph.Uuid.compare left.holder_uuid right.holder_uuid)
           artifacts.property_patches
    &&
      (match artifacts.property_guard with
      | None -> artifacts.property_patches = []
      | Some guard ->
        List.for_all
          (fun (patch : delete_property_patch) ->
             String.equal patch.property_ident guard.property_ident
             && Graph.Uuid.equal patch.replacement_uuid guard.replacement_uuid)
          artifacts.property_patches)
  | Delete_blocks _, None -> false
  | ( ( Save_block _
      | Insert_blocks _
      | Append_journal _
      | Create_journal_page _
      | Set_task_status _
      | Clear_task_status _
      | Publish_asset _
      | Set_asset_reference _ )
    , None ) -> true
  | ( ( Save_block _
      | Insert_blocks _
      | Append_journal _
      | Create_journal_page _
      | Set_task_status _
      | Clear_task_status _
      | Publish_asset _
      | Set_asset_reference _ )
    , Some _ ) -> false
;;

let find_receipt database id =
  match
    List.find_opt
      (fun (candidate, _, _) -> Graph.Uuid.equal id candidate)
      database.receipts
  with
  | Some _ as receipt -> Ok receipt
  | None -> read_durable_receipt database.database_path id
;;

let duplicate_commit database commit =
  let revision = projection_revision database.projection in
  { commit with
    Types.status = Already_applied
  ; before_projection_revision = revision
  ; after_projection_revision = revision
  ; logical_change_summary = Types.No_logical_change
  }
;;

let active_duplicate_commit database (record : outbox_record) =
  let revision = projection_revision database.projection in
  { Types.mutation_id = record.mutation_id
  ; status = Already_applied
  ; generation = database.generation
  ; before_projection_revision = revision
  ; after_projection_revision = revision
  ; logical_change_summary = No_logical_change
  }
;;

let typed_mutation_fingerprint value =
  token Types.Mutation_fingerprint.of_string ("mutation-fingerprint:v1:" ^ value)
;;

let remote_won_before_submission
      ?(conflict_kinds = [ Types.Frontier_fact_changed ])
      (record : outbox_record)
  =
  let fingerprint = typed_mutation_fingerprint record.fingerprint in
  let conflicts = Types.delete_conflict_kind_set conflict_kinds |> Result.get_ok in
  let proof =
    Types.remote_won_proof
      ~reason:Before_submission
      ~batch_id:None
      ~t_before:None
      ~rejection_through:None
      ~earliest_conflict_cursor:None
      ~operation:Delete_blocks_operation
      ~digest:fingerprint
    |> Result.get_ok
  in
  Types.
    { mutation_id = record.mutation_id
    ; fingerprint
    ; reason = Before_submission
    ; conflicts
    ; proof
    }
;;

let remote_won_proven_unexecuted
      ?rejection_through
      ?(conflict_kinds = [ Types.Frontier_fact_changed ])
      (record : outbox_record)
      ~batch_id
      ~earliest_conflict_cursor
  =
  let fingerprint = typed_mutation_fingerprint record.fingerprint in
  let conflicts = Types.delete_conflict_kind_set conflict_kinds |> Result.get_ok in
  let proof =
    Types.remote_won_proof
      ~reason:Types.Proven_unexecuted
      ~batch_id:(Some batch_id)
      ~t_before:record.submission_t_before
      ~rejection_through
      ~earliest_conflict_cursor:(Some earliest_conflict_cursor)
      ~operation:Types.Delete_blocks_operation
      ~digest:fingerprint
    |> Result.get_ok
  in
  Types.
    { mutation_id = record.mutation_id
    ; fingerprint
    ; reason = Proven_unexecuted
    ; conflicts
    ; proof
    }
;;

let existing_mutation database id fingerprint =
  match
    List.find_opt
      (fun (record : outbox_record) -> Graph.Uuid.equal id record.mutation_id)
      database.outbox
  with
  | Some record when not (String.equal record.fingerprint fingerprint) ->
    Error Types.Mutation_identity_conflict
  | Some { transport_state = Types.Blocked; _ } as blocked ->
    let record = Option.get blocked in
    (match record.blocked_prior_state, record.blocked_reason with
     | Some prior_transport_state, Some reason ->
       Ok
         (Some
            (Types.Existing_blocked
               { mutation_id = record.mutation_id
               ; fingerprint = typed_mutation_fingerprint record.fingerprint
               ; prior_transport_state
               ; reason
               ; same_id_retry_eligible = record.same_id_retry_eligible
               }))
     | _ -> Error Types.Mutation_identity_conflict)
  | Some record ->
    Ok (Some (Types.Existing_applied (active_duplicate_commit database record)))
  | None ->
    (match find_receipt database id with
     | Error message -> Error (Types.Local_commit_persistence_failed message)
     | Ok None -> Ok None
     | Ok (Some (_, existing_fingerprint, _))
       when not (String.equal existing_fingerprint fingerprint) ->
       Error Types.Mutation_identity_conflict
     | Ok (Some (_, _, Commit_receipt commit)) ->
       Ok (Some (Types.Existing_applied (duplicate_commit database commit)))
     | Ok (Some (_, _, Discarded_receipt (commit, _))) ->
       Ok (Some (Types.Existing_discarded commit))
     | Ok (Some (_, _, Remote_won_entry receipt)) ->
       Ok (Some (Types.Existing_remote_won receipt)))
;;

let has_block_precondition (expected : write_precondition) uuid =
  Outliner.Planner_contract.contains_uuid uuid expected.blocks
;;

let has_page_precondition (expected : write_precondition) uuid =
  Outliner.Planner_contract.contains_uuid uuid expected.pages
;;

let has_children_precondition (expected : write_precondition) parent =
  Outliner.Planner_contract.contains_children_scope parent expected.scopes
;;

let required_preconditions (expected : write_precondition) = function
  | Types.Append_journal _ -> Ok ()
  | Types.Set_asset_reference { block; _ }
  | Types.Publish_asset { block; _ }
  | Set_task_status { block; _ }
  | Types.Save_block { block; _ }
  | Clear_task_status { block; _ } ->
    if has_block_precondition expected block
    then Ok ()
    else Error (Types.Missing_precondition None)
  | Delete_blocks { root; _ } ->
    if not (has_block_precondition expected root)
    then Error (Types.Missing_precondition None)
    else Ok ()
  | Insert_blocks { parent; _ } ->
    if
      (has_page_precondition expected parent || has_block_precondition expected parent)
      && has_children_precondition expected parent
    then Ok ()
    else Error (Types.Missing_precondition (Some (Types.Children_revision parent)))
  | Create_journal_page { page; _ } ->
    if has_page_precondition expected page
    then Ok ()
    else Error (Types.Missing_precondition None)
;;

let preconditions_match context (expected : write_precondition) =
  List.for_all
    (fun (uuid, revision) ->
       Types.Block_state_revision.equal
         revision
         (logical_block_revision uuid (read_block context uuid)))
    expected.blocks
  && List.for_all
       (fun (uuid, revision) ->
          Types.Page_state_revision.equal
            revision
            (logical_page_revision uuid (read_page context uuid)))
       expected.pages
  && List.for_all
       (fun ((Types.Children_revision parent as scope), revision) ->
          Types.Scope_revision.equal
            revision
            (scope_revision_from_members scope [ fst (read_siblings context parent) ]))
       expected.scopes
;;

let tree_uuids = Outliner.Tree.uuids
let replace_all = Outliner.References.replace_all

let hard_delete_artifacts database context ~now root =
  let authoritative = authoritative_database database in
  let cache = Lazy.force context.metadata in
  (* db-sync expands deletion over raw block/parent descendants. Some of those
     descendants, such as generated property values, are not journal blocks. *)
  let descendants root =
    let visited = Hashtbl.create 17 in
    let rec loop pending acc =
      match pending with
      | [] -> acc
      | uuid :: rest ->
        let key = Graph.Uuid.to_string uuid in
        if Hashtbl.mem visited key
        then loop rest acc
        else (
          Hashtbl.add visited key ();
          let pending =
            child_items context uuid
            |> List.fold_left
                 (fun pending (child : Types.child_member) ->
                   child.block.block.uuid :: pending)
                 rest
          in
          let pending =
            match cached_entity_of_uuid authoritative cache uuid with
            | None -> pending
            | Some entity ->
              Datascript.datoms
                authoritative
                Datascript.Avet
                ~a:"block/parent"
                ~v:(Datascript.Ref entity)
                ()
              |> Seq.fold_left
                   (fun pending (datom : Datascript.datom) ->
                     match cached_uuid_of_entity authoritative cache datom.e with
                     | Some child -> child :: pending
                     | None -> pending)
                   pending
          in
          loop pending (uuid :: acc))
    in
    loop [ root ] []
    |> List.filter (fun uuid -> not (Graph.Uuid.equal uuid root))
  in
  let initial_frontier =
    List.sort_uniq Graph.Uuid.compare (root :: descendants root)
  in
  let frontier_entities =
    List.filter_map
      (fun uuid ->
         Option.map
           (fun entity -> uuid, entity)
           (cached_entity_of_uuid authoritative cache uuid))
      initial_frontier
  in
  let initial_entity_ids = List.map snd frontier_entities |> List.sort_uniq Int.compare in
  let comment_sources =
    initial_entity_ids
    |> List.concat_map (fun target ->
      Datascript.datoms
        authoritative
        Datascript.Avet
        ~a:"logseq.property.comments/blocks"
        ~v:(Datascript.Ref target)
        ()
      |> List.of_seq
      |> List.map (fun (datom : Datascript.datom) -> datom.e))
    |> List.sort_uniq Int.compare
  in
  let is_comments_area entity =
    values authoritative entity "block/tags"
    |> List.exists (function
      | Datascript.Ref tag ->
        (match one authoritative tag "db/ident" with
         | Some (Keyword "logseq.class/Comments" | String "logseq.class/Comments") -> true
         | Some _ | None -> false)
      | _ -> false)
  in
  let is_orphaned_comment_area entity =
    let targets =
      values authoritative entity "logseq.property.comments/blocks"
      |> List.filter_map reference_of_value
    in
    targets <> []
    && is_comments_area entity
    && List.for_all (fun target -> List.mem target initial_entity_ids) targets
  in
  let comment_frontier =
    comment_sources
    |> List.filter is_orphaned_comment_area
    |> List.filter_map (cached_uuid_of_entity authoritative cache)
    |> List.concat_map (fun uuid -> uuid :: descendants uuid)
  in
  let frontier =
    List.sort_uniq Graph.Uuid.compare (initial_frontier @ comment_frontier)
  in
  let frontier_entities =
    List.filter_map
      (fun uuid ->
         Option.map
           (fun entity -> uuid, entity)
           (cached_entity_of_uuid authoritative cache uuid))
      frontier
  in
  let incoming_source_entities =
    frontier_entities
    |> List.concat_map (fun (_, target) ->
      Datascript.datoms
        authoritative
        Datascript.Avet
        ~a:"block/refs"
        ~v:(Datascript.Ref target)
        ()
      |> List.of_seq
      |> List.map (fun (datom : Datascript.datom) -> datom.e))
    |> List.sort_uniq Int.compare
  in
  let frontier_contains uuid = List.exists (Graph.Uuid.equal uuid) frontier in
  let target_title uuid =
    read_block context uuid
    |> Option.map (fun (record : Types.block_record) -> record.block.title)
    |> Option.value ~default:""
  in
  let rewrite_title title target =
    let uuid = Graph.Uuid.to_string target in
    title
    |> fun title ->
    replace_all title ("[[" ^ uuid ^ "]]") (target_title target)
    |> fun title -> replace_all title ("((" ^ uuid ^ "))") (target_title target)
  in
  let block_patches =
    incoming_source_entities
    |> List.filter_map (fun entity ->
      Option.bind (cached_uuid_of_entity authoritative cache entity) (fun block_uuid ->
        if frontier_contains block_uuid
        then None
        else
          Option.map
            (fun (record : Types.block_record) ->
               let removed = List.filter frontier_contains record.block.refs in
               let refs =
                 List.filter (fun uuid -> not (frontier_contains uuid)) record.block.refs
               in
               let title = List.fold_left rewrite_title record.block.title removed in
               { block_uuid; title; refs; updated_at_ms = now })
            (read_block context block_uuid)))
    |> List.sort_uniq (fun left right ->
      Graph.Uuid.compare left.block_uuid right.block_uuid)
  in
  let touched_pages =
    let records =
      frontier @ List.map (fun patch -> patch.block_uuid) block_patches
      |> List.filter_map (read_block context)
    in
    records
    |> List.map (fun (record : Types.block_record) -> record.block.page)
    |> List.sort_uniq Graph.Uuid.compare
  in
  let page_patches =
    List.map (fun page_uuid -> { page_uuid; updated_at_ms = now }) touched_pages
  in
  { frontier; block_patches; page_patches; property_guard = None; property_patches = [] }
;;

let default_property_delete_artifacts database context ~now root =
  let authoritative = authoritative_database database in
  let cache = Lazy.force context.metadata in
  match cached_entity_of_uuid authoritative cache root with
  | None -> Ok None
  | Some root_entity ->
    (match
       ( Option.bind
           (one authoritative root_entity "logseq.property/created-from-property")
           reference_of_value
       , values authoritative root_entity "block/closed-value-property" )
     with
     | Some property_entity, [] ->
       (match
          ( Option.bind
              (one authoritative property_entity "logseq.property/default-value")
              reference_of_value
          , Option.bind (one authoritative property_entity "db/ident") ident_of_value
          , entity_of_ident authoritative "logseq.property/empty-placeholder" )
        with
        | Some default_entity, Some property_ident, Some placeholder_entity
          when default_entity <> root_entity ->
          (match
             ( cached_uuid_of_entity authoritative cache property_entity
             , cached_uuid_of_entity authoritative cache placeholder_entity )
           with
           | Some property_uuid, Some replacement_uuid ->
             let holder_entities =
               Datascript.datoms authoritative Datascript.Aevt ~a:property_ident ()
               |> Seq.filter_map (fun (datom : Datascript.datom) ->
                 match datom.v with
                 | Datascript.Ref entity when entity = root_entity -> Some datom.e
                 | _ -> None)
               |> List.of_seq
               |> List.sort_uniq Int.compare
             in
             let rec collect_holders reversed = function
               | [] -> Ok (List.rev reversed)
               | holder :: rest ->
                 (match cached_uuid_of_entity authoritative cache holder with
                  | None -> Error Types.Delete_unsupported_for_footprint
                  | Some holder_uuid ->
                    collect_holders
                      ({ holder_uuid
                       ; property_ident
                       ; replacement_uuid
                       ; updated_at_ms = now
                       }
                       :: reversed)
                      rest)
             in
             Result.bind (collect_holders [] holder_entities) (fun holders ->
               let rec collect_pages reversed = function
                 | [] -> Ok (List.sort_uniq Graph.Uuid.compare reversed)
                 | patch :: rest ->
                   (match cached_entity_of_uuid authoritative cache patch.holder_uuid with
                    | None -> Error Types.Delete_unsupported_for_footprint
                    | Some holder
                      when Option.is_some (one authoritative holder "block/name") ->
                      collect_pages (patch.holder_uuid :: reversed) rest
                    | Some holder ->
                      (match
                         Option.bind
                           (Option.bind
                              (one authoritative holder "block/page")
                              reference_of_value)
                           (cached_uuid_of_entity authoritative cache)
                       with
                       | None -> Error Types.Delete_unsupported_for_footprint
                       | Some page_uuid -> collect_pages (page_uuid :: reversed) rest))
               in
               Result.map
                 (fun holder_pages ->
                    Some
                      { frontier = []
                      ; block_patches = []
                      ; page_patches =
                          List.map
                            (fun page_uuid -> { page_uuid; updated_at_ms = now })
                            holder_pages
                      ; property_guard =
                          Some { property_uuid; property_ident; replacement_uuid }
                      ; property_patches = holders
                      })
                 (collect_pages [] holders))
           | None, _ | _, None -> Error Types.Delete_unsupported_for_footprint)
        | Some default_entity, _, _ when default_entity = root_entity -> Ok None
        | _ -> Error Types.Delete_unsupported_for_footprint)
     | Some _, _ :: _ | None, _ -> Ok None)
;;

let delete_artifacts database context ~now root =
  Result.map
    (function
      | Some artifacts -> artifacts
      | None -> hard_delete_artifacts database context ~now root)
    (default_property_delete_artifacts database context ~now root)
;;

let planned_effect database context ~now = function
  | Types.Append_journal{page;root;journal_day;asset;_}->
    let resolved=resolve_append_page context.read_snapshot ~candidate:page ~day:journal_day in
    let nodes=Overlay_planner.append_nodes root in
    let authoritative = authoritative_database database in
    let has_task_class = Option.is_some (task_class_uuid authoritative) in
    let invalid=Rrbvec.find_map(fun(node:Types.append_node)->
      if append_identity_present context.read_snapshot node.uuid then Some "An append block UUID is already present."
      else if Option.exists (fun page -> not (bot_page_exists authoritative page)) node.bot_page
      then Some "The selected Bot page is missing, recycled or no longer tagged with Bot."
      else match node.task_status with
        |Some status when task_status_at context.read_snapshot status=None ->Some "Append status is missing or recycled."
        |Some _ when not has_task_class -> Some "Built-in Task class is missing or has no UUID."
        |_->None) nodes in
    let invalid = match invalid, asset with
      | Some _, _ -> invalid
      | None, Some asset when Rrbvec.length root.children<>0
          || Option.is_some root.task_status || Option.is_some root.bot_page
          || Option.is_some asset.replace_reference
          || asset.size<0L || asset.size>209715200L -> Some "Journal asset append requires one unattached root block"
      | None, _ -> None in
    (match invalid,read_page context resolved with
     | Some message,_->Error(Types.Invalid_local_mutation message)
     | _,Some page when page.page.recycled || page.page.kind<>Graph.Journal_page{journal_day}->
       Error(Types.Invalid_local_mutation "Append candidate belongs to another page.")
     | _,None when append_identity_present context.read_snapshot resolved ->Error(Types.Invalid_local_mutation "Append candidate UUID is already occupied.")
     | _->Ok({block_uuids=append_uuids root;page_uuids=[resolved];structure_interests=
         [Types.Children_interest resolved;Page_tree_interest resolved;Journal_index_interest]@append_interests root},None))
  | Types.Set_asset_reference { block; previous; asset; _ } ->
    (match read_block context block, asset_descriptor_at context.read_snapshot asset with
     | Some holder, Ok (Some _) when asset_reference_matches holder previous ->
       Ok ({ block_uuids = [ block ]; page_uuids = []; structure_interests = [] }, None)
     | _ -> Error (Types.Invalid_local_mutation "Asset reference or destination changed"))
  | Types.Publish_asset { block; version; _ } ->
    (match asset_descriptor_at context.read_snapshot block with
     | Ok (Some { source = Managed _; _ })
       when current_asset_version context.read_snapshot block = Some version ->
       Ok ({ block_uuids = [ block ]; page_uuids = []; structure_interests = [] }, None)
     | _ ->
       Error
         (Types.Invalid_local_mutation "Uploaded version no longer matches the live asset"))
  | Types.Set_task_status { block; status; _ } ->
    (match status with
     | Legacy_status_ident _ ->
       Error (Types.Invalid_local_mutation "Legacy status is replay-only")
     | Status_uuid uuid ->
       (match task_status_at context.read_snapshot uuid with
        | None ->
          Error
            (Types.Invalid_local_mutation
               "Status is missing, recycled or belongs to another property")
        | Some _ ->
          Ok ({ block_uuids = [ block ]; page_uuids = []; structure_interests = [] }, None)))
  | Clear_task_status _ when Option.is_none (task_class_uuid (authoritative_database database)) ->
    Error (Types.Invalid_local_mutation "Built-in Task class is missing or has no UUID.")
  | Types.Save_block { block; _ } | Clear_task_status { block; _ } ->
    Ok ({ block_uuids = [ block ]; page_uuids = []; structure_interests = [] }, None)
  | Insert_blocks { tree; parent; asset; initial_task_status; _ } ->
    let ( let* ) = Result.bind in
    let* () =
      match initial_task_status with
      | None -> Ok ()
      | Some uuid when Option.is_none (task_status_at context.read_snapshot uuid) ->
        Error (Types.Invalid_local_mutation "Status is missing, recycled or belongs to another property")
      | Some _ -> Ok ()
    in
    let* () =
      if replacement_reference_matches (read_block context parent) asset
      then Ok ()
      else Error (Types.Invalid_local_mutation "Attachment reference changed")
    in
    let page = Outliner.Graph_read.page_for_parent ~parent (read_block context parent) in
    Ok
      ( { block_uuids = imported_block_uuids tree ~parent asset
        ; page_uuids = [ page ]
        ; structure_interests =
            [ Types.Children_interest parent; Types.Page_tree_interest page ]
            @ tree_children_interests tree
        }
      , None )
  | Delete_blocks { root; _ } ->
    (match read_block context root with
     | None ->
       let artifacts =
         { frontier = [ root ]
         ; block_patches = []
         ; page_patches = []
         ; property_guard = None
         ; property_patches = []
         }
       in
       Ok
         ( { block_uuids = [ root ]; page_uuids = []; structure_interests = [] }
         , Some artifacts )
     | Some _ ->
       Result.map
         (fun artifacts ->
            let records =
              (root :: artifacts.frontier)
              @ List.map (fun patch -> patch.holder_uuid) artifacts.property_patches
              |> List.filter_map (read_block context)
            in
            let parents =
              records
              |> List.map (fun (record : Types.block_record) -> record.block.parent)
              |> List.sort_uniq Graph.Uuid.compare
            in
            let pages =
              List.map (fun patch -> patch.page_uuid) artifacts.page_patches
              |> List.sort_uniq Graph.Uuid.compare
            in
            ( { block_uuids =
                  List.sort_uniq
                    Graph.Uuid.compare
                    (artifacts.frontier
                     @ [ root ]
                     @ List.map (fun patch -> patch.block_uuid) artifacts.block_patches
                     @ List.map
                         (fun patch -> patch.holder_uuid)
                         artifacts.property_patches)
              ; page_uuids = pages
              ; structure_interests =
                  List.map (fun parent -> Types.Children_interest parent) parents
                  @ List.map (fun page -> Types.Page_tree_interest page) pages
              }
            , Some artifacts ))
         (delete_artifacts database context ~now root))
  | Create_journal_page { page; _ } ->
    Ok
      ( { block_uuids = []
        ; page_uuids = [ page ]
        ; structure_interests = [ Types.Journal_index_interest ]
        }
      , None )
;;

let dependency_shadows_for_snapshot ?append_page snapshot mutation =
  let shadow_blocks = ref [] in
  let shadow_pages = ref [] in
  let add_page uuid =
    if
      not
        (List.exists
           (fun shadow -> Graph.Uuid.equal shadow.shadow_page_uuid uuid)
           !shadow_pages)
    then (
      match logical_page_at snapshot uuid with
      | None -> ()
      | Some (record : Types.page_record) ->
        shadow_pages
        := { shadow_page_uuid = record.page.uuid
           ; shadow_name = record.page.name
           ; shadow_page_title = record.page.title
           ; shadow_page_kind = record.page.kind
           ; shadow_page_created_at_ms = record.page.created_at_ms
           ; shadow_page_updated_at_ms = record.page.updated_at_ms
           ; shadow_recycled = record.page.recycled
           }
           :: !shadow_pages)
  in
  let rec add_block uuid =
    if
      not
        (List.exists
           (fun shadow -> Graph.Uuid.equal shadow.shadow_block_uuid uuid)
           !shadow_blocks)
    then (
      match logical_block_at snapshot uuid with
      | None -> add_page uuid
      | Some (record : Types.block_record) ->
        shadow_blocks
        := { shadow_block_uuid = record.block.uuid
           ; shadow_title = record.block.title
           ; shadow_parent = record.block.parent
           ; shadow_page = record.block.page
           ; shadow_order = record.block.order
           ; shadow_created_at_ms = record.block.created_at_ms
           ; shadow_updated_at_ms = record.block.updated_at_ms
           ; shadow_task_status = record.task_status
           }
           :: !shadow_blocks;
        add_page record.block.page;
        if
          (not (Graph.Uuid.equal record.block.parent record.block.uuid))
          && not (Graph.Uuid.equal record.block.parent record.block.page)
        then add_block record.block.parent)
  in
  (match mutation with
   | Types.Set_asset_reference { block; _ }
   | Types.Publish_asset { block; _ }
   | Types.Save_block { block; _ }
   | Set_task_status { block; _ }
   | Clear_task_status { block; _ } -> add_block block
   | Append_journal{page;journal_day;_}->add_page(match append_page with Some page->page|None->resolve_append_page snapshot ~candidate:page ~day:journal_day)
   | Insert_blocks { parent; _ } -> add_block parent
   | Delete_blocks _ | Create_journal_page _ -> ());
  { shadow_blocks =
      List.sort
        (fun left right ->
           Graph.Uuid.compare left.shadow_block_uuid right.shadow_block_uuid)
        !shadow_blocks
  ; shadow_pages =
      List.sort
        (fun left right ->
           Graph.Uuid.compare left.shadow_page_uuid right.shadow_page_uuid)
        !shadow_pages
  }
;;

let dependency_shadows_for database (record:outbox_record) =
  let append_page=match record.mutation,record.effect_footprint.page_uuids with
    | Types.Append_journal _,[page]->Some page|_->None in
  dependency_shadows_for_snapshot ?append_page (snapshot_of_database database) record.mutation
;;

let bot_follow_ups context mutation =
  let database = Option.get context.read_snapshot.authoritative_database in
  let is_bot_root (value : Types.block_record) =
      let root = value.block in
      Graph.Uuid.equal root.parent root.page
      && not (List.exists (fun (property : Graph.property_summary) ->
        property.ident = "logseq.property.node/display-type" && property.values <> [])
          root.properties)
      && (root.bot_authored || List.exists (bot_page_exists database) root.refs)
      && Option.exists (fun (page : Types.page_record) ->
        match page.page.kind with Graph.Journal_page _ -> not page.page.recycled | _ -> false)
           (read_page context root.page)
  in
  let has_todo = Option.is_some (todo_status_uuid database) in
  let children =
    match mutation with
    | Types.Append_journal { root; _ }
      when has_todo && Option.exists (bot_page_exists database) root.bot_page ->
      Rrbvec.to_seq root.children |> Seq.map (fun (node : Types.append_node) -> node.uuid)
    | Types.Insert_blocks { parent; asset = None; tree; initial_task_status; _ }
      when (has_todo || Option.is_some initial_task_status)
           && Option.exists is_bot_root (read_block context parent) ->
      Seq.return tree.uuid
    | _ -> Seq.empty
  in
  let children =
    if Option.is_some (task_class_uuid database)
    then Seq.fold_left (fun ids uuid -> Uuid_map.add (Graph.Uuid.to_string uuid) () ids)
           Uuid_map.empty children
    else Uuid_map.empty
  in
  fun uuid -> Uuid_map.mem (Graph.Uuid.to_string uuid) children
;;

let local_candidate_record
      database
      context
      ?append_creator
      ~fingerprint
      ~effect_footprint
      ~delete_artifacts
      ~intent_time_ms
      mutation
  =
  let mutation_id = mutation_id mutation in
  let sequence =
    List.fold_left
      (fun maximum (record : outbox_record) -> Int.max maximum record.sequence)
      0
      database.outbox
    + 1
  in
  let planned_tx = (authoritative_database database).Datascript.max_tx + 1 in
  let append_create=match mutation,effect_footprint.page_uuids with
    | Types.Append_journal _,[page]->read_page context page=None
    | _->false in
  { mutation_id
  ; append_create
  ; append_creator
  ; fingerprint
  ; mutation
  ; normalized_transaction =
      normalized_transaction_in
        ~bot_follow_up:(bot_follow_ups context mutation)
        ?append_creator
        (authoritative_database database)
        ~append_create
        ~fingerprint
        ~intent_time_ms
        ~planned_tx
        ~orders:(insertion_orders context mutation)
        ~effect_footprint
        ~delete_artifacts
        mutation
  ; dependency_shadows = empty_dependency_shadows
  ; effect_footprint
  ; delete_artifacts
  ; intent_time_ms
  ; planned_tx
  ; sequence
  ; transport_state = Types.Queued
  ; protected_transaction = None
  ; attempt_count = 0
  ; blocked_prior_state = None
  ; blocked_reason = None
  ; same_id_retry_eligible = false
  ; acceptance_barrier = None
  ; submission_t_before = None
  ; submission_ordinal = None
  ; submission_count = None
  ; observed_origin_cursor = None
  ; stale_earliest_conflict_cursor = None
  ; stale_conflicts = []
  }
;;

let outbox_records_fit database ~sync_revision records =
  List.length records <= database.dependencies.limits.outbox_max_records
  && records
     |> List.fold_left
          (fun bytes record ->
             bytes + String.length (Persistence_outbox_v16.encode ~sync_revision record))
          0
     |> fun bytes -> bytes <= database.dependencies.limits.outbox_max_bytes
;;

let local_candidate_fits database candidate =
  outbox_records_fit
    database
    ~sync_revision:(database.sync_revision + 1)
    (database.outbox @ [ candidate ])
;;

let change_for_effect (footprint : effect_footprint) =
  Logical_change.footprint_members footprint
;;

let bounded_logical_summary database ~block_uuids ~page_uuids ~structure_interests =
  Logical_change.bounded_summary
    ~maximum_items:database.dependencies.limits.change_max_items
    ~maximum_bytes:database.dependencies.limits.change_max_bytes
    ~block_uuids
    ~page_uuids
    ~structure_interests
;;

let logical_change_for_effects database ~before ~after effects =
  let before_context=read_context before and after_context=read_context after in
  let block_candidates, page_candidates, structure_interests =
    List.fold_left
      (fun (blocks, pages, interests) footprint ->
         let footprint : effect_footprint = footprint in
         ( footprint.block_uuids @ blocks
         , footprint.page_uuids @ pages
         , footprint.structure_interests @ interests ))
      ([], [], [])
      effects
  in
  let block_uuids =
    block_candidates
    |> List.sort_uniq Graph.Uuid.compare
    |> List.filter (fun uuid ->
      read_block before_context uuid <> read_block after_context uuid)
  in
  let page_uuids =
    page_candidates
    |> List.sort_uniq Graph.Uuid.compare
    |> List.filter (fun uuid -> read_page before_context uuid <> read_page after_context uuid)
  in
  if block_uuids = [] && page_uuids = []
  then Types.No_logical_change
  else
    bounded_logical_summary
      database
      ~block_uuids
      ~page_uuids
      ~structure_interests:(List.sort_uniq compare structure_interests)
;;

let mutation_has_logical_effect context mutation =
  match mutation with
  | Types.Set_asset_reference { block; _ }
  | Types.Publish_asset { block; _ }
  | Types.Save_block { block; _ }
  | Set_task_status { block; _ }
  | Clear_task_status { block; _ } -> Option.is_some (read_block context block)
  | Delete_blocks { root; _ } -> Option.is_some (read_block context root)
  | Append_journal _ | Insert_blocks _ | Create_journal_page _ -> true
;;

let open_owned ~sw dependencies inspection ~graph_name ownership =
  let t0 = Unix.gettimeofday () in
  let current_generation = fresh_generation dependencies.monotonic_ns in
  let path = inspection.location.database_path in
  if not (Sys.file_exists path)
  then Error Types.Attachment_stale
  else (
    let prep_result =
      let sqlite = Sqlite3.db_open ~mode:`NO_CREATE path in
      Fun.protect
        ~finally:(fun () ->
          if not (Sqlite3.db_close sqlite)
          then
            report_warning
              "journal: phase=cleanup operation=closeSqlite scope=temporaryStorageHandle code=closePending recovery=reopen\n")
        (fun () ->
           let r_outbox = read_outbox_with_sqlite sqlite in
           let t_outbox = Unix.gettimeofday () in
           let r_receipts =
             Logseq_db_storage.Mutation_receipt_store.initialize_database sqlite
           in
           let t_receipts = Unix.gettimeofday () in
           match r_outbox, r_receipts with
           | Error message, _ -> Error (Types.Corrupt_outbox message)
           | _, Error message -> Error (Types.Corrupt_mutation_receipt message)
           | Ok (encoded, durable_revision), Ok () ->
             (match decode_outbox encoded with
              | Error message -> Error (Types.Corrupt_outbox message)
              | Ok (outbox, _)
                when List.exists (fun record -> not (outbox_record_is_canonical record)) outbox
                -> Error (Types.Corrupt_outbox "non-canonical overlay outbox record")
              | Ok (outbox, legacy_revision) ->
                let sync_revision = Option.value durable_revision ~default:legacy_revision in
                let durable_outbox =
                  match durable_revision with
                  | None -> durable_outbox_rows outbox
                  | Some _ ->
                    let stored = List.fold_left2
                      (fun stored (record : outbox_record) source ->
                        Uuid_map.add (Graph.Uuid.to_string record.mutation_id) source stored)
                      Uuid_map.empty outbox encoded in
                    durable_outbox_rows ~stored outbox
                in
                let r_migrate =
                  match durable_revision with
                  | Some _ -> Ok ()
                  | None ->
                    Logseq_db_storage.Sync_outbox_store.migrate_database sqlite
                      ~revision:sync_revision ~expected_records:encoded
                      (ordered_durable_rows durable_outbox)
                in
                let t_migrate = Unix.gettimeofday () in
                (match r_migrate with
                 | Error message -> Error (Types.Corrupt_outbox message)
                 | Ok () ->
                   Ok (outbox, sync_revision, durable_outbox, t_outbox, t_receipts, t_migrate))))
    in
    match prep_result with
    | Error _ as error -> error
    | Ok (outbox, sync_revision, durable_outbox, t_outbox, t_receipts, t_migrate) ->
         let r_open = Storage.open_database path in
         let t_storage_open = Unix.gettimeofday () in
         (match r_open with
          | Error error -> Error (Types.Restore_failed (Storage.diagnostic_error ~operation:"attachGraph" error))
          | Ok connection ->
            let callbacks = Storage.connection_callbacks connection in
            let transferred = ref false in
            let installed_listener = ref None in
            Fun.protect
              ~finally:(fun () ->
                if not !transferred
                then (
                  Option.iter
                    (fun (connection, listener) ->
                       Datascript.unlisten connection listener)
                    !installed_listener;
                  ignore (Storage.close callbacks)))
              (fun () ->
                 let r_restore = Storage.restore_database connection in
                 let t_restore = Unix.gettimeofday () in
                 match r_restore with
                 | Error error ->
                   Error (Types.Restore_failed (Storage.diagnostic_error ~operation:"attachGraph" error))
                 | Ok authoritative_database ->
                   let authoritative_connection =
                     Datascript.Conn.from_db
                       { empty_db = Datascript.empty_db
                       ; init_db = Datascript.init_db
                       ; store = (fun ?storage:_ database -> database)
                       }
                       authoritative_database
                   in
                   let authoritative_reports = ref [] in
                   let authoritative_listener =
                     Datascript.listen
                       authoritative_connection
                       "logseq-overlay-authoritative"
                       (fun report ->
                          authoritative_reports := report :: !authoritative_reports)
                   in
                   installed_listener
                   := Some (authoritative_connection, authoritative_listener);
                   let release_slot = ref None in
                   let checkpoint_metadata =
                     Storage.sync_metadata connection |> Result.get_ok
                   in
                   let t_meta = Unix.gettimeofday () in
                   (try
                      Printf.eprintf
                        "journal-startup: {\"stage\":\"overlay.open_owned\",\"outbox_ms\":%.2f,\"receipts_ms\":%.2f,\"migrate_ms\":%.2f,\"storage_open_ms\":%.2f,\"storage_restore_ms\":%.2f,\"sync_meta_ms\":%.2f,\"total_ms\":%.2f}\n%!"
                        ((t_outbox -. t0) *. 1000.)
                        ((t_receipts -. t_outbox) *. 1000.)
                        ((t_migrate -. t_receipts) *. 1000.)
                        ((t_storage_open -. t_migrate) *. 1000.)
                        ((t_restore -. t_storage_open) *. 1000.)
                        ((t_meta -. t_restore) *. 1000.)
                        ((t_meta -. t0) *. 1000.)
                    with Sys_error _ -> ());
                   let checkpoint =
                     match inspection.presence with
                     | Types.Available { checkpoint; _ } -> checkpoint
                     | Absent _ -> Types.Server_cursor.zero
                   in
                   let ( queryable_outbox
                       , queryable_block_effects
                       , queryable_page_effects
                       , queryable_children_effects )
                     =
                     queryable_outbox_root outbox
                   in
                   let database =
                     { lock = Eio.Mutex.create ()
                        ; task_catalog_cache = Atomic.make None
                        ; unread_continuation = Atomic.make None
                        ; tag_catalog_cache = Atomic.make None
                        ; notification_lock = Eio.Mutex.create ()
                     ; sw
                     ; dispatch_stream =
                         Eio.Stream.create dependencies.limits.dispatcher_capacity
                     ; dispatch_slots =
                         Eio.Semaphore.make dependencies.limits.dispatcher_capacity
                     ; dependencies
                     ; database_path = path
                     ; graph_uuid = inspection.location.graph_id
                     ; graph_name
                     ; schema = Graph.{ major = 65; minor = 33 }
                     ; admission_facts =
                         [ Graph.Remote_flag_true
                         ; Synced_graph_identity inspection.location.graph_id
                         ; Lossless_codec
                         ; Ownership_verified
                         ]
                     ; reader_callbacks = callbacks
                     ; storage_session = None
                     ; ownership
                     ; release_slot
                     ; closed = false
                     ; generation = current_generation
                     ; projection = 0
                     ; timeline_versions = empty_timeline_history ()
                     ; timeline_serial = 0
                     ; timeline_proof_available = true
                     ; timeline_authoritative = authoritative_database
                     ; authoritative_connection
                     ; authoritative_listener
                     ; authoritative_reports
                     ; receipts = []
                     ; outbox
                     ; queryable_outbox
                     ; queryable_block_effects
                     ; queryable_page_effects
                     ; queryable_children_effects
                     ; sync_revision
                     ; durable_sync_revision = sync_revision
                     ; durable_outbox
                     ; checkpoint
                     ; checkpoint_metadata
                     ; subscriptions = []
                     ; snapshots = []
                     }
                   in
                   release_slot := Some database;
                   Eio.Switch.on_release sw (fun () ->
                     match !release_slot with
                     | None -> ()
                     | Some database -> ignore (close database));
                   Eio.Fiber.fork_daemon ~sw (fun () ->
                     let rec dispatch () =
                       match Eio.Stream.take database.dispatch_stream with
                       | Stop_dispatch -> ()
                       | Dispatch_change (change, queued) ->
                         Eio.Semaphore.release database.dispatch_slots;
                         let subscriptions =
                           Eio.Mutex.use_rw ~protect:true database.lock (fun () ->
                             List.filter
                               (fun (subscription : subscription) ->
                                  Live_subscription.is_live subscription.subscription_state)
                               database.subscriptions)
                         in
                         let after_revision =
                           match change with
                           | Types.Exact { after_revision; _ }
                           | Projection_resync_required { after_revision; _ } ->
                             after_revision
                         in
                         List.iter
                           (fun (subscription : subscription) ->
                              if
                                Eio.Stream.length subscription.events
                                >= dependencies.limits.dispatcher_capacity
                              then (
                                while
                                  Option.is_some
                                    (Eio.Stream.take_nonblocking subscription.events)
                                do
                                  ()
                                done;
                                Eio.Stream.add
                                  subscription.events
                                  (Some
                                     (Types.Projection_resync_required
                                        { generation = database.generation
                                        ; after_revision
                                        ; reason = Dispatcher_retention_exceeded
                                        })))
                              else Eio.Stream.add subscription.events (Some change))
                           subscriptions;
                         Eio.Promise.resolve queued ();
                         dispatch ()
                     in
                     dispatch ();
                     `Stop_daemon);
                   transferred := true;
                   installed_listener := None;
                   Ok database)))
;;

let open_ ~sw dependencies inspection ~graph_name =
  (try collect_retired_mirrors inspection.location with _ ->
     report_warning "journal: phase=cleanup operation=collectRetiredMirrors code=collectionPending\n");
  if String.trim graph_name = ""
  then Error Types.Invalid_graph_name
  else (
    match inspection.presence with
    | Types.Absent _ -> Error Types.Mirror_absent
    | Types.Available _ ->
      let graph_directory = Filename.dirname inspection.location.database_path in
      (match Ownership.acquire ~graph_directory with
       | Error Ownership.Already_owned -> Error Types.Ownership_conflict
       | Error (Unavailable message) -> Error (Types.Open_resource_failed message)
       | Ok ownership ->
         let generation_matches =
           match inspection.presence, inspect_durable_mirror inspection.location with
           | ( Types.Available { generation = expected; _ }
             , Ok { presence = Available { generation = current; _ }; _ } ) ->
             Types.Mirror_generation.equal expected current
           | _ -> false
         in
         (match
            if generation_matches
            then open_owned ~sw dependencies inspection ~graph_name ownership
            else Error Types.Attachment_stale
          with
          | Ok _ as opened -> opened
          | Error _ as error ->
            ignore (Ownership.release ownership);
            error
          | exception exn ->
            ignore (Ownership.release ownership);
            Error (Types.Open_resource_failed (Printexc.to_string exn)))))
;;

module Intent_store = Logseq_db_storage.Mutation_effect_store

let intent_store_error = function
  | Intent_store.Identity_conflict -> Types.Mutation_identity_conflict
  | Invalid_input message -> Types.Invalid_local_mutation message
  | Storage_failure message -> Types.Local_commit_persistence_failed message
;;

let with_intent_store ?(initialize = true) database operation =
  try
    let sqlite = Sqlite3.db_open ~mode:`NO_CREATE database.database_path in
    Fun.protect
      ~finally:(fun () -> ignore (Sqlite3.db_close sqlite))
      (fun () ->
         match if initialize then Intent_store.initialize_database sqlite else Ok () with
         | Error error -> Error (intent_store_error error)
         | Ok () -> operation sqlite)
  with
  | exn -> Error (Types.Local_commit_persistence_failed (Printexc.to_string exn))
;;

let inspect_intent_locked database (intent : local_intent) =
  if not (Graph.Uuid.equal database.graph_uuid intent.graph_uuid)
  then Error Types.Mutation_identity_conflict
  else
    with_intent_store database (fun sqlite ->
      match
        Intent_store.read
          sqlite
          ~namespace:intent.namespace
          ~mutation_id:intent.mutation_id
      with
      | Error error -> Error (intent_store_error error)
      | Ok None -> Error (Types.Invalid_local_mutation "Intent was not prepared")
      | Ok (Some row) when row.payload <> intent.encoded ->
        Error Types.Mutation_identity_conflict
      | Ok (Some { evidence = None; _ }) -> Ok Intent_pending
      | Ok (Some { evidence = Some evidence; _ }) ->
        let decoded =
          Result.bind (Mutation_pure_intent.decode_rejection intent evidence) (function
            | Some error -> Ok (Intent_rejected error)
            | None ->
              Result.map
                (fun proof -> Intent_committed proof)
                (Mutation_pure_intent.decode_commit intent evidence))
        in
        decoded
        |> Result.map_error (fun message -> Types.Local_commit_persistence_failed message))
;;

let write_outbox ?(terminal_batches = []) ?intent_commit ~committed database =
  let delta, durable_outbox =
    outbox_write_set database ~revision:database.sync_revision database.outbox
  in
  let receipts =
    List.filter_map Persistence_receipt_v1.encode_mutation database.receipts
  in
  let terminal_batches =
    List.map Persistence_receipt_v1.encode_terminal_batch terminal_batches
  in
  let sqlite = Sqlite3.db_open ~mode:`NO_CREATE database.database_path in
  Fun.protect
    ~finally:(fun () ->
      let closed =
        try Sqlite3.db_close sqlite with
        | Sqlite3.SqliteError _ -> false
      in
      if not closed
      then
        report_warning
          "journal: phase=cleanup operation=closeSqlite scope=temporaryStorageHandle \
           code=closePending recovery=reopen\n")
    (fun () ->
       let rc_result rc =
         if Sqlite3.Rc.is_success rc then Ok () else Error (Sqlite3.errmsg sqlite)
       in
       Result.bind
         (rc_result (Sqlite3.exec sqlite "BEGIN IMMEDIATE"))
         (fun () ->
            let rollback message =
              ignore (Sqlite3.exec sqlite "ROLLBACK");
              Error message
            in
            match Logseq_db_storage.Sync_outbox_store.apply_delta sqlite delta with
            | Error message -> rollback message
            | Ok () ->
              (match
                 Logseq_db_storage.Mutation_receipt_store.upsert_mutations sqlite receipts
               with
               | Error message -> rollback message
               | Ok () ->
                 (match
                    Logseq_db_storage.Mutation_receipt_store.upsert_terminal_batches
                      sqlite
                      terminal_batches
                  with
                  | Error message -> rollback message
                  | Ok () ->
                    let intent_result =
                      match intent_commit with
                      | None -> Ok ()
                      | Some (proof : intent_commit) ->
                        Intent_store.commit
                          sqlite
                          ~namespace:proof.intent.namespace
                          ~mutation_id:proof.intent.mutation_id
                          ~payload:proof.intent.encoded
                          ~evidence:proof.encoded
                        |> Result.map (fun _ -> ())
                        |> Result.map_error (function
                          | Intent_store.Identity_conflict ->
                            "Durable intent identity conflict"
                          | Invalid_input message | Storage_failure message -> message)
                    in
                    (match intent_result with
                     | Error message -> rollback message
                     | Ok () ->
                       (match rc_result (Sqlite3.exec sqlite "COMMIT") with
                        | Ok () ->
                          committed := true;
                          database.durable_outbox <- durable_outbox;
                          database.durable_sync_revision <- database.sync_revision;
                          Ok ()
                        | Error message -> rollback message))))))
;;

let persist_outbox ?terminal_batches ?intent_commit ?(committed = ref false) database =
  try
    let recovered =
      match database.storage_session with
      | Some session when Storage_session.can_reopen_after_rollback session ->
        Result.map (fun _ -> ()) (open_authoritative_writer database (Some session))
      | _ -> Ok ()
    in
    Result.bind recovered (fun () ->
      write_outbox ?terminal_batches ?intent_commit ~committed database)
  with
  | Sqlite3.Error message
  | Sqlite3.SqliteError message
  | Sqlite3.InternalError message when not !committed -> Error message
;;

let serialize_commit database operation =
  Eio.Mutex.use_rw ~protect:true database.notification_lock (fun () ->
    Eio.Semaphore.acquire database.dispatch_slots;
    let owns_reservation = ref true in
    Fun.protect
      ~finally:(fun () ->
        if !owns_reservation then Eio.Semaphore.release database.dispatch_slots)
      (fun () ->
         let change, outcome = operation () in
         (match change with
          | None ->
            Eio.Semaphore.release database.dispatch_slots;
            owns_reservation := false
          | Some change ->
            let queued, resolve_queued = Eio.Promise.create () in
            Eio.Stream.add
              database.dispatch_stream
              (Dispatch_change (change, resolve_queued));
            owns_reservation := false;
            Eio.Promise.await queued);
         outcome))
;;

let capture_account_uuid (intent : local_intent) =
  let open Yojson.Safe.Util in
  try
    let payload = Yojson.Safe.from_string intent.payload in
    let owner = member "owner" payload in
    let canonical_owner = Yojson.Safe.to_string (Yojson.Safe.sort owner) in
    let namespace = Digestif.SHA256.digest_string canonical_owner |> Digestif.SHA256.to_hex in
    if member "version" payload = `Int 1
       && member "graph" owner = `String (Graph.Uuid.to_string intent.graph_uuid)
       && namespace = intent.namespace
    then Graph.Uuid.of_string (to_string (member "user" owner)) |> Result.to_option
    else None
  with Yojson.Json_error _ | Type_error _ -> None
;;

let commit_local_with_intent ?intent database ~expected mutation =
  serialize_commit database (fun () ->
    let change, outcome =
      Eio.Mutex.use_rw ~protect:true database.lock (fun () ->
        let calculate () =
          if database.closed
          then None, Error Types.Local_database_closed
          else (
            let prior =
              match intent with
              | None -> Ok Intent_pending
              | Some intent -> inspect_intent_locked database intent
            in
            match prior with
            | Error error -> None, Error error
            | Ok (Intent_committed proof) ->
              None, Ok (Types.Local_committed proof.outcome)
            | Ok (Intent_rejected error) -> None, Error error
            | Ok Intent_pending ->
              (match Overlay_planner.validate mutation with
               | Error message -> None, Error (Types.Invalid_local_mutation message)
               | Ok () ->
                 let id = mutation_id mutation in
                 let fingerprint = fingerprint mutation in
                 (match existing_mutation database id fingerprint with
                  | Ok (Some _) when Option.is_some intent ->
                    None, Error Types.Mutation_identity_conflict
                  | Ok (Some existing) -> None, Ok (Types.Local_existing existing)
                  | Error error -> None, Error error
                  | Ok None ->
                    let context = read_context (snapshot_of_database database) in
                    (match required_preconditions expected mutation with
                     | Error error -> None, Error error
                     | Ok () when not (preconditions_match context expected) ->
                       None, Error Types.Target_precondition_conflict
                     | Ok () ->
                       let intent_time_ms = database.dependencies.epoch_ms () in
                       (match
                          planned_effect database context ~now:intent_time_ms mutation
                        with
                        | Error error -> None, Error error
                        | Ok (effect_footprint, delete_artifacts) ->
                          let append_creator =
                            match mutation with
                            | Types.Append_journal _ ->
                              let authoritative = authoritative_database database in
                              (match List.assoc_opt created_by_ident
                                       (Datascript.schema authoritative) with
                               | Some { Datascript.value_type = Some RefType; _ } ->
                                 let creator = Option.bind intent capture_account_uuid in
                                 Option.bind creator (existing_capture_creator authoritative)
                               | _ -> None)
                            | _ -> None
                          in
                          let candidate_record =
                            local_candidate_record
                              database
                              context
                              ?append_creator
                              ~fingerprint
                              ~effect_footprint
                              ~delete_artifacts
                              ~intent_time_ms
                              mutation
                          in
                          if not (local_candidate_fits database candidate_record)
                          then None, Error Types.Planner_limit_exceeded
                          else (
                            let previous_projection = database.projection in
                            let previous_receipts = database.receipts in
                            let previous_outbox = database.outbox in
                            let previous_sync_revision = database.sync_revision in
                            let before = database.projection in
                            let candidate_after = before + 1 in
                            let applied = mutation_has_logical_effect context mutation in
                            let after = if applied then candidate_after else before in
                            database.projection <- after;
                            let block_uuids, page_uuids, structure_interests =
                              change_for_effect effect_footprint
                            in
                            let summary =
                              if applied
                              then
                                bounded_logical_summary
                                  database
                                  ~block_uuids
                                  ~page_uuids
                                  ~structure_interests
                              else Types.No_logical_change
                            in
                            let commit =
                              { Types.mutation_id = id
                              ; status = (if applied then Applied else No_change)
                              ; generation = database.generation
                              ; before_projection_revision = projection_revision before
                              ; after_projection_revision = projection_revision after
                              ; logical_change_summary = summary
                              }
                            in
                            if not applied
                            then
                              database.receipts
                              <- (id, fingerprint, Commit_receipt commit)
                                 :: database.receipts;
                            if applied
                            then (
                              database.outbox <- database.outbox @ [ candidate_record ];
                              database.sync_revision <- database.sync_revision + 1);
                            let persisted =
                              match intent with
                              | None -> persist_outbox database
                              | Some intent ->
                                (match Mutation_pure_intent.committed intent commit with
                                 | Error message -> Error message
                                 | Ok intent_commit ->
                                   persist_outbox ~intent_commit database)
                            in
                            match persisted with
                            | Error message ->
                              database.projection <- previous_projection;
                              database.receipts <- previous_receipts;
                              database.outbox <- previous_outbox;
                              database.sync_revision <- previous_sync_revision;
                              None, Error (Types.Local_commit_persistence_failed message)
                            | Ok () ->
                              if applied then refresh_queryable_outbox database;
                              database.receipts <- [];
                              if not applied
                              then None, Ok (Types.Local_committed commit)
                              else (
                                let change =
                                  match summary with
                                  | Types.Exact_logical_change _ ->
                                    Types.Exact
                                      { generation = database.generation
                                      ; before_revision = projection_revision before
                                      ; after_revision = projection_revision after
                                      ; block_uuids
                                      ; page_uuids
                                      ; structure_interests
                                      }
                                  | Logical_resync_required reason ->
                                    Projection_resync_required
                                      { generation = database.generation
                                      ; after_revision = projection_revision after
                                      ; reason
                                      }
                                  | No_logical_change -> assert false
                                in
                                Some change, Ok (Types.Local_committed commit))))))))
        in
        let change, outcome = calculate () in
        match intent, outcome with
        | Some intent, Error Types.Mutation_identity_conflict
          when match
                 existing_mutation
                   database
                   intent.mutation_id
                   (fingerprint intent.mutation)
               with
               | Ok (Some _) -> true
               | _ -> false ->
          (* A legacy same-payload receipt can prove that a write happened, but
             did not persist its original point. It proves neither a new commit
             point nor non-application of this stable intent. Keep recovery pending. *)
          change, outcome
        | Some intent, Error error when not database.closed ->
          (match Mutation_pure_intent.rejection intent error with
           | None -> change, outcome
           | Some evidence ->
             (match
                with_intent_store database (fun sqlite ->
                  Intent_store.commit
                    sqlite
                    ~namespace:intent.namespace
                    ~mutation_id:intent.mutation_id
                    ~payload:intent.encoded
                    ~evidence
                  |> Result.map (fun _ -> ())
                  |> Result.map_error intent_store_error)
              with
              | Ok () -> change, outcome
              | Error error -> None, Error error))
        | _ -> change, outcome)
    in
    change, outcome)
;;

let commit_local database ~expected mutation =
  commit_local_with_intent database ~expected mutation
;;

let local_intent_id (intent : local_intent) = intent.mutation_id
let local_intent_payload (intent : local_intent) = intent.payload
let intent_commit_outcome (proof : intent_commit) = proof.outcome
let intent_commit_targets (proof : intent_commit) = proof.intent.targets

let persist_local_intent database ~namespace ~payload ~expected mutation =
  match
    Mutation_pure_intent.create
      ~namespace
      ~graph_uuid:database.graph_uuid
      ~payload
      ~expected
      mutation
  with
  | Error message -> Error (Types.Invalid_local_mutation message)
  | Ok intent ->
    Eio.Mutex.use_rw ~protect:true database.lock (fun () ->
      if database.closed
      then Error Types.Local_database_closed
      else
        with_intent_store database (fun sqlite ->
          Intent_store.prepare
            sqlite
            ~namespace
            ~mutation_id:intent.mutation_id
            ~payload:intent.encoded
          |> Result.map (fun _ -> intent)
          |> Result.map_error intent_store_error))
;;

let find_local_intent database ~namespace ~mutation_id =
  Eio.Mutex.use_rw ~protect:true database.lock (fun () ->
    if database.closed
    then Error Types.Local_database_closed
    else
      with_intent_store ~initialize:false database (fun sqlite ->
        match Intent_store.read sqlite ~namespace ~mutation_id with
        | Error error -> Error (intent_store_error error)
        | Ok None -> Ok None
        | Ok (Some row) ->
          Mutation_pure_intent.decode
            ~namespace
            ~graph_uuid:database.graph_uuid
            row.payload
          |> Result.map Option.some
          |> Result.map_error (fun message ->
            Types.Local_commit_persistence_failed message)))
;;

let inspect_local_intent database intent =
  Eio.Mutex.use_rw ~protect:true database.lock (fun () ->
    if database.closed
    then Error Types.Local_database_closed
    else inspect_intent_locked database intent)
;;

let commit_local_intent database (intent : local_intent) =
  match
    commit_local_with_intent ~intent database ~expected:intent.expected intent.mutation
  with
  | Error error -> Error error
  | Ok _ ->
    (match inspect_local_intent database intent with
     | Ok (Intent_committed proof) -> Ok proof
     | Ok (Intent_rejected error) -> Error error
     | Ok Intent_pending ->
       Error (Types.Local_commit_persistence_failed "Missing atomic commit evidence")
     | Error error -> Error error)
;;

let pending_local_intents database ~namespace ~after ~limit =
  Eio.Mutex.use_rw ~protect:true database.lock (fun () ->
    if database.closed
    then Error Types.Local_database_closed
    else
      with_intent_store ~initialize:false database (fun sqlite ->
        match Intent_store.pending sqlite ~namespace ~after ~limit with
        | Error error -> Error (intent_store_error error)
        | Ok page ->
          let decode (row : Intent_store.record) =
            Mutation_pure_intent.decode
              ~namespace
              ~graph_uuid:database.graph_uuid
              row.payload
            |> Result.map_error (fun message ->
              Types.Local_commit_persistence_failed message)
            |> fun result ->
            Result.bind result (fun intent ->
              if Graph.Uuid.equal row.mutation_id intent.mutation_id
              then Ok intent
              else Error Types.Mutation_identity_conflict)
          in
          let rec decode_all = function
            | [] -> Ok []
            | row :: rest ->
              Result.bind (decode row) (fun intent ->
                Result.map (fun rest -> intent :: rest) (decode_all rest))
          in
          Result.map (fun items -> { items; next = page.next }) (decode_all page.items)))
;;

let acknowledge_rejected_local_intent database (intent : local_intent) =
  Eio.Mutex.use_rw ~protect:true database.lock (fun () ->
    if database.closed
    then Error Types.Local_database_closed
    else (
      match inspect_intent_locked database intent with
      | Ok (Intent_rejected error) ->
        let evidence = Mutation_pure_intent.rejection intent error |> Option.get in
        with_intent_store database (fun sqlite ->
          Intent_store.acknowledge
            sqlite
            ~namespace:intent.namespace
            ~mutation_id:intent.mutation_id
            ~evidence
          |> Result.map_error intent_store_error)
      | Ok _ -> Error (Types.Invalid_local_mutation "Intent has no settled rejection")
      | Error error -> Error error))
;;

let acknowledge_local_intent database (proof : intent_commit) =
  Eio.Mutex.use_rw ~protect:true database.lock (fun () ->
    if database.closed
    then Error Types.Local_database_closed
    else if not (Graph.Uuid.equal database.graph_uuid proof.intent.graph_uuid)
    then Error Types.Mutation_identity_conflict
    else
      with_intent_store database (fun sqlite ->
        Intent_store.acknowledge
          sqlite
          ~namespace:proof.intent.namespace
          ~mutation_id:proof.intent.mutation_id
          ~evidence:proof.encoded
        |> Result.map_error intent_store_error))
;;

let retry_blocked database ~expected ~mutation_id =
  Eio.Mutex.use_rw ~protect:true database.lock (fun () ->
    if database.closed
    then Error Types.Blocked_retry_database_closed
    else (
      match
        List.find_opt
          (fun (record : outbox_record) ->
             Graph.Uuid.equal mutation_id record.mutation_id
             && record.transport_state = Types.Blocked)
          database.outbox
      with
      | None -> Error Types.Blocked_mutation_missing
      | Some record when not record.same_id_retry_eligible ->
        Error Types.Blocked_retry_ineligible
      | Some _
        when not
               (preconditions_match
                  (read_context (snapshot_of_database database))
                  expected) -> Error Types.Blocked_retry_precondition_conflict
      | Some record ->
        let previous_projection = database.projection in
        let previous_sync_revision = database.sync_revision in
        let logical_before = snapshot_of_database database in
        let previous_state = record.transport_state in
        let previous_prior = record.blocked_prior_state in
        let previous_reason = record.blocked_reason in
        let previous_eligible = record.same_id_retry_eligible in
        record.transport_state <- Types.Queued;
        record.blocked_prior_state <- None;
        record.blocked_reason <- None;
        record.same_id_retry_eligible <- false;
        let before = database.projection in
        let candidate_after = before + 1 in
        let logical_after =
          snapshot_for_sources database (authoritative_database database) database.outbox
        in
        let logical_change_summary =
          logical_change_for_effects
            database
            ~before:logical_before
            ~after:logical_after
            [ record.effect_footprint ]
        in
        let applied = logical_change_summary <> Types.No_logical_change in
        let after = if applied then candidate_after else before in
        database.projection <- after;
        database.sync_revision <- database.sync_revision + 1;
        (match persist_outbox database with
         | Error message ->
           database.projection <- previous_projection;
           database.sync_revision <- previous_sync_revision;
           record.transport_state <- previous_state;
           record.blocked_prior_state <- previous_prior;
           record.blocked_reason <- previous_reason;
           record.same_id_retry_eligible <- previous_eligible;
           Error (Types.Blocked_retry_persistence_failed message)
         | Ok () ->
           refresh_queryable_outbox database;
           Ok
             { Types.mutation_id
             ; status = (if applied then Applied else No_change)
             ; generation = database.generation
             ; before_projection_revision = projection_revision before
             ; after_projection_revision = projection_revision after
             ; logical_change_summary
             })))
;;

let discard_blocked database ~mutation_id =
  Eio.Mutex.use_rw ~protect:true database.lock (fun () ->
    if database.closed
    then Error Types.Blocked_discard_database_closed
    else (
      match
        List.find_opt
          (fun (record : outbox_record) ->
             Graph.Uuid.equal mutation_id record.mutation_id
             && record.transport_state = Types.Blocked)
          database.outbox
      with
      | None -> Error Types.Blocked_discard_missing
      | Some record ->
        let previous_outbox = database.outbox in
        let previous_receipts = database.receipts in
        let previous_sync_revision = database.sync_revision in
        let revision = projection_revision database.projection in
        let commit =
          { Types.mutation_id
          ; generation = database.generation
          ; before_projection_revision = revision
          ; after_projection_revision = revision
          ; logical_change_summary = No_logical_change
          }
        in
        let prior_reason = Option.value record.blocked_reason ~default:Types.Rejected in
        database.outbox
        <- List.filter
             (fun (candidate : outbox_record) ->
                not (Graph.Uuid.equal mutation_id candidate.mutation_id))
             database.outbox;
        database.receipts
        <- (mutation_id, record.fingerprint, Discarded_receipt (commit, prior_reason))
           :: List.filter
                (fun (candidate, _, _) -> not (Graph.Uuid.equal mutation_id candidate))
                database.receipts;
        database.sync_revision <- database.sync_revision + 1;
        (match persist_outbox database with
         | Ok () ->
           refresh_queryable_outbox database;
           database.receipts <- [];
           Ok commit
         | Error message ->
           database.outbox <- previous_outbox;
           database.receipts <- previous_receipts;
           database.sync_revision <- previous_sync_revision;
           Error (Types.Blocked_discard_persistence_failed message))))
;;

let sync_token revision =
  token Types.sync_token_of_string (Printf.sprintf "sync-token:v1:%d" revision)
;;

let mutation_fingerprint value =
  token Types.Mutation_fingerprint.of_string ("mutation-fingerprint:v1:" ^ value)
;;

let crypto_item_id revision index mutation_id =
  token
    Types.Crypto_item_id.of_string
    (Printf.sprintf
       "crypto-item:v1:%d:%d:%s"
       revision
       index
       (Graph.Uuid.to_string mutation_id))
;;

let batch_id (first : outbox_record) =
  token
    Types.Submission_batch_id.of_string
    (Printf.sprintf
       "submission-batch:v1:%s:%d"
       (Graph.Uuid.to_string first.mutation_id)
       (first.attempt_count + 1))
;;

let descriptor (record : outbox_record) =
  { Types.mutation_id = record.mutation_id
  ; fingerprint = mutation_fingerprint record.fingerprint
  ; state = record.transport_state
  ; operation = operation_of_mutation record.mutation
  ; dependency_eligible = record.transport_state <> Types.Blocked
  ; attempt_count = record.attempt_count
  ; plaintext_bytes = String.length record.normalized_transaction
  ; protected_bytes = Option.map String.length record.protected_transaction
  }
;;

let inspect_sync database =
  Eio.Mutex.use_rw ~protect:true database.lock (fun () ->
    if database.closed
    then Error Types.Sync_database_closed
    else
      Ok
        (Types.sync_view
           ~token:(sync_token database.sync_revision)
           ~checkpoint:database.checkpoint
           ~submissions:(List.map descriptor database.outbox)))
;;

let submission_records database ids =
  let by_id = Hashtbl.create (List.length ids) in
  let key = Graph.Uuid.to_string in
  List.iter (fun id -> Hashtbl.add by_id (key id) None) ids;
  let rec collect remaining = function
    | [] -> ()
    | _ when remaining = 0 -> ()
    | (record : outbox_record) :: rest ->
      let id = key record.mutation_id in
      (match Hashtbl.find_opt by_id id with
       | Some None ->
         Hashtbl.replace by_id id (Some record);
         collect (remaining - 1) rest
       | _ -> collect remaining rest)
  in
  collect (Hashtbl.length by_id) database.outbox;
  List.filter_map (fun id -> Hashtbl.find by_id (key id)) ids
;;

let batch_records database id =
  List.filter
    (fun (record : outbox_record) ->
       match record.transport_state with
       | Types.Submitted candidate
       | Accepted_pending_authoritative candidate
       | Stale_rejected_pending_authoritative { batch_id = candidate; _ } ->
         Types.Submission_batch_id.equal candidate id
       | Queued | Blocked -> false)
    database.outbox
;;

let records_for_ids records ids =
  List.map
    (fun id ->
       List.find
         (fun (record : outbox_record) -> Graph.Uuid.equal record.mutation_id id)
         records)
    ids
;;

let mutation_required_uuids (record:outbox_record) = match record.mutation with
  | Types.Append_journal{root;_}->
    (if record.append_create then [] else record.effect_footprint.page_uuids)
    @ (Overlay_planner.append_nodes root
       |> Rrbvec.fold_left (fun required (node : Types.append_node) ->
         Option.to_list node.bot_page @ Option.to_list node.task_status @ required) [])
  | Types.Set_asset_reference { block; asset; _ } -> [ block; asset ]
  | Types.Publish_asset { block; _ }
  | Types.Save_block { block; _ }
  | Delete_blocks { root = block; _ }
  | Set_task_status { block; _ }
  | Clear_task_status { block; _ } -> [ block ]
  | Insert_blocks { parent; _ } -> [ parent ]
  | Create_journal_page _ -> []
;;


let first_submission_dependency_conflict database selected =
  let selected_ids = Hashtbl.create (List.length selected) in
  let key = Graph.Uuid.to_string in
  List.iter
    (fun (record : outbox_record) -> Hashtbl.add selected_ids (key record.mutation_id) ())
    selected;
  let owners = Hashtbl.create 16 in
  let rec index_before sequence = function
    | (record : outbox_record) :: rest when record.sequence < sequence ->
      if record.transport_state = Types.Queued
      then
        List.iter
          (fun introduced ->
             let uuid = key introduced in
             if not (Hashtbl.mem owners uuid)
             then Hashtbl.add owners uuid record.mutation_id)
          (mutation_introduced_uuids record);
      index_before sequence rest
    | rest -> rest
  in
  let remaining = ref database.outbox in
  List.find_map
    (fun (record : outbox_record) ->
       match mutation_required_uuids record with
       | [] -> None
       | required ->
         remaining := index_before record.sequence !remaining;
         if
           List.exists
             (fun uuid ->
                Hashtbl.find_opt owners (key uuid)
                |> Option.exists (fun id -> not (Hashtbl.mem selected_ids (key id))))
             required
         then Some record.mutation_id
         else None)
    selected
;;

let expected_origin_cursor (record : outbox_record) =
  Transition.expected_origin_cursor
    ~baseline:record.submission_t_before
    ~ordinal:record.submission_ordinal
    ~count:record.submission_count
;;

let rec authoritative_tree_is_present database ~parent (tree : Types.block_tree) =
  match block_of_database database tree.uuid with
  | None -> false
  | Some (record : Types.block_record) ->
    Graph.Uuid.equal record.block.parent parent
    && String.equal record.block.title tree.title
    && List.for_all
         (authoritative_tree_is_present database ~parent:tree.uuid)
         tree.children
;;

let option_satisfies predicate = function
  | Some value -> predicate value
  | None -> false
;;

let authoritative_import_matches
      ?(reference_superseded = false)
      database
      ~parent
      (tree : Types.block_tree)
  = function
  | None -> true
  | Some (asset : Types.asset_metadata) ->
    (asset.replace_reference = None
     || reference_superseded
     || block_of_database database parent
        |> option_satisfies (fun holder ->
          asset_reference_matches holder (Some tree.uuid)))
    && authoritative_asset_version database tree.uuid = Some asset.version
    &&
      (match
         entity_of_uuid database tree.uuid, entity_of_ident database "logseq.class/Asset"
       with
      | Some entity, Some asset_class ->
        entity_has_ref database entity "block/tags" asset_class
        && one database entity "logseq.property.asset/size"
           = Some (Datascript.Int64 asset.size)
      | _ -> false)
;;

let promised_task_tag_satisfied database changes_task_tag ~present (value : Types.block_record) =
  not (changes_task_tag value.block.uuid)
  || (match task_class_uuid database with
      | Some task -> List.exists (Graph.Uuid.equal task) value.block.tags = present
      | None -> not present)
;;

let promised_bot_page_satisfied (node : Types.append_node) (value : Types.block_record) =
  Option.for_all (fun page -> List.exists (Graph.Uuid.equal page) value.block.refs) node.bot_page
;;

let promised_insert_status_satisfied database changes_task_tag ~read ~selected_status uuid =
  let task_tag = changes_task_tag uuid in
  (not task_tag && Option.is_none selected_status)
  || (read uuid
      |> option_satisfies (fun (value : Types.block_record) ->
        value.task_status =
          Option.map (fun id -> Types.Status_uuid id)
            (initial_task_status database ~task_tag selected_status)
        && promised_task_tag_satisfied database changes_task_tag ~present:true value))
;;

let delete_requirement_satisfied database ~root (record : outbox_record) =
  match record.delete_artifacts with
  | Some { property_guard = Some guard; property_patches; _ } ->
    (match entity_of_uuid database guard.replacement_uuid with
     | None -> false
     | Some replacement ->
       List.for_all
         (fun (patch : delete_property_patch) ->
            entity_of_uuid database patch.holder_uuid
            |> option_satisfies (fun holder ->
              one database holder patch.property_ident = Some (Datascript.Ref replacement)))
         property_patches)
  | Some _ -> Option.is_none (entity_of_uuid database root)
  | None -> false
;;

let authoritative_satisfies_record database ~status_superseded (record : outbox_record) =
  let changes_task_tag = record_changes_task_tag ~submitted:true record in
  let tag_satisfied = promised_task_tag_satisfied database changes_task_tag in
  match record.mutation with
  | Types.Append_journal{root;journal_day;asset;_}->
    let rec matches parent (node:Types.append_node)=match block_of_database database node.uuid with
      | Some value->(match parent with None->true|Some parent->value.block.parent=parent)
        && value.block.title=append_block_title node
        && (status_superseded node.uuid
            || (value.task_status =
                Option.map (fun id -> Types.Status_uuid id)
                  (append_task_status database changes_task_tag node)
                && tag_satisfied ~present:true value))
        && promised_bot_page_satisfied node value
        && Rrbvec.for_all(matches(Some node.uuid))node.children
      | None->false in
    let asset_satisfied = match asset with
      | None -> true
      | Some asset ->
        asset.replace_reference=None
        && (match entity_of_uuid database root.uuid, entity_of_ident database "logseq.class/Asset" with
          | Some entity, Some asset_class ->
            entity_has_ref database entity "block/tags" asset_class
            && authoritative_asset_version database root.uuid = Some asset.version
            && one database entity "logseq.property.asset/size" = Some (Datascript.Int64 asset.size)
          | _ -> false)
    in
    matches None root && asset_satisfied
    && (match block_of_database database root.uuid with
      | Some value->(match page_of_database database value.block.page with
        |Some page->not page.page.recycled && page.page.kind=Graph.Journal_page{journal_day}
          && value.block.parent=page.page.uuid|None->false)
      |None->false)
  | Types.Set_asset_reference { block; asset; _ } ->
    block_of_database database block
    |> option_satisfies (fun holder -> asset_reference_matches holder (Some asset))
  | Types.Publish_asset { block; version; _ } ->
    (match entity_of_uuid database block with
     | None -> false
     | Some entity ->
       (match one database entity "logseq.property.asset/remote-metadata" with
        | Some (Datascript.Map fields) ->
          List.assoc_opt (Datascript.Keyword "checksum") fields
          = Some (Datascript.String version.checksum)
          && List.assoc_opt (Datascript.Keyword "type") fields
             = Some (Datascript.String version.file_type)
        | _ -> false))
  | Types.Save_block { block; title; _ } ->
    block_of_database database block
    |> option_satisfies (fun (record : Types.block_record) ->
      String.equal record.block.title title)
  | Insert_blocks { parent; tree; asset; initial_task_status; _ } ->
    authoritative_tree_is_present database ~parent tree
    && (status_superseded tree.uuid
        || promised_insert_status_satisfied database changes_task_tag
             ~read:(block_of_database database) ~selected_status:initial_task_status tree.uuid)
    && authoritative_import_matches database ~parent tree asset
  | Delete_blocks { root; _ } -> delete_requirement_satisfied database ~root record
  | Create_journal_page { page; title; journal_day; _ } ->
    page_of_database database page
    |> option_satisfies (fun (record : Types.page_record) ->
      String.equal record.page.title title
      && record.page.kind = Graph.Journal_page { journal_day })
  | Set_task_status { block; status; _ } ->
    block_of_database database block
    |> option_satisfies (fun (record : Types.block_record) ->
      record.task_status
      = Option.bind (status_entity database status) (fun entity ->
        Option.map (fun uuid -> Types.Status_uuid uuid) (uuid_of_entity database entity)))
  | Clear_task_status { block; _ } ->
    block_of_database database block
    |> option_satisfies (fun (record : Types.block_record) ->
      Option.is_none record.task_status && tag_satisfied ~present:false record)
;;

let mutation_supersedes earlier later =
  match earlier, later with
  | ( Types.Set_asset_reference { block = earlier; _ }
    , Set_asset_reference { block = later; _ } ) -> Graph.Uuid.equal earlier later
  | Types.Save_block { block = earlier; _ }, Save_block { block = later; _ } ->
    Graph.Uuid.equal earlier later
  | ( (Set_task_status { block = earlier; _ } | Clear_task_status { block = earlier; _ })
    , (Set_task_status { block = later; _ } | Clear_task_status { block = later; _ }) ) ->
    Graph.Uuid.equal earlier later
  | _ -> false
;;

let rec authoritative_tree_satisfies database ~later ~parent (tree : Types.block_tree) =
  match block_of_database database tree.uuid with
  | None -> false
  | Some (record : Types.block_record) ->
    let title_superseded =
      List.exists
        (fun (later : outbox_record) ->
           match later.mutation with
           | Types.Save_block { block; _ } -> Graph.Uuid.equal block tree.uuid
           | _ -> false)
        later
    in
    Graph.Uuid.equal record.block.parent parent
    && (title_superseded || String.equal record.block.title tree.title)
    && List.for_all
         (authoritative_tree_satisfies database ~later ~parent:tree.uuid)
         tree.children
;;

let accepted_record_satisfied database records (record : outbox_record) =
  let later = List.filter (fun later -> later.sequence > record.sequence) records in
  let status_changes = lazy (
    List.fold_left (fun changes (later : outbox_record) ->
      match later.mutation with
      | Set_task_status { block; _ } | Clear_task_status { block; _ } ->
        Uuid_map.add (Graph.Uuid.to_string block) () changes
      | _ -> changes) Uuid_map.empty later)
  in
  let status_superseded uuid =
    Uuid_map.mem (Graph.Uuid.to_string uuid) (Lazy.force status_changes)
  in
  if
    List.exists
      (fun (later : outbox_record) -> mutation_supersedes record.mutation later.mutation)
      later
  then (
    match record.mutation with
    | Types.Clear_task_status { block; _ } ->
      let changes_task_tag = record_changes_task_tag ~submitted:true record in
      not (changes_task_tag block)
      || (block_of_database database block
          |> option_satisfies (promised_task_tag_satisfied database changes_task_tag ~present:false))
    | _ -> true)
  else (
    match record.mutation with
    | Types.Insert_blocks { parent; tree; asset; initial_task_status; _ } ->
      authoritative_tree_satisfies database ~later ~parent tree
      && (status_superseded tree.uuid
          || promised_insert_status_satisfied database
               (record_changes_task_tag ~submitted:true record)
               ~read:(block_of_database database) ~selected_status:initial_task_status tree.uuid)
      && authoritative_import_matches
           database
           ~parent
           tree
           asset
           ~reference_superseded:
             (List.exists
                (fun (later : outbox_record) ->
                   match later.mutation with
                   | Types.Set_asset_reference { block; _ } ->
                     Graph.Uuid.equal block parent
                   | Insert_blocks { parent = holder; asset = Some metadata; _ } ->
                     Graph.Uuid.equal holder parent
                     && Option.is_some metadata.replace_reference
                   | _ -> false)
                later)
    | _ -> authoritative_satisfies_record database ~status_superseded record)
;;

let outbox_transition_member ~include_dependencies (record : outbox_record) =
  { Transition.id = record.mutation_id
  ; sequence = record.sequence
  ; transport = record.transport_state
  ; operation = operation_of_mutation record.mutation
  ; plaintext_bytes = String.length record.normalized_transaction
  ; has_protected_wire = Option.is_some record.protected_transaction
  ; baseline = record.submission_t_before
  ; ordinal = record.submission_ordinal
  ; count = record.submission_count
  ; observed_origin = record.observed_origin_cursor
  ; requires = (if include_dependencies then mutation_required_uuids record else [])
  ; introduces = (if include_dependencies then mutation_introduced_uuids record else [])
  }
;;

let outbox_terminal_observation database id =
  read_terminal_batch database id
  |> Result.map
       (Option.map (fun { terminal_outcome; _ } ->
          match terminal_outcome with
          | Terminal_stale { through; executed_through } ->
            Transition.Terminal_stale { through; executed_through }
          | Terminal_accepted barrier -> Transition.Terminal_accepted barrier
          | Terminal_proven_unexecuted _ -> Transition.Terminal_proven_unexecuted))
;;

let outbox_transition_evidence database (transition : Types.outbox_transition) =
  match transition with
  | Submit_group ids ->
    let records = submission_records database ids in
    ( records
    , Transition.Submission
        (List.map (outbox_transition_member ~include_dependencies:false) records) )
  | Retry_group id | Accept_group { batch_id = id; _ } | Reject_group { batch_id = id; _ }
    ->
    let records = batch_records database id in
    let include_dependencies, terminal =
      match transition with
      | Retry_group _ -> false, Ok None
      | Reject_group { resolution = Definitive _; _ } ->
        true, outbox_terminal_observation database id
      | Accept_group _ | Reject_group { resolution = Stale _; _ } ->
        false, outbox_terminal_observation database id
      | Submit_group _ -> assert false
    in
    ( records
    , Transition.Existing_batch
        { id
        ; members = List.map (outbox_transition_member ~include_dependencies) records
        ; terminal
        } )
;;

let begin_outbox_transition database ~expected transition =
  Eio.Mutex.use_rw ~protect:true database.lock (fun () ->
    let state =
      Transition.Machine.initial
        { checkpoint = database.checkpoint
        ; checkpoint_checksum = database.checkpoint_metadata.checksum
        ; maximum_wire_bytes = database.dependencies.limits.wire_batch_max_bytes
        ; revision = database.sync_revision
        }
      |> Result.get_ok
    in
    let admission =
      Transition.Machine.step state
        (Begin
           { request = transition
           ; database_closed = database.closed
           ; token_matches =
               Types.sync_token_equal expected (sync_token database.sync_revision)
           })
    in
    match admission.effects with
    | [ Deny error ] -> Error error
    | [ Capture_evidence ] ->
      let records, target = outbox_transition_evidence database transition in
      let captured = Transition.Machine.step admission.next (Captured target) in
      let planned =
        match captured.effects with
        | [ Check_dependencies ] ->
          let conflict = first_submission_dependency_conflict database records in
          Transition.Machine.step captured.next (Dependencies_observed conflict)
        | _ -> captured
      in
      let make plan protection_request =
        Ok
          ( { transition_owner = database
            ; transition_revision = database.sync_revision
            ; transition
            ; plan
            ; protection_request
            ; transition_state = planned.next
            }
          , protection_request )
      in
      (match planned.effects with
      | [ Deny error ] -> Error error
      | [ Apply (Submit _) ] ->
        let items =
          records
          |> List.concat_map (fun (record : outbox_record) ->
            record_operations record
            |> Sync_tx_codec.protected_plaintexts
            |> Result.get_ok
            |> List.map (fun value -> record.mutation_id, value))
          |> List.mapi (fun index (mutation_id, value) ->
            crypto_item_id database.sync_revision index mutation_id, value)
        in
        let request =
          { protection_owner = database
          ; protection_revision = database.sync_revision
          ; protection_items = items
          ; protection_consumed = false
          }
        in
        make (Submit_plan records) (Some request)
      | [ Apply (Retry id) ] -> make (Retry_plan (id, records)) None
      | [ Apply (Accept (id, barrier, position)) ] ->
        make (Accept_plan (id, barrier, position)) None
      | [ Apply (Reject_stale { batch_id; through; covered }) ] ->
        make (Reject_stale_plan { batch_id; through; covered }) None
      | [ Apply (Reject_definitive { batch_id; accepted; blocked; resend }) ] ->
        make
          (Reject_definitive_plan
             { batch_id
             ; accepted = records_for_ids records accepted
             ; blocked = records_for_ids records blocked
             ; resend = records_for_ids records resend
             })
          None
      | [ Apply Duplicate ] -> make Duplicate_plan None
      | _ -> assert false)
    | _ -> assert false)
;;

let protection_plaintexts request = request.protection_items

let validate_protected_values ~request ~encrypted =
  if request.protection_consumed
  then Error Types.Crypto_result_stale
  else if request.protection_owner.sync_revision <> request.protection_revision
  then Error Types.Crypto_result_stale
  else
    Crypto_bridge.validate_results
      ~maximum_value_bytes:
        request.protection_owner.dependencies.limits.wire_batch_max_bytes
      ~expected:request.protection_items
      ~actual:encrypted
;;

let unprotection_ciphertexts request = request.unprotection_items

let validate_decrypted_values ~request ~plaintexts =
  if request.unprotection_consumed
  then Error Types.Crypto_result_stale
  else if
    match request.unprotection_owner with
    | Authoritative_unprotection (owner, revision) -> owner.sync_revision <> revision
    | Snapshot_unprotection (owner, generation) ->
      not (Snapshot_activation.accepts_receipt owner.snapshot_activation generation)
  then Error Types.Crypto_result_stale
  else
    Crypto_bridge.validate_results
      ~maximum_value_bytes:request.unprotection_limit_bytes
      ~expected:request.unprotection_items
      ~actual:plaintexts
;;

let make_batch preparation encrypted =
  let rec take_prefix count reversed values =
    if count = 0
    then List.rev reversed, values
    else (
      match values with
      | [] -> invalid_arg "encrypted value count is shorter than normalized transaction"
      | value :: rest -> take_prefix (count - 1) (value :: reversed) rest)
  in
  let records, id =
    match preparation.plan with
    | Submit_plan records -> records, batch_id (List.hd records)
    | Retry_plan (id, records) -> records, id
    | Reject_definitive_plan { resend; _ } -> resend, batch_id (List.hd resend)
    | Accept_plan _ | Reject_stale_plan _ | Duplicate_plan ->
      invalid_arg "transition has no submission batch"
  in
  let protected_transactions =
    match encrypted with
    | Some values ->
      let rec encode reversed remaining = function
        | [] ->
          if remaining = []
          then List.rev reversed
          else invalid_arg "encrypted value count exceeds normalized transaction"
        | (record : outbox_record) :: rest ->
          let operations = record_operations record in
          let expected =
            operations
            |> Sync_tx_codec.protected_plaintexts
            |> Result.get_ok
            |> List.length
          in
          let encrypted, remaining = take_prefix expected [] remaining in
          let protected_transaction =
            Sync_tx_codec.encode_protected
              ~db:(authoritative_database preparation.transition_owner)
              operations
              ~encrypted_values:(List.map snd encrypted)
            |> Result.get_ok
          in
          encode (protected_transaction :: reversed) remaining rest
      in
      encode [] values records
    | None ->
      List.map
        (fun (record : outbox_record) -> Option.get record.protected_transaction)
        records
  in
  let wires =
    List.map2
      (fun (record : outbox_record) protected_transaction ->
         Types.submission_wire
           ~maximum_bytes:
             preparation.transition_owner.dependencies.limits.wire_batch_max_bytes
           ~mutation_id:record.mutation_id
           ~operation:(operation_of_mutation record.mutation)
           ~protected_transaction
         |> Result.get_ok)
      records
      protected_transactions
  in
  Types.submission_batch
    ~maximum_wires:preparation.transition_owner.dependencies.limits.outbox_max_records
    ~maximum_bytes:preparation.transition_owner.dependencies.limits.wire_batch_max_bytes
    ~batch_id:id
    ~t_before:
      (match preparation.plan with
       | Retry_plan (_, record :: _) -> Option.get record.submission_t_before
       | Retry_plan (_, []) -> invalid_arg "retry batch is empty"
       | Submit_plan _ | Reject_definitive_plan _ | Reject_stale_plan _
       | Accept_plan _ | Duplicate_plan ->
         preparation.transition_owner.checkpoint)
    ~wires
  |> Result.get_ok
;;

let outbox_fits_submission preparation records batch =
  let database = preparation.transition_owner in
  let id = Types.submission_batch_id batch in
  let t_before = Types.submission_batch_t_before batch in
  let count = List.length records in
  let protected_transactions =
    Types.submission_batch_wires batch
    |> List.map Types.submission_wire_protected_transaction
  in
  let capture_dependency_shadows =
    match preparation.plan with
    | Submit_plan _ -> true
    | Retry_plan _ | Accept_plan _ | Reject_definitive_plan _ | Reject_stale_plan _
    | Duplicate_plan -> false
  in
  let replacements =
    List.combine records protected_transactions
    |> List.mapi (fun index ((record : outbox_record), protected_transaction) ->
      ( record
      , { record with
          transport_state = Types.Submitted id
        ; dependency_shadows =
            (if capture_dependency_shadows
             then dependency_shadows_for database record
             else record.dependency_shadows)
        ; protected_transaction = Some protected_transaction
        ; attempt_count = record.attempt_count + 1
        ; acceptance_barrier = None
        ; submission_t_before = Some t_before
        ; submission_ordinal = Some index
        ; submission_count = Some count
        ; observed_origin_cursor = None
        } ))
  in
  let candidate =
    List.map
      (fun record ->
         replacements
         |> List.find_opt (fun (source, _) -> source == record)
         |> Option.fold ~none:record ~some:snd)
      database.outbox
  in
  outbox_records_fit
    database
    ~sync_revision:(preparation.transition_revision + 1)
    candidate
;;

let outbox_submission_batch preparation ~encrypted =
  let interval =
    match preparation.plan with
    | Submit_plan records ->
      advance_cursor preparation.transition_owner.checkpoint (List.length records)
      |> Result.map (fun _ -> ())
    | Retry_plan (_, (record :: _ as records)) ->
      advance_cursor (Option.get record.submission_t_before) (List.length records)
      |> Result.map (fun _ -> ())
    | Reject_definitive_plan { resend; _ } ->
      advance_cursor preparation.transition_owner.checkpoint (List.length resend)
      |> Result.map (fun _ -> ())
    | Retry_plan (_, []) | Accept_plan _ | Reject_stale_plan _ | Duplicate_plan ->
      Ok ()
  in
  match interval with
  | Error message -> Error (Types.Outbox_transition_invalid message)
  | Ok () ->
    (match preparation.plan, preparation.protection_request, encrypted with
     | Submit_plan _, Some request, Some (actual_request, encrypted)
       when actual_request == request ->
       (match validate_protected_values ~request ~encrypted with
        | Error error -> Error (Types.Outbox_crypto_error error)
        | Ok () ->
          let batch = make_batch preparation (Some encrypted) in
          let records =
            match preparation.plan with
            | Submit_plan records -> records
            | _ -> assert false
          in
          if not (outbox_fits_submission preparation records batch)
          then Error Types.Outbox_limit_exceeded
          else Ok (Some batch))
     | Submit_plan _, Some _, None -> Error Types.Outbox_crypto_required
     | Submit_plan _, Some _, Some _ -> Error Types.Outbox_crypto_unexpected
     | Retry_plan _, None, None ->
       let batch = make_batch preparation None in
       let records =
         match preparation.plan with
         | Retry_plan (_, records) -> records
         | _ -> assert false
       in
       if not (outbox_fits_submission preparation records batch)
       then Error Types.Outbox_limit_exceeded
       else Ok (Some batch)
     | Reject_definitive_plan { resend; _ }, None, None ->
       Ok
         (match resend with
          | [] -> None
          | _ -> Some (make_batch preparation None))
     | (Accept_plan _ | Reject_stale_plan _ | Duplicate_plan), None, None -> Ok None
     | (Retry_plan _ | Accept_plan _ | Reject_definitive_plan _ | Reject_stale_plan _
       | Duplicate_plan), _, Some _ ->
       Error Types.Outbox_crypto_unexpected
     | _ ->
       Error (Types.Outbox_transition_invalid "preparation crypto state is inconsistent"))
;;

let update_submitted database ~capture_dependency_shadows records batch =
  let id = Types.submission_batch_id batch in
  let t_before = Types.submission_batch_t_before batch in
  let count = List.length records in
  let protected_transactions =
    Types.submission_batch_wires batch
    |> List.map Types.submission_wire_protected_transaction
  in
  List.iteri
    (fun index (record : outbox_record) ->
       if capture_dependency_shadows
       then record.dependency_shadows <- dependency_shadows_for database record;
       record.transport_state <- Types.Submitted id;
       record.acceptance_barrier <- None;
       record.attempt_count <- record.attempt_count + 1;
       record.submission_t_before <- Some t_before;
       record.submission_ordinal <- Some index;
       record.submission_count <- Some count;
       record.observed_origin_cursor <- None;
       record.protected_transaction <- Some (List.nth protected_transactions index))
    records
;;

let authoritative_crypto_item_id database revision index =
  token
    Types.Crypto_item_id.of_string
    (Printf.sprintf
       "crypto-item:v1:authoritative:%d:%d:%s"
       revision
       index
       (Graph.Uuid.to_string database.graph_uuid))
;;

module Authoritative_diagnostic = Logseq_db_types.Authoritative_diagnostic

let authoritative_decode_context ~stage ~transaction source =
  let detail =
    match Authoritative_diagnostic.decode source with
    | Some detail -> detail
    | None -> Authoritative_diagnostic.create ~stage ~reason:Unknown ()
  in
  Authoritative_diagnostic.with_context ~stage ~transaction detail
  |> Authoritative_diagnostic.encode
;;

let begin_authoritative database ~expected batch =
  Eio.Mutex.use_rw ~protect:true database.lock (fun () ->
    if database.closed
    then Error Types.Authoritative_database_closed
    else if not (Types.sync_token_equal expected (sync_token database.sync_revision))
    then Error Types.Authoritative_sync_token_conflict
    else (
      let transactions = Types.authoritative_batch_transactions batch in
      let cursors = List.map Types.authoritative_transaction_cursor transactions in
      let rec continuous previous = function
        | [] -> true
        | cursor :: rest ->
          (match advance_cursor previous 1 with
           | Error _ -> false
           | Ok expected ->
             Types.Server_cursor.equal cursor expected && continuous cursor rest)
      in
      if not (continuous database.checkpoint cursors)
      then Error Types.Authoritative_cursor_discontinuous
      else (
        let wires =
          List.map
            (fun transaction ->
               Types.authoritative_transaction_payload transaction
               |> Types.encoded_transaction_to_string)
            transactions
        in
        let rec collect index acc = function
          | [] -> Ok (List.rev acc |> List.concat)
          | wire :: rest ->
            Result.bind
              (Sync_tx_codec.protected_values ~allow_empty:true wire
               |> Result.map_error
                    (authoritative_decode_context ~stage:Prepare ~transaction:index))
              (fun values -> collect (index + 1) (values :: acc) rest)
        in
        match collect 1 [] wires with
        | Error message -> Error (Types.Authoritative_decode_failed message)
        | Ok protected ->
          let request =
            match protected with
            | [] -> None
            | values ->
              Some
                { unprotection_owner =
                    Authoritative_unprotection (database, database.sync_revision)
                ; unprotection_limit_bytes = Logseq_db_types.Limits.maximum_sync_websocket_downlink_bytes
                ; unprotection_items =
                    List.mapi
                      (fun index value ->
                         ( authoritative_crypto_item_id
                             database
                             database.sync_revision
                             index
                         , value ))
                      values
                ; unprotection_consumed = false
                }
          in
          Ok
            ( { authoritative_owner = database
              ; authoritative_revision = database.sync_revision
              ; authoritative_batch = batch
              ; authoritative_wires = wires
              ; authoritative_unprotection = request
              ; authoritative_state = Authoritative_awaiting
              }
            , request ))))
;;

let split_prefix count values =
  let rec loop remaining prefix values =
    if remaining = 0
    then Ok (List.rev prefix, values)
    else (
      match values with
      | [] -> Error "decrypted value count does not match protected values"
      | value :: rest -> loop (remaining - 1) (value :: prefix) rest)
  in
  loop count [] values
;;

let synchronized_record_operations (record : outbox_record) =
  record_operations record
  |> Sync_tx_codec.synchronized_operations
;;

let authoritative_exception_kind = function
  | Invalid_argument _ -> "invalid-argument"
  | Failure _ -> "failure"
  | Not_found -> "not-found"
  | _ -> "other"
;;

let simulation_failure_context exn =
  let cause = match exn with
    | Invalid_argument message ->
      let prefixes =
        [ "Nothing found for entity id [", "lookup-ref-missing"
        ; "Lookup ref attribute should be marked as :db/unique:", "lookup-ref-not-unique"
        ; ":db.fn/cas failed on datom [", "cas-mismatch"
        ; "tuple attribute value arity mismatch:", "tuple-arity"
        ; "string attribute requires string value:", "value-type-mismatch"
        ; "keyword attribute requires keyword value:", "value-type-mismatch"
        ; "number attribute requires numeric value:", "value-type-mismatch"
        ; "uuid attribute requires uuid value:", "value-type-mismatch"
        ; "instant attribute requires instant value:", "value-type-mismatch"
        ; "tuple attribute element type mismatch:", "value-type-mismatch"
        ; "tuple attribute requires tuple value:", "value-type-mismatch"
        ] in
      (match message with
       | "unique constraint" -> "unique-constraint"
       | "Cannot store nil as a value" -> "nil-value"
       | "cannot modify tuple attributes directly" -> "tuple-write"
       | _ -> Option.value ~default:"unknown"
           (List.find_map (fun (prefix,cause) ->
             if String.starts_with ~prefix message then Some cause else None) prefixes))
    | _ -> "unknown" in
  [ "exception", authoritative_exception_kind exn; "simulationCause", cause ]
;;

let expected_record_operations database (record : outbox_record) =
  match record.mutation, record.protected_transaction with
  | (Append_journal _ | Clear_task_status _), Some submitted ->
    let decode_error source =
      Option.iter
        (fun detail ->
           report_warning
             ("journal-integrity: frozen submission decode: "
              ^ Authoritative_diagnostic.encode detail ^ "\n"))
        (Authoritative_diagnostic.decode source);
      [ "simulationCause", "unknown" ]
    in
    Result.bind
      (Sync_tx_codec.protected_values record.normalized_transaction
       |> Result.map_error decode_error)
      (fun decrypted_values ->
         Sync_tx_codec.decode ~db:database ~decrypted_values submitted
         |> Result.map_error decode_error)
  | Delete_blocks _, _ ->
    let reaction_entities =
      (Option.get record.delete_artifacts).frontier
      |> List.filter_map (entity_of_uuid database)
      |> List.concat_map (fun target ->
        Datascript.datoms database Datascript.Avet ~a:reaction_target ~v:(Datascript.Ref target) ()
        |> Seq.map (fun (datom : Datascript.datom) -> datom.e)
        |> List.of_seq)
      |> List.sort_uniq Int.compare
    in
    (* The server expands the submitted delete to remove reactions on its targets. *)
    Ok (synchronized_record_operations record
        @ List.map (fun entity -> Datascript.RetractEntity (Entity_id entity)) reaction_entities)
  | _ -> Ok (synchronized_record_operations record)
;;

let expected_record_transaction_report database record =
  try
    Result.map
      (fun operations ->
         Datascript.transact
           ~tx_meta:[ "skip-store?", Datascript.Bool true ]
           database
           operations)
      (expected_record_operations database record)
  with
  | exn -> Error (simulation_failure_context exn)
;;

(* Authoritative wires are normalized transaction data. Their order need not
   preserve the submission's tempid allocation order, so local numeric entity
   IDs are implementation details; compare stable UUID/ident identity instead. *)
let logical_entity_ref root_before root_after entity =
  let stable root =
    match uuid_of_entity root entity with
    | Some uuid ->
      Some
        (Datascript.Lookup_ref
           ("block/uuid", Datascript.Uuid (Graph.Uuid.to_string uuid)))
    | None ->
      (match one root entity "db/ident" with
       | Some (Datascript.Keyword ident) ->
         Some (Datascript.Lookup_ref ("db/ident", Datascript.Keyword ident))
       | Some (Datascript.String ident) ->
         Some (Datascript.Lookup_ref ("db/ident", Datascript.Keyword ident))
       | Some _ | None -> None)
  in
  match stable root_before with
  | Some reference -> reference
  | None ->
    (match stable root_after with
     | Some reference -> reference
     | None -> Datascript.Entity_id entity)
;;

let rec logical_transaction_value root_before root_after value =
  match value with
  | Datascript.Ref entity ->
    Datascript.Ref_to (logical_entity_ref root_before root_after entity)
  | List values -> List (List.map (logical_transaction_value root_before root_after) values)
  | Vector values -> Vector (List.map (logical_transaction_value root_before root_after) values)
  | Map entries ->
    Map
      (List.map
         (fun (key, value) ->
            ( logical_transaction_value root_before root_after key
            , logical_transaction_value root_before root_after value ))
         entries)
  | Set values -> Set (List.map (logical_transaction_value root_before root_after) values)
  | Tuple values ->
    Tuple (List.map (Option.map (logical_transaction_value root_before root_after)) values)
  | Nil | Int64 _ | Float _ | String _ | Symbol _ | Bool _ | Keyword _ | Uuid _
  | Instant _ | Regex _ | TxRef | Ref_to _ -> value
;;

let logical_transaction_datum root_before root_after (datom : Datascript.datom) =
  ( logical_entity_ref root_before root_after datom.e
  , datom.a
  , logical_transaction_value root_before root_after datom.v
  , datom.added )
;;

let equal_transaction_data
      ~root_before ~expected_after ~actual_after expected_data actual_data =
  let normalize root_after datoms =
    List.sort compare (List.map (logical_transaction_datum root_before root_after) datoms)
  in
  normalize expected_after expected_data = normalize actual_after actual_data

let delete_origin_datoms ~root_before ~root_after datoms =
  (* db-sync can collapse a retract followed by a re-add of a surviving ref. *)
  let refs = Hashtbl.create 16 in
  let other_datoms =
    List.fold_left
      (fun other (datom : Datascript.datom) ->
         if datom.a = "block/refs"
         then (
           Hashtbl.replace refs (datom.e, datom.v) datom;
           other)
         else datom :: other)
      []
      datoms
  in
  let present root (datom : Datascript.datom) =
    Option.is_some (Datascript.find_datom root Datascript.Eavt ~e:datom.e ~a:datom.a ~v:datom.v ())
  in
  Hashtbl.fold
    (fun _ datom result ->
       if present root_before datom = present root_after datom then result else datom :: result)
    refs
    other_datoms
;;

let transaction_matches_record_at_cursor record cursor ~root_before ~root_after transaction_data =
  match expected_origin_cursor record with
  | Error _ -> false
  | Ok expected_cursor ->
    if not (Types.Server_cursor.equal cursor expected_cursor)
    then false
    else (
      match record.transport_state, record.mutation with
      | Types.Accepted_pending_authoritative _, Delete_blocks { root; _ } ->
        not (delete_requirement_satisfied root_before ~root record)
        && delete_requirement_satisfied root_after ~root record
      | _ ->
        (match expected_record_transaction_report root_before record with
         | Error _ -> false
         | Ok expected ->
           equal_transaction_data
             ~root_before
             ~expected_after:expected.db_after
             ~actual_after:root_after
             expected.tx_data
             transaction_data
           ||
           (match record.mutation with
            | Delete_blocks _ ->
              equal_transaction_data
                ~root_before
                ~expected_after:expected.db_after
                ~actual_after:root_after
                (delete_origin_datoms ~root_before ~root_after:expected.db_after expected.tx_data)
                (delete_origin_datoms ~root_before ~root_after transaction_data)
            | _ -> false)))
;;

let integrity_record_context (record : outbox_record) =
  let mutation =
    match record.mutation with
    | Types.Save_block _ -> "save-block"
    | Append_journal _ -> "append-journal"
    | Insert_blocks _ -> "insert-blocks"
    | Create_journal_page _ -> "create-journal-page"
    | Delete_blocks _ -> "delete-blocks"
    | Set_task_status _ -> "set-task-status"
    | Clear_task_status _ -> "clear-task-status"
    | Publish_asset _ -> "publish-asset"
    | Set_asset_reference _ -> "set-asset-reference"
  in
  let state =
    match record.transport_state with
    | Types.Queued -> "queued"
    | Submitted _ -> "submitted"
    | Accepted_pending_authoritative _ -> "accepted"
    | Stale_rejected_pending_authoritative _ -> "stale-rejected"
    | Blocked -> "blocked"
  in
  [ "mutation", mutation; "outboxState", state ]
  @ Option.to_list
      (Option.map
         (fun c -> "tBefore", Int64.to_string (Types.Server_cursor.to_int64 c))
         record.submission_t_before)
  @ Option.to_list
      (Option.map (fun n -> "ordinal", string_of_int n) record.submission_ordinal)
  @ Option.to_list
      (Option.map (fun n -> "count", string_of_int n) record.submission_count)
;;

let integrity_source ?(context = []) ?record ~reason () =
  let context = context @ Option.fold ~none:[] ~some:integrity_record_context record in
  Authoritative_diagnostic.integrity ~reason ~context ()
  |> Authoritative_diagnostic.encode
;;

let integrity_batch_source owner batch source =
  Authoritative_diagnostic.integrity_of_source source
  |> Authoritative_diagnostic.with_integrity_context
       [ "checkpoint", Int64.to_string (Types.Server_cursor.to_int64 owner.checkpoint)
       ; ( "through"
         , Int64.to_string
             (Types.Server_cursor.to_int64 (Types.authoritative_batch_through batch)) )
       ]
  |> Authoritative_diagnostic.encode
;;

let validate_active_transaction_origin owner cursor ~root_before ~root_after transaction_data =
  let matches =
    List.filter
      (fun record ->
         transaction_matches_record_at_cursor record cursor ~root_before ~root_after transaction_data)
      owner.outbox
  in
  match matches with
  | [] -> Ok None
  | [ record ] -> Ok (Some (record.mutation_id, cursor))
  | _ ->
    Error
      (integrity_source
         ~reason:"multiple-local-matches"
         ~context:
           [ "matchingSubmissions", string_of_int (List.length matches)
           ; "expectedCursor", Int64.to_string (Types.Server_cursor.to_int64 cursor)
           ]
         ())
;;

let integrity_evidence_attributes =
  [ "block/uuid"; "block/title"; "block/name"; "block/journal-day"
  ; "block/created-at"; "block/updated-at"; "block/tags"; "block/parent"
  ; "block/page"; "block/order"; "block/refs"; "block/tx-id"
  ]
;;

let integrity_evidence_value_type = function
  | Datascript.Nil -> "nil"
  | Int64 _ -> "integer"
  | Float _ -> "float"
  | String _ -> "string"
  | Symbol _ -> "symbol"
  | Bool _ -> "boolean"
  | Keyword _ -> "keyword"
  | Uuid _ -> "uuid"
  | Instant _ -> "instant"
  | Regex _ -> "regex"
  | Ref _ | Ref_to _ -> "reference"
  | List _ -> "list"
  | Vector _ -> "vector"
  | Map _ -> "map"
  | Set _ -> "set"
  | Tuple _ -> "tuple"
  | TxRef -> "transaction-reference"
;;

let report_integrity_evidence owner batch record cursor root_before expected actual operations =
  try
    let target, day =
      match record.mutation with
      | Types.Create_journal_page { page; journal_day; _ } -> page, Some journal_day
      | Append_journal {root;journal_day;_}->root.uuid,Some journal_day
      | Insert_blocks { tree; _ } -> tree.uuid, None
      | Delete_blocks { root; _ } -> root, None
      | Save_block { block; _ } | Set_task_status { block; _ }
      | Clear_task_status { block; _ } | Publish_asset { block; _ }
      | Set_asset_reference { block; _ } -> block, None
    in
    let entity = entity_of_uuid root_before target in
    let before_fields =
      List.map
        (fun attribute ->
           let sample =
             match entity with
             | None -> []
             | Some entity ->
               Datascript.datoms root_before Datascript.Eavt ~e:entity ~a:attribute ()
               |> Seq.take 4 |> List.of_seq
           in
           let values = List.map (fun (d : Datascript.datom) -> d.v) sample in
           let types = List.map integrity_evidence_value_type values |> List.sort_uniq compare in
           `Assoc
             [ "attribute", `String attribute
             ; "datoms", `Int (min 3 (List.length sample))
             ; "distinct", `Int (min 3 (List.length (List.sort_uniq compare values)))
             ; "types", `List (List.map (fun s -> `String s) types)
             ; "truncated", `Bool (List.length sample > 3)
             ])
        integrity_evidence_attributes
    in
    let delta = Hashtbl.create 16 in
    List.iter
      (fun (datom : Datascript.datom) ->
         let attribute =
           if List.mem datom.a integrity_evidence_attributes then datom.a else "other"
         in
         let added, retracted = Option.value ~default:(0, 0) (Hashtbl.find_opt delta attribute) in
         Hashtbl.replace delta attribute
           (added + (if datom.added then 1 else 0), retracted + (if datom.added then 0 else 1)))
      actual;
    let pairs = Hashtbl.create 4 in
    List.iter
      (fun operation ->
         let item =
           match operation with
           | Datascript.Add (entity, attribute, value) -> Some (entity, attribute, value, true)
           | Retract (entity, attribute, Some value) -> Some (entity, attribute, value, false)
           | _ -> None
         in
         match item with
         | Some (entity, ("block/title" | "block/name" as attribute), value, added) ->
           let key = entity, attribute, value in
           let a, r = Option.value ~default:(false, false) (Hashtbl.find_opt pairs key) in
           Hashtbl.replace pairs key (a || added, r || not added)
         | _ -> ())
      operations;
    let pair_count attribute =
      Hashtbl.fold
        (fun (_, a, _) (added, retracted) count ->
           if String.equal a attribute && added && retracted then count + 1 else count)
        pairs 0
    in
    let str s = `String s in
    let evidence =
      `Assoc
        ([ "reason", str "payload-mismatch"
         ; "mutationId", str (Graph.Uuid.to_string record.mutation_id)
         ; "target", str (Graph.Uuid.to_string target)
         ; "graph", str (Graph.Uuid.to_string owner.graph_uuid)
         ; "generation", str (Types.Generation.to_string owner.generation)
         ; "projection", str (Types.Projection_revision.to_string (projection_revision owner.projection))
         ; "checkpoint", str (Int64.to_string (Types.Server_cursor.to_int64 owner.checkpoint))
         ; "through", str (Int64.to_string (Types.Server_cursor.to_int64 (Types.authoritative_batch_through batch)))
         ; "expectedCursor", str (Int64.to_string (Types.Server_cursor.to_int64 cursor))
         ; "expectedDatoms", `Int (List.length expected)
         ; "actualDatoms", `Int (List.length actual)
         ; "beforeFields", `List before_fields
         ; "actualDelta", `List
             (Hashtbl.to_seq delta |> List.of_seq |> List.sort compare
              |> List.map (fun (attribute, (added, retracted)) ->
                `Assoc [ "attribute", str attribute; "added", `Int added; "retracted", `Int retracted ]))
         ; "protectedPairs", `Assoc
             [ "block/title", `Int (pair_count "block/title")
             ; "block/name", `Int (pair_count "block/name") ]
         ]
         @ List.map (fun (k, v) -> k, str v) (integrity_record_context record)
         @ Option.fold ~none:[] ~some:(fun day -> [ "day", `Int day ]) day)
    in
    let encoded = Yojson.Safe.to_string evidence in
    if String.length encoded <= 8192
    then report_warning ("journal-integrity: " ^ encoded ^ "\n")
  with _ -> report_warning "journal-integrity: {\"reason\":\"evidence-unavailable\"}\n"
;;

let validate_active_transaction_origins owner batch transaction_data roots_after decoded_transactions =
  let cursors =
    Types.authoritative_batch_transactions batch
    |> List.map Types.authoritative_transaction_cursor
  in
  if
    List.length cursors <> List.length transaction_data
    || List.length transaction_data <> List.length roots_after
  then
    Error
      (integrity_source
         ~reason:"origin-context-length"
         ~context:
           [ "cursorCount", string_of_int (List.length cursors)
           ; "transactionCount", string_of_int (List.length transaction_data)
           ; "rootCount", string_of_int (List.length roots_after)
           ]
         ())
  else (
    let rec contexts previous cursors transaction_data roots_after reversed =
      match cursors, transaction_data, roots_after with
      | cursor :: cursor_rest, data :: data_rest, root_after :: root_rest ->
        contexts
          root_after
          cursor_rest
          data_rest
          root_rest
          ((cursor, data, previous, root_after) :: reversed)
      | [], [], [] -> List.rev reversed
      | _ -> invalid_arg "authoritative transaction origin context mismatch"
    in
    let contexts =
      contexts (authoritative_database owner) cursors transaction_data roots_after []
    in
    let validated =
      List.fold_left
        (fun result (cursor, data, root_before, root_after) ->
           Result.bind result (fun reversed ->
             Result.map
               (fun evidence ->
                  Option.fold
                    ~none:reversed
                    ~some:(fun value -> value :: reversed)
                    evidence)
               (validate_active_transaction_origin owner cursor ~root_before ~root_after data)))
        (Ok [])
        contexts
    in
    Result.bind validated (fun reversed ->
      let validated = List.rev reversed in
      let previous_checkpoint = owner.checkpoint in
      let through = Types.authoritative_batch_through batch in
      let validate_accepted result (record : outbox_record) =
        Result.bind result (fun () ->
          match record.transport_state with
          | Types.Accepted_pending_authoritative _ ->
            Result.bind
              (expected_origin_cursor record
               |> Result.map_error (fun source ->
                 Authoritative_diagnostic.integrity_of_source source
                 |> Authoritative_diagnostic.with_integrity_context
                      (integrity_record_context record)
                 |> Authoritative_diagnostic.encode))
              (fun expected ->
                 if Types.Server_cursor.compare expected previous_checkpoint <= 0
                 then (
                   match record.observed_origin_cursor with
                   | Some cursor when Types.Server_cursor.equal cursor expected -> Ok ()
                   | None | Some _ ->
                     Error
                       (integrity_source
                          ~reason:"missing-durable-origin"
                          ~record
                          ~context:
                            [ ( "expectedCursor"
                              , Int64.to_string (Types.Server_cursor.to_int64 expected) )
                            ]
                          ()))
                 else if Types.Server_cursor.compare expected through <= 0
                 then
                   if
                     List.exists
                       (fun (origin, cursor) ->
                          Graph.Uuid.equal origin record.mutation_id
                          && Types.Server_cursor.equal cursor expected)
                       validated
                   then Ok ()
                   else (
                     let context =
                       List.find_opt
                         (fun (cursor, _, _, _) -> Types.Server_cursor.equal cursor expected)
                         contexts
                     in
                     let reason, counts =
                       match context with
                       | None -> "expected-cursor-missing", []
                       | Some (_, actual, root_before, _) ->
                         (match expected_record_transaction_report root_before record with
                          | Error cause ->
                            ( "expected-simulation-failed"
                            , ("actualDatoms", string_of_int (List.length actual)) :: cause )
                          | Ok report ->
                            let expected_data = report.tx_data in
                            let rec operations_at_cursor cursors transactions =
                              match cursors, transactions with
                              | cursor :: rest, operations :: more ->
                                if Types.Server_cursor.equal cursor expected
                                then operations
                                else operations_at_cursor rest more
                              | _ -> []
                            in
                            report_integrity_evidence owner batch record expected
                              root_before expected_data actual
                              (operations_at_cursor cursors decoded_transactions);
                            ( "payload-mismatch"
                            , [ "expectedDatoms", string_of_int (List.length expected_data)
                              ; "actualDatoms", string_of_int (List.length actual)
                              ] ))
                     in
                     Error
                       (integrity_source
                          ~reason
                          ~record
                          ~context:
                            (( "expectedCursor"
                             , Int64.to_string (Types.Server_cursor.to_int64 expected) )
                             :: counts)
                          ()))
                 else Ok ())
          | Queued | Submitted _ | Stale_rejected_pending_authoritative _ | Blocked ->
            Ok ())
      in
      Result.map
        (fun () -> validated)
        (List.fold_left validate_accepted (Ok ()) owner.outbox)))
;;

let entity_attribute_values database entity attribute =
  Datascript.datoms database Datascript.Eavt ~e:entity ~a:attribute ()
  |> List.of_seq
  |> List.map (fun (datom : Datascript.datom) -> datom.v)
;;

let entities_for_uuids database uuids =
  List.filter_map
    (fun uuid -> Option.map (fun entity -> uuid, entity) (entity_of_uuid database uuid))
    uuids
;;

let referenced_sources database attribute targets =
  List.concat_map
    (fun (_uuid, target) ->
       Datascript.datoms
         database
         Datascript.Avet
         ~a:attribute
         ~v:(Datascript.Ref target)
         ()
       |> List.of_seq
       |> List.map (fun (datom : Datascript.datom) -> datom.e))
    targets
  |> List.sort_uniq Int.compare
;;

let descendant_members database frontier =
  referenced_sources database "block/parent" frontier
  |> List.filter_map (uuid_of_entity database)
  |> List.sort_uniq Graph.Uuid.compare
;;

let page_lifecycle database uuid =
  match entity_of_uuid database uuid with
  | None -> None
  | Some entity ->
    Some
      ( entity_attribute_values database entity "block/journal-day"
      , entity_attribute_values database entity "logseq.property/deleted-at"
      , entity_attribute_values database entity "logseq.property/built-in?"
      , entity_attribute_values database entity "logseq.property/hide?"
      , entity_attribute_values database entity "block/tags" )
;;

let source_attribute_changed before after sources attribute =
  List.exists
    (fun entity ->
       entity_attribute_values before entity attribute
       <> entity_attribute_values after entity attribute)
    sources
;;

let delete_conflict_kinds_between before after (record : outbox_record) =
  let when_true condition value = if condition then Some value else None in
  let artifacts = Option.get record.delete_artifacts in
  let frontier = artifacts.frontier in
  let delete_root =
    match record.mutation with
    | Types.Delete_blocks { root; _ } -> root
    | Save_block _
    | Insert_blocks _
    | Append_journal _
    | Create_journal_page _
    | Set_task_status _
    | Clear_task_status _
    | Publish_asset _
    | Set_asset_reference _ -> assert false
  in
  let before_frontier = entities_for_uuids before frontier in
  let after_frontier = entities_for_uuids after frontier in
  let frontier_changed =
    List.exists
      (fun uuid ->
         block_write_state (block_of_database before uuid)
         <> block_write_state (block_of_database after uuid))
      frontier
  in
  let descendant_changed =
    descendant_members before before_frontier <> descendant_members after after_frontier
  in
  let before_incoming = referenced_sources before "block/refs" before_frontier in
  let after_incoming = referenced_sources after "block/refs" after_frontier in
  let incoming_changed = before_incoming <> after_incoming in
  let incoming_sources = List.sort_uniq Int.compare (before_incoming @ after_incoming) in
  let comment_changed =
    referenced_sources before "logseq.property.comments/blocks" before_frontier
    <> referenced_sources after "logseq.property.comments/blocks" after_frontier
  in
  let property_guard_state database (guard : delete_property_guard) =
    let root_entity = entity_of_uuid database delete_root in
    let property_entity = entity_of_uuid database guard.property_uuid in
    let replacement_entity = entity_of_uuid database guard.replacement_uuid in
    let entity_values entity attribute =
      Option.fold
        ~none:[]
        ~some:(fun entity -> entity_attribute_values database entity attribute)
        entity
    in
    let holders =
      match root_entity with
      | None -> []
      | Some root_entity ->
        Datascript.datoms database Datascript.Aevt ~a:guard.property_ident ()
        |> Seq.filter_map (fun (datom : Datascript.datom) ->
          match datom.v with
          | Datascript.Ref target when target = root_entity ->
            Some
              ( uuid_of_entity database datom.e
              , entity_attribute_values database datom.e guard.property_ident )
          | _ -> None)
        |> List.of_seq
        |> List.sort compare
    in
    ( root_entity
    , entity_values root_entity "logseq.property/created-from-property"
    , entity_values root_entity "block/closed-value-property"
    , property_entity
    , entity_values property_entity "db/ident"
    , entity_values property_entity "logseq.property/default-value"
    , replacement_entity
    , entity_values replacement_entity "block/uuid"
    , holders )
  in
  let property_holder_entities database =
    record.delete_artifacts
    |> Option.to_list
    |> List.concat_map (fun artifacts -> artifacts.property_patches)
    |> List.filter_map (fun (patch : delete_property_patch) ->
      Option.map
        (fun entity -> entity, patch.property_ident)
        (entity_of_uuid database patch.holder_uuid))
  in
  let before_property_holders = property_holder_entities before in
  let after_property_holders = property_holder_entities after in
  let default_property_holder_changed =
    match artifacts.property_guard with
    | None -> false
    | Some guard -> property_guard_state before guard <> property_guard_state after guard
  in
  let rewritten_title_changed =
    source_attribute_changed before after incoming_sources "block/title"
  in
  let footprint_entities =
    (List.map snd before_frontier
     @ List.map snd after_frontier
     @ incoming_sources
     @ List.map fst before_property_holders
     @ List.map fst after_property_holders
     @
     match artifacts.property_guard with
     | None -> []
     | Some _ ->
       List.filter_map
         Fun.id
         [ entity_of_uuid before delete_root; entity_of_uuid after delete_root ])
    |> List.sort_uniq Int.compare
  in
  let timestamp_changed =
    source_attribute_changed before after footprint_entities "block/created-at"
    || source_attribute_changed before after footprint_entities "block/updated-at"
  in
  let transaction_metadata_changed =
    source_attribute_changed before after footprint_entities "block/tx-id"
  in
  let page_lifecycle_changed =
    List.exists
      (fun uuid -> page_lifecycle before uuid <> page_lifecycle after uuid)
      record.effect_footprint.page_uuids
  in
  [ when_true frontier_changed Types.Frontier_fact_changed
  ; when_true descendant_changed Types.Descendant_closure_changed
  ; when_true incoming_changed Types.Incoming_reference_changed
  ; when_true comment_changed (Types.Auxiliary_write_footprint_changed Comment_area)
  ; when_true
      default_property_holder_changed
      (Types.Auxiliary_write_footprint_changed Default_property_holder)
  ; when_true
      rewritten_title_changed
      (Types.Auxiliary_write_footprint_changed Rewritten_source_title)
  ; when_true timestamp_changed (Types.Auxiliary_write_footprint_changed Timestamp)
  ; when_true
      transaction_metadata_changed
      (Types.Auxiliary_write_footprint_changed Transaction_metadata)
  ; when_true page_lifecycle_changed Types.Page_lifecycle_changed
  ]
  |> List.filter_map Fun.id
  |> List.sort_uniq compare
;;

let validated_record_origin (record : outbox_record) origins =
  let observed =
    match
      List.find_opt (fun (id, _) -> Graph.Uuid.equal id record.mutation_id) origins
    with
    | Some (_, cursor) -> Some cursor
    | None -> record.observed_origin_cursor
  in
  match expected_origin_cursor record, observed with
  | Ok expected, Some cursor when Types.Server_cursor.equal expected cursor -> Some cursor
  | _ -> None
;;

let classify_stale_deletes owner batch transactions roots_after =
  let cursors =
    Types.authoritative_batch_transactions batch
    |> List.map Types.authoritative_transaction_cursor
  in
  let rec classify_record
            record
            batch_id
            rejection_through
            previous
            earliest
            conflicts
            boundary_root
            cursors
            transactions
            roots
    =
    match cursors, transactions, roots with
    | [], [], [] ->
      let conflicts = List.sort_uniq compare conflicts in
      (match boundary_root with
       | None -> Ok (`Pending (record.mutation_id, earliest, conflicts))
       | Some root_at_boundary ->
         (match record.mutation, earliest with
          | Types.Delete_blocks _, Some earliest ->
            Ok
              (`Remote_won
                  (record.mutation_id, batch_id, earliest, rejection_through, conflicts))
          | Delete_blocks { root; _ }, None
            when Option.is_none (block_of_database root_at_boundary root) ->
            Ok (`No_change (record.mutation_id, batch_id))
          | Delete_blocks _, None -> Ok (`Blocked (record.mutation_id, batch_id))
          | _ -> Error "stale delete state contains a non-delete mutation"))
    | cursor :: cursor_rest, _operations :: operation_rest, after :: root_rest ->
      if Types.Server_cursor.compare cursor rejection_through > 0
      then
        classify_record
          record
          batch_id
          rejection_through
          after
          earliest
          conflicts
          boundary_root
          cursor_rest
          operation_rest
          root_rest
      else (
        let current_conflicts =
          match record.mutation with
          | Types.Delete_blocks { root; _ } ->
            if Option.is_some (block_of_database after root)
            then delete_conflict_kinds_between previous after record
            else []
          | _ -> []
        in
        let is_conflict = current_conflicts <> [] in
        let earliest =
          if is_conflict && Option.is_none earliest then Some cursor else earliest
        in
        let conflicts = current_conflicts @ conflicts in
        let boundary_root =
          if Types.Server_cursor.equal cursor rejection_through
          then Some after
          else boundary_root
        in
        classify_record
          record
          batch_id
          rejection_through
          after
          earliest
          conflicts
          boundary_root
          cursor_rest
          operation_rest
          root_rest)
    | _ -> Error "authoritative transaction roots do not match their cursors"
  in
  let rec collect updates remote_won no_change blocked = function
    | [] ->
      Ok (List.rev updates, List.rev remote_won, List.rev no_change, List.rev blocked)
    | (record : outbox_record) :: rest ->
      (match record.transport_state with
       | Types.Stale_rejected_pending_authoritative { batch_id; through }
         when match record.mutation with
              | Delete_blocks _ -> true
              | _ -> false ->
         Result.bind
           (classify_record
              record
              batch_id
              through
              (authoritative_database owner)
              record.stale_earliest_conflict_cursor
              record.stale_conflicts
              None
              cursors
              transactions
              roots_after)
           (function
             | `Pending update ->
               collect (update :: updates) remote_won no_change blocked rest
             | `Remote_won outcome ->
               collect updates (outcome :: remote_won) no_change blocked rest
             | `No_change outcome ->
               collect updates remote_won (outcome :: no_change) blocked rest
             | `Blocked outcome ->
               collect updates remote_won no_change (outcome :: blocked) rest)
       | Queued
       | Submitted _
       | Accepted_pending_authoritative _
       | Stale_rejected_pending_authoritative _
       | Blocked -> collect updates remote_won no_change blocked rest)
  in
  collect [] [] [] [] owner.outbox
;;

let same_authoritative_decrypted_input left right =
  match left, right with
  | None, None -> true
  | Some (left_request, left_values), Some (right_request, right_values) ->
    left_request == right_request && left_values = right_values
  | None, Some _ | Some _, None -> false
;;

let authoritative_lookup_refs operations =
  try
    let remaining = ref 1024 in
    let spend depth =
      if depth > 64 || !remaining = 0 then raise Exit;
      decr remaining
    in
    let rec entity depth = function
      | Datascript.Lookup_ref (_, v) ->
        spend depth;
        1 + value (depth + 1) v
      | _ ->
        spend depth;
        0
    and value depth v =
      spend depth;
      match v with
      | Datascript.Ref_to e -> entity (depth + 1) e
      | List vs | Vector vs | Set vs ->
        List.fold_left (fun n v -> n + value (depth + 1) v) 0 vs
      | Tuple vs ->
        List.fold_left
          (fun n v -> n + Option.fold ~none:0 ~some:(value (depth + 1)) v)
          0
          vs
      | Map vs ->
        List.fold_left
          (fun n (k, v) -> n + value (depth + 1) k + value (depth + 1) v)
          0
          vs
      | _ -> 0
    in
    Some
      (List.fold_left
         (fun n op ->
            spend 0;
            match op with
            | Datascript.Add (e, _, v) -> n + entity 1 e + value 1 v
            | Retract (e, _, v) -> n + entity 1 e + Option.fold ~none:0 ~some:(value 1) v
            | RetractAttr (e, _) | RetractEntity e -> n + entity 1 e
            | CompareAndSet (e, _, old, v) ->
              n + entity 1 e + Option.fold ~none:0 ~some:(value 1) old + value 1 v
            | _ -> n)
         0
         operations)
  with
  | _ -> None
;;

let authoritative_application_error ~transaction operations exn =
  Authoritative_diagnostic.create
    ~stage:Application
    ~reason:Application_exception
    ~transaction
    ~operation_count:(List.length operations)
    ?lookup_refs:(authoritative_lookup_refs operations)
    ~exception_kind:(authoritative_exception_kind exn)
    ()
  |> Authoritative_diagnostic.encode
;;

let prepare_authoritative_candidate preparation ~decrypted =
  match preparation.authoritative_state with
  | Authoritative_ready candidate
    when same_authoritative_decrypted_input
           candidate.authoritative_decrypted_input
           decrypted -> Ok (`Candidate candidate)
  | Authoritative_ready _ | Authoritative_deferred_state | Authoritative_consumed ->
    Error Types.Authoritative_preparation_consumed
  | Authoritative_awaiting ->
    let decrypted_values =
      match preparation.authoritative_unprotection, decrypted with
      | None, None -> Ok []
      | None, Some _ -> Error Types.Authoritative_crypto_unexpected
      | Some _, None -> Error Types.Authoritative_crypto_required
      | Some request, Some (actual_request, plaintexts) when actual_request == request ->
        (match validate_decrypted_values ~request ~plaintexts with
         | Error error -> Error (Types.Authoritative_crypto_error error)
         | Ok () ->
           let rec within remaining = function
             | [] -> true
             | (_, value) :: rest ->
               let bytes = String.length value in
               bytes <= remaining && within (remaining - bytes) rest
           in
           if within request.unprotection_limit_bytes plaintexts
           then Ok (List.map snd plaintexts)
           else Error (Types.Authoritative_crypto_error Types.Crypto_result_limit_exceeded))
      | Some _, Some _ -> Error Types.Authoritative_crypto_unexpected
    in
    Result.bind decrypted_values (fun plaintexts ->
      let rec decode index database decoded expected_tx_data roots_after remaining wires =
        match wires with
        | [] ->
          if remaining = []
          then
            Ok
              (List.rev decoded, List.rev expected_tx_data, List.rev roots_after, database)
          else
            Error
              (Authoritative_diagnostic.create
                 ~stage:Decode
                 ~reason:Decrypted_value_count
                 ()
               |> Authoritative_diagnostic.encode)
        | wire :: rest ->
          let current =
            Result.bind (Sync_tx_codec.protected_values ~allow_empty:true wire) (fun protected ->
              Result.bind
                (split_prefix (List.length protected) remaining
                 |> Result.map_error (fun _ ->
                   Authoritative_diagnostic.create
                     ~stage:Decode
                     ~reason:Decrypted_value_count
                     ()
                   |> Authoritative_diagnostic.encode))
                (fun (plain, remaining) ->
                   Result.bind
                     (Sync_tx_codec.decode ~allow_empty:true ~db:database ~decrypted_values:plain wire)
                     (fun operations ->
                        try
                          let report =
                            Datascript.with_tx
                              ~tx_meta:[ "skip-store?", Datascript.Bool true ]
                              database
                              operations
                          in
                          Ok (report, operations, remaining)
                        with
                        | exn ->
                          Error
                            (authoritative_application_error
                               ~transaction:index
                               operations
                               exn))))
            |> Result.map_error (fun source ->
              match Authoritative_diagnostic.decode source with
              | Some detail ->
                Authoritative_diagnostic.with_context ~transaction:index detail
                |> Authoritative_diagnostic.encode
              | None ->
                authoritative_decode_context ~stage:Decode ~transaction:index source)
          in
          Result.bind current (fun (report, operations, remaining) ->
            try
              decode
                (index + 1)
                report.db_after
                (operations :: decoded)
                (report.tx_data :: expected_tx_data)
                (report.db_after :: roots_after)
                remaining
                rest
            with exn ->
              Error (Authoritative_diagnostic.create ~stage:Decode ~reason:Unknown
                       ?transaction:(if rest=[] then None else Some(index+1))
                       ~exception_kind:(authoritative_exception_kind exn) ()
                     |> Authoritative_diagnostic.encode))
      in
      match
        decode
          1
          (authoritative_database preparation.authoritative_owner)
          []
          []
          []
          plaintexts
          preparation.authoritative_wires
      with
      | Error message -> Error (Types.Authoritative_decode_failed message)
      | Ok (transactions, expected_tx_data, roots_after, database) ->
        (match
           validate_active_transaction_origins
             preparation.authoritative_owner
             preparation.authoritative_batch
             expected_tx_data
             roots_after
             transactions
         with
         | Error message -> Error (Types.Authoritative_integrity_failure
             (integrity_batch_source preparation.authoritative_owner preparation.authoritative_batch message))
         | Ok validated_origins ->
           preparation.authoritative_state <- Authoritative_consumed;
           Option.iter
             (fun request -> request.unprotection_consumed <- true)
             preparation.authoritative_unprotection;
           let unresolved_submitted_deletes =
             List.filter_map
               (fun (record : outbox_record) ->
                  match record.transport_state, record.mutation with
                  | Types.Submitted batch_id, Types.Delete_blocks _ ->
                    Some (record, batch_id)
                  | ( Submitted _
                    , ( Save_block _
                      | Insert_blocks _
                      | Append_journal _
                      | Create_journal_page _
                      | Set_task_status _
                      | Clear_task_status _
                      | Publish_asset _
                      | Set_asset_reference _ ) ) -> None
                  | ( ( Queued
                      | Accepted_pending_authoritative _
                      | Stale_rejected_pending_authoritative _
                      | Blocked )
                    , _ ) -> None)
               preparation.authoritative_owner.outbox
           in
           (match
              classify_stale_deletes
                preparation.authoritative_owner
                preparation.authoritative_batch
                transactions
                roots_after
            with
            | Error message -> Error (Types.Authoritative_integrity_failure
             (integrity_batch_source preparation.authoritative_owner preparation.authoritative_batch message))
            | Ok (stale_updates, stale_remote_won, stale_no_change, stale_blocked) ->
              let rec transaction_contexts previous transactions transaction_data roots =
                match transactions, transaction_data, roots with
                | ( transaction :: transaction_rest
                  , data :: data_rest
                  , root_after :: root_rest ) ->
                  ( Types.authoritative_transaction_cursor transaction
                  , data
                  , previous
                  , root_after )
                  :: transaction_contexts root_after transaction_rest data_rest root_rest
                | [], [], [] -> []
                | _ -> invalid_arg "authoritative transaction context mismatch"
              in
              let contexts =
                transaction_contexts
                  (authoritative_database preparation.authoritative_owner)
                  (Types.authoritative_batch_transactions preparation.authoritative_batch)
                  expected_tx_data
                  roots_after
              in
              let classify_submitted_delete (record, batch_id) =
                match record.submission_t_before with
                | None ->
                  Error
                    (Types.Authoritative_integrity_failure
                       (integrity_source ~reason:"submitted-delete-missing-t-before" ~record ()
                        |> integrity_batch_source preparation.authoritative_owner preparation.authoritative_batch))
                | Some t_before ->
                  (match
                     List.find_opt
                       (fun (cursor, _, _, _) ->
                          Types.Server_cursor.compare cursor t_before > 0)
                       contexts
                   with
                   | None -> Ok (`Deferred batch_id)
                   | Some (cursor, transaction_data, root_before, root_after) ->
                     if
                       transaction_matches_record_at_cursor
                         record
                         cursor
                         ~root_before
                         ~root_after
                         transaction_data
                     then Ok (`Deferred batch_id)
                     else (
                       let conflicts =
                         delete_conflict_kinds_between root_before root_after record
                       in
                       if conflicts = []
                       then Ok (`Deferred batch_id)
                       else
                         Ok
                           (`Remote_won (record.mutation_id, batch_id, cursor, conflicts))))
              in
              let classified =
                List.fold_left
                  (fun result submitted ->
                     Result.bind result (fun outcomes ->
                       Result.map
                         (fun outcome -> outcome :: outcomes)
                         (classify_submitted_delete submitted)))
                  (Ok [])
                  unresolved_submitted_deletes
              in
              Result.bind classified (fun classified ->
                match
                  List.find_map
                    (function
                      | `Deferred batch_id -> Some batch_id
                      | `Remote_won _ -> None)
                    (List.rev classified)
                with
                | Some batch_id ->
                  preparation.authoritative_state <- Authoritative_deferred_state;
                  Ok (`Deferred (Types.Await_submission_outcome batch_id))
                | None ->
                  let submitted_remote_won =
                    List.filter_map
                      (function
                        | `Remote_won outcome -> Some outcome
                        | `Deferred _ -> None)
                      (List.rev classified)
                  in
                  let candidate =
                    { authoritative_preparation = preparation
                    ; authoritative_decrypted_input = decrypted
                    ; authoritative_transactions = transactions
                    ; authoritative_expected_tx_data = expected_tx_data
                    ; authoritative_roots_after = roots_after
                    ; validated_origins
                    ; submitted_remote_won
                    ; stale_updates
                    ; stale_remote_won
                    ; stale_no_change
                    ; stale_blocked
                    ; authoritative_db_after = database
                    }
                  in
                  preparation.authoritative_state <- Authoritative_ready candidate;
                  Ok (`Candidate candidate)))))
;;

let rec logical_tree_is_present snapshot ~parent (tree : Types.block_tree) =
  match logical_block_at snapshot tree.uuid with
  | None -> false
  | Some (record : Types.block_record) ->
    Graph.Uuid.equal record.block.parent parent
    && String.equal record.block.title tree.title
    && List.for_all (logical_tree_is_present snapshot ~parent:tree.uuid) tree.children
;;

let logical_snapshot_satisfies_record snapshot (record : outbox_record) =
  let database = Option.get snapshot.authoritative_database in
  let changes_task_tag = record_changes_task_tag record in
  let tag_satisfied = promised_task_tag_satisfied database changes_task_tag in
  match record.mutation with
  | Types.Append_journal{root;journal_day;asset;_}->
    let rec matches parent (node:Types.append_node)=match logical_block_at snapshot node.uuid with
      | Some value->(match parent with None->true|Some parent->value.block.parent=parent)
        && value.block.title=append_block_title node
        && value.task_status =
           Option.map (fun id -> Types.Status_uuid id)
             (append_task_status database changes_task_tag node)
        && tag_satisfied ~present:true value
        && promised_bot_page_satisfied node value
        && Rrbvec.for_all(matches(Some node.uuid))node.children
      | None->false in
    let asset_satisfied = match asset with
      | None -> true
      | Some asset ->
        asset.replace_reference=None
        && current_asset_version snapshot root.uuid = Some asset.version
        && (match asset_descriptor_at snapshot root.uuid with
          | Ok (Some descriptor) -> descriptor.size = Some asset.size
          | _ -> false)
    in
    matches None root && asset_satisfied && (match logical_block_at snapshot root.uuid with
      | Some value->(match logical_page_at snapshot value.block.page with
        |Some page->not page.page.recycled && page.page.kind=Graph.Journal_page{journal_day}
          && value.block.parent=page.page.uuid|None->false)
      |None->false)
  | Types.Set_asset_reference { block; asset; _ } ->
    logical_block_at snapshot block
    |> option_satisfies (fun holder -> asset_reference_matches holder (Some asset))
  | Types.Publish_asset { block; version; _ } ->
    published_asset_matches (asset_descriptor_at snapshot block) version
  | Types.Save_block { block; title; _ } ->
    logical_block_at snapshot block
    |> option_satisfies (fun (record : Types.block_record) ->
      String.equal record.block.title title)
  | Insert_blocks { parent; tree; asset; initial_task_status; _ } ->
    logical_tree_is_present snapshot ~parent tree
    &&
      (match asset with
      | None ->
        promised_insert_status_satisfied database changes_task_tag
          ~read:(logical_block_at snapshot) ~selected_status:initial_task_status tree.uuid
      | Some asset ->
        (asset.replace_reference = None
         || logical_block_at snapshot parent
            |> option_satisfies (fun holder ->
              asset_reference_matches holder (Some tree.uuid)))
        && current_asset_version snapshot tree.uuid = Some asset.version
        &&
          (match asset_descriptor_at snapshot tree.uuid with
          | Ok (Some descriptor) -> descriptor.size = Some asset.size
          | _ -> false))
  | Delete_blocks { root; _ } -> Option.is_none (logical_block_at snapshot root)
  | Create_journal_page { page; title; journal_day; _ } ->
    logical_page_at snapshot page
    |> option_satisfies (fun (record : Types.page_record) ->
      String.equal record.page.title title
      && record.page.kind = Graph.Journal_page { journal_day })
  | Set_task_status { block; status; _ } ->
    logical_block_at snapshot block
    |> option_satisfies (fun (record : Types.block_record) ->
      record.task_status
      = Option.bind
          (status_entity (Option.get snapshot.authoritative_database) status)
          (fun entity ->
             Option.map
               (fun uuid -> Types.Status_uuid uuid)
               (uuid_of_entity (Option.get snapshot.authoritative_database) entity)))
  | Clear_task_status { block; _ } ->
    logical_block_at snapshot block
    |> option_satisfies (fun (record : Types.block_record) ->
      Option.is_none record.task_status && tag_satisfied ~present:false record)
;;

let ordinary_effect_footprint ?append_owner snapshot = function
  | Types.Append_journal{page;root;journal_day;_}->
    let page=match append_owner with Some(page,_)->page|None->resolve_append_page snapshot ~candidate:page ~day:journal_day in
    {block_uuids=append_uuids root;page_uuids=[page];structure_interests=
      [Types.Children_interest page;Page_tree_interest page;Journal_index_interest]@append_interests root}
  | Types.Set_asset_reference { block; _ }
  | Types.Publish_asset { block; _ }
  | Types.Save_block { block; _ }
  | Set_task_status { block; _ }
  | Clear_task_status { block; _ } ->
    { block_uuids = [ block ]; page_uuids = []; structure_interests = [] }
  | Insert_blocks { tree; parent; asset; _ } ->
    let page =
      match logical_block_at snapshot parent with
      | Some (record : Types.block_record) -> record.block.page
      | None -> parent
    in
    { block_uuids = imported_block_uuids tree ~parent asset
    ; page_uuids = [ page ]
    ; structure_interests =
        [ Types.Children_interest parent; Types.Page_tree_interest page ]
        @ tree_children_interests tree
    }
  | Create_journal_page { page; _ } ->
    { block_uuids = []
    ; page_uuids = [ page ]
    ; structure_interests = [ Types.Journal_index_interest ]
    }
  | Delete_blocks _ -> invalid_arg "ordinary_effect_footprint: delete mutation"
;;

let introduced_uuids = mutation_introduced_uuids
;;

let unavailable_dependency unavailable uuid =
  List.find_map
    (fun (candidate, mutation_id) ->
       if Graph.Uuid.equal candidate uuid then Some mutation_id else None)
    unavailable
;;

let invalid_replan_dependency ?append_owner snapshot mutation =
  let missing uuid present = if present then None else Some uuid in
  match mutation with
  | Types.Append_journal{page;root;journal_day;_}->
    let page,value=match append_owner with Some value->value|None->
      let page=resolve_append_page snapshot ~candidate:page ~day:journal_day in page,logical_page_at snapshot page in
    let conflict=match value with
      |Some value->value.page.recycled || value.page.kind<>Graph.Journal_page{journal_day}
      |None->append_identity_present snapshot page in
    if conflict then Some page else
      Overlay_planner.append_nodes root |> Rrbvec.find_map(fun(node:Types.append_node)->
        if append_identity_present snapshot node.uuid then Some node.uuid
        else if Option.exists
          (fun page -> not (bot_page_exists (Option.get snapshot.authoritative_database) page))
          node.bot_page
        then node.bot_page
        else match node.task_status with Some status when task_status_at snapshot status=None->Some status|_->None)
  | Types.Set_asset_reference { block; previous; asset; _ } ->
    (match logical_block_at snapshot block, asset_descriptor_at snapshot asset with
     | Some holder, Ok (Some _) when asset_reference_matches holder previous -> None
     | _, Ok (Some _) -> Some block
     | _ -> Some asset)
  | Types.Publish_asset { block; version; _ } ->
    missing
      block
      (current_asset_version snapshot block = Some version
       &&
       match asset_descriptor_at snapshot block with
       | Ok (Some { source = Managed _; _ }) -> true
       | _ -> false)
  | Types.Set_task_status { block; status; _ } ->
    let authoritative = Option.get snapshot.authoritative_database in
    let status_uuid =
      match status with
      | Status_uuid uuid -> Some uuid
      | Legacy_status_ident ident ->
        Option.bind (entity_of_ident authoritative ident) (uuid_of_entity authoritative)
    in
    (match status_uuid with
     | Some uuid when Option.is_none (task_status_at snapshot uuid) -> Some uuid
     | None -> Some block
     | Some _ -> missing block (Option.is_some (logical_block_at snapshot block)))
  | Types.Save_block { block; _ } | Clear_task_status { block; _ } ->
    missing block (Option.is_some (logical_block_at snapshot block))
  | Insert_blocks { initial_task_status = Some uuid; _ }
    when Option.is_none (task_status_at snapshot uuid) -> Some uuid
  | Insert_blocks { parent; tree; asset; _ } ->
    let block_exists = Option.is_some (logical_block_at snapshot parent) in
    let page_exists =
      match logical_page_at snapshot parent with
      | Some (record : Types.page_record) -> not record.page.recycled
      | None -> false
    in
    if
      (not (block_exists || page_exists))
      || not (replacement_reference_matches (logical_block_at snapshot parent) asset)
    then Some parent
    else
      List.find_opt
        (fun uuid ->
           Option.is_some (logical_block_at snapshot uuid)
           || Option.is_some (logical_page_at snapshot uuid))
        (tree_uuids tree)
  | Create_journal_page { page; _ } ->
    if Option.is_some (logical_page_at snapshot page) then Some page else None
  | Delete_blocks _ -> None
;;

let blocked_replan_record record reason =
  { record with
    transport_state = Types.Blocked
  ; dependency_shadows = empty_dependency_shadows
  ; protected_transaction = None
  ; blocked_prior_state = Some record.transport_state
  ; blocked_reason = Some reason
  ; same_id_retry_eligible = false
  ; acceptance_barrier = None
  }
;;

let replan_queued_ordinary database authoritative_database records =
  let records =
    List.stable_sort
      (fun (left : outbox_record) (right : outbox_record) ->
         Int.compare left.sequence right.sequence)
      records
  in
  let add_indexed_record index select (record : outbox_record) =
    List.fold_left
      (fun index uuid ->
         let key = Graph.Uuid.to_string uuid in
         let preceding =
           Uuid_map.find_opt key index |> Option.value ~default:Rrbvec.empty
         in
         Uuid_map.add key (Rrbvec.push_back preceding record) index)
      index
      (select (record.effect_footprint : effect_footprint))
  in
  let shadow_tails=Hashtbl.create 16 and shadow_presence=Hashtbl.create 16 in
  let shadow_cache=hydration_cache ~index_idents:false authoritative_database in
  let maximum_order lower order=Some(Option.fold ~none:order
    ~some:(fun old->if String.compare old order>=0 then old else order)lower) in
  List.iter(fun(record:outbox_record)->
    if record_has_active_dependency_shadows record && record_is_logically_active record then
      List.iter(fun shadow->
        let key=Graph.Uuid.to_string shadow.shadow_block_uuid in
        let present=match Hashtbl.find_opt shadow_presence key with Some present->present|None->
          let present=authoritative_block_present authoritative_database shadow_cache shadow.shadow_block_uuid in
          Hashtbl.add shadow_presence key present;present in
        if not present then (
          let parent=Graph.Uuid.to_string shadow.shadow_parent in
          let lower=Hashtbl.find_opt shadow_tails parent |> Option.join in
          Hashtbl.replace shadow_tails parent(maximum_order lower shadow.shadow_order)))
        record.dependency_shadows.shadow_blocks)records;
  let local_days=Hashtbl.create 16 and remote_days=Hashtbl.create 16
  and day_owners=Hashtbl.create 16 and parent_tails=Hashtbl.create 16 in
  let append_owner snapshot page day =
    match Hashtbl.find_opt day_owners day with
    | Some owner->owner
    | None->
      let remote=match Hashtbl.find_opt remote_days day with Some value->value|None->
        let value=authoritative_append_page snapshot day in Hashtbl.add remote_days day value;value in
      let existing=match remote with Some _->remote|None->Hashtbl.find_opt local_days day in
      let resolved=Option.value existing ~default:page in
      let owner=resolved,logical_page_at snapshot resolved in
      if existing<>None then Hashtbl.replace day_owners day owner;
      owner in
  let record_append_indexes (record:outbox_record) =
    let day_page=match record.mutation with
      | Types.Create_journal_page{page;journal_day;_}->Some(journal_day,page)
      | Append_journal{journal_day;_}->Some(journal_day,List.hd record.effect_footprint.page_uuids)
      | _->None in
    Option.iter(fun(day,page)->
      match Hashtbl.find_opt local_days day with
      | Some old when Graph.Uuid.compare old page<=0->()
      | _->Hashtbl.replace local_days day page;Hashtbl.remove day_owners day)day_page;
    let inserted=match record.mutation with
      | Types.Insert_blocks{parent;tree;_}->Some(parent,tree.uuid)
      | Append_journal{root;_}->Some(List.hd record.effect_footprint.page_uuids,root.uuid)
      | _->None in
    Option.iter(fun(parent,root)->
      let key=Graph.Uuid.to_string parent in
      match Hashtbl.find_opt parent_tails key with
      | None->()
      | Some lower->let order=assigned_order(assigned_orders record)root in
        Hashtbl.replace parent_tails key (Some(Option.fold ~none:order
          ~some:(fun old->if String.compare old order>=0 then old else order)lower))) inserted in
  let add_record records block_effects page_effects children_effects record =
    if not (record_is_logically_active record)
    then records, block_effects, page_effects, children_effects
    else (
      record_append_indexes record;
      let block_effects =
        add_indexed_record block_effects (fun value -> value.block_uuids) record
      in
      let page_effects =
        let pages=page_projection_effects record @
          (if record_has_active_dependency_shadows record then
             List.map(fun shadow->shadow.shadow_page_uuid)record.dependency_shadows.shadow_pages else []) in
        add_indexed_record page_effects (fun _->List.sort_uniq Graph.Uuid.compare pages)record
      in
      let parents=List.filter_map(function Types.Children_interest parent->Some parent|_->None)
        record.effect_footprint.structure_interests
        @ (if record_has_active_dependency_shadows record then
             List.map(fun shadow->shadow.shadow_parent)record.dependency_shadows.shadow_blocks else []) in
      let children_effects=List.fold_left(fun index parent->
        let key=Graph.Uuid.to_string parent in
        Uuid_map.add key (record::Option.value(Uuid_map.find_opt key index) ~default:[]) index)
        children_effects (List.sort_uniq Graph.Uuid.compare parents) in
      record :: records, block_effects, page_effects, children_effects)
  in
  let rec loop
            accumulated
            block_effects
            page_effects
            children_effects
            unavailable
            replanned
            no_change
            blocked
    = function
    | [] -> List.rev accumulated, List.rev replanned, List.rev no_change, List.rev blocked
    | (record : outbox_record) :: rest ->
      (match record.transport_state, record.mutation with
       | Types.Queued, (Types.Delete_blocks _ as _mutation) ->
         let accumulated, block_effects, page_effects, children_effects =
           add_record accumulated block_effects page_effects children_effects record
         in
         loop
           accumulated
           block_effects
           page_effects
           children_effects
           unavailable
           replanned
           no_change
           blocked
           rest
       | Types.Queued, mutation ->
         let snapshot =
           { owner = database
           ; version =
               { Types.generation = database.generation
               ; projection_revision = projection_revision database.projection
               }
           ; authoritative_database = Some authoritative_database
           ; outbox = None
           ; block_effects = Some block_effects
           ; page_effects = Some page_effects
           ; children_effects = Some children_effects
           ; timeline_versions = database.timeline_versions
           ; timeline_proof_available = database.timeline_proof_available
           ; read_lease = initial_snapshot_lease ()
           ; drain_waiters = []
           }
         in
         let append_owner=match mutation with
           | Types.Append_journal{page;journal_day;_}->Some(append_owner snapshot page journal_day)
           | _->None in
         if logical_snapshot_satisfies_record snapshot record
         then
           loop
             accumulated
             block_effects
             page_effects
             children_effects
             unavailable
             replanned
             (record :: no_change)
             blocked
             rest
         else (
           match invalid_replan_dependency ?append_owner snapshot mutation with
           | Some uuid ->
             let reason =
               match unavailable_dependency unavailable uuid with
               | Some failed_mutation_id -> Types.Dependency_blocked failed_mutation_id
               | None -> Types.Planner_dependency_changed
             in
             let record = blocked_replan_record record reason in
             let unavailable =
               List.fold_left
                 (fun unavailable uuid -> (uuid, record.mutation_id) :: unavailable)
                 unavailable
                 (introduced_uuids record)
             in
             loop
               (record :: accumulated)
               block_effects
               page_effects
               children_effects
               unavailable
               replanned
               no_change
               (record :: blocked)
               rest
           | None ->
             let effect_footprint = ordinary_effect_footprint ?append_owner snapshot mutation in
             let planned_tx = authoritative_database.Datascript.max_tx + 1 in
             let append_create=match mutation,effect_footprint.page_uuids with
               | Types.Append_journal _,[_]->Option.bind append_owner snd=None
               | _->false in
             let orders=match mutation,append_owner with
               | Types.Append_journal _,Some(parent,_)->
                 let key=Graph.Uuid.to_string parent in
                 let lower=match Hashtbl.find_opt parent_tails key with Some lower->lower|None->
                   let lower=snd(read_siblings(read_context snapshot)parent) in
                   let lower=match Hashtbl.find_opt shadow_tails key |> Option.join with
                     |None->lower|Some shadow->maximum_order lower shadow in
                   Hashtbl.replace parent_tails key lower;lower in
                 insertion_orders ~append_parent:(parent,lower)(read_context snapshot)mutation
               | _->assigned_orders record in
             let append_creator =
               Option.bind record.append_creator (existing_capture_creator authoritative_database)
             in
             let record =
               { record with
                 normalized_transaction =
                   normalized_transaction_in
                     ~changes_task_tag:(record_changes_task_tag record)
                     ~bot_follow_up:(record_bot_follow_up record)
                     ?append_creator
                     authoritative_database
                     ~append_create
                      ~fingerprint:record.fingerprint
                     ~intent_time_ms:record.intent_time_ms
                     ~planned_tx
                     ~orders
                     ~effect_footprint
                     ~delete_artifacts:None
                     mutation
               ; append_create
               ; append_creator
               ; effect_footprint
               ; dependency_shadows = empty_dependency_shadows
               ; planned_tx
               ; protected_transaction = None
               }
             in
             let accumulated, block_effects, page_effects, children_effects =
               add_record accumulated block_effects page_effects children_effects record
             in
             loop
               accumulated
               block_effects
               page_effects
               children_effects
               unavailable
               (record :: replanned)
               no_change
               blocked
               rest)
       | Types.Blocked, _mutation ->
         let unavailable =
           List.fold_left
             (fun unavailable uuid -> (uuid, record.mutation_id) :: unavailable)
             unavailable
             (introduced_uuids record)
         in
         loop
           (record :: accumulated)
           block_effects
           page_effects
           children_effects
           unavailable
           replanned
           no_change
           blocked
           rest
       | ( ( Types.Submitted _
           | Accepted_pending_authoritative _
           | Stale_rejected_pending_authoritative _ )
         , _ ) ->
         let accumulated, block_effects, page_effects, children_effects =
           add_record accumulated block_effects page_effects children_effects record
         in
         loop
           accumulated
           block_effects
           page_effects
           children_effects
           unavailable
           replanned
           no_change
           blocked
           rest)
  in
  loop [] Uuid_map.empty Uuid_map.empty Uuid_map.empty [] [] [] [] records
;;

let settle_stale_records ~checkpoint ~origins records =
  let covered (record : outbox_record) =
    match record.transport_state with
    | Stale_rejected_pending_authoritative { through; _ } ->
      Types.Server_cursor.compare through checkpoint <= 0
    | _ -> false
  in
  let settled =
    List.filter
      (fun record ->
         covered record
         &&
         match record.mutation with
         | Delete_blocks _ -> false
         | _ -> true)
      records
  in
  let origin_with_prefix (record : outbox_record) =
    match record.transport_state, record.submission_ordinal with
    | Stale_rejected_pending_authoritative { batch_id; _ }, Some ordinal ->
      let prefix =
        List.filter
          (fun (member : outbox_record) ->
             match member.transport_state, member.submission_ordinal with
             | ( Stale_rejected_pending_authoritative { batch_id = candidate; _ }
               , Some member_ordinal ) ->
               Types.Submission_batch_id.equal batch_id candidate
               && member_ordinal <= ordinal
             | _ -> false)
          records
      in
      if
        List.length prefix = ordinal + 1
        && List.for_all
             (fun member -> Option.is_some (validated_record_origin member origins))
             prefix
      then validated_record_origin record origins
      else None
    | _ -> None
  in
  let executed, unexecuted =
    List.partition (fun record -> Option.is_some (origin_with_prefix record)) settled
  in
  let candidate =
    List.filter_map
      (fun (record : outbox_record) ->
         if List.exists (fun item -> item == record) executed
         then None
         else if List.exists (fun item -> item == record) unexecuted
         then
           Some
             { record with
               transport_state = Queued
             ; protected_transaction = None
             ; dependency_shadows = empty_dependency_shadows
             ; submission_t_before = None
             ; submission_ordinal = None
             ; submission_count = None
             ; observed_origin_cursor = None
             ; stale_earliest_conflict_cursor = None
             ; stale_conflicts = []
             }
         else Some record)
      records
  in
  let batches =
    List.filter_map
      (fun (record : outbox_record) ->
         match record.transport_state with
         | Stale_rejected_pending_authoritative { batch_id; through } ->
           let members =
             List.filter
               (fun (member : outbox_record) ->
                  match member.transport_state with
                  | Stale_rejected_pending_authoritative { batch_id = other; _ } ->
                    Types.Submission_batch_id.equal batch_id other
                  | _ -> false)
               records
           in
           let executed_through =
             if
               List.for_all
                 (fun member -> Option.is_some (validated_record_origin member origins))
                 members
             then
               List.fold_left
                 (fun latest member ->
                    match latest, validated_record_origin member origins with
                    | None, cursor -> cursor
                    | Some left, Some right ->
                      Some
                        (if Types.Server_cursor.compare left right > 0
                         then left
                         else right)
                    | cursor, None -> cursor)
                 None
                 members
             else None
           in
           Some
             { terminal_batch_id = batch_id
             ; terminal_outcome = Terminal_stale { through; executed_through }
             }
         | _ -> None)
      settled
    |> List.sort_uniq (fun left right ->
      compare left.terminal_batch_id right.terminal_batch_id)
  in
  candidate, executed, batches
;;

let add_commit_receipts database ~status records receipts =
  let revision = projection_revision database.projection in
  List.fold_left
    (fun receipts (record : outbox_record) ->
       ( record.mutation_id
       , record.fingerprint
       , Commit_receipt
           { Types.mutation_id = record.mutation_id
           ; status
           ; generation = database.generation
           ; before_projection_revision = revision
           ; after_projection_revision = revision
           ; logical_change_summary = No_logical_change
           } )
       :: List.filter
            (fun (id, _, _) -> not (Graph.Uuid.equal id record.mutation_id))
            receipts)
    receipts
    records
;;

let apply_outbox_transition database preparation ~encrypted =
  let persistence_exception = ref None in
  let operation () =
    let change, outcome =
      Eio.Mutex.use_rw ~protect:true database.lock (fun () ->
        let admission =
          Transition.Machine.step preparation.transition_state
            (Commit_requested
               { owner_matches = preparation.transition_owner == database
               ; database_closed = database.closed
               })
        in
        match admission.effects with
        | [ Deny error ] -> None, Error error
        | [ Validate_commit ] ->
          let validated = outbox_submission_batch preparation ~encrypted in
          let checked =
            Transition.Machine.step admission.next
              (Commit_checked
                 { revision = database.sync_revision
                 ; validation = Result.map (fun _ -> ()) validated
                 })
          in
          preparation.transition_state <- checked.next;
          let consume_protection () =
            Option.iter
              (fun request -> request.protection_consumed <- true)
              preparation.protection_request
          in
          (match checked.effects with
          | [ Deny error ] -> None, Error error
          | [ Complete_duplicate ] ->
              consume_protection ();
              let revision = projection_revision database.projection in
              ( None
              , Ok
                  { Types.generation = database.generation
                  ; before_projection_revision = revision
                  ; after_projection_revision = revision
                  ; sync_token = sync_token database.sync_revision
                  ; transition = preparation.transition
                  ; activity = Logically_inactive
                  ; logical_change_summary = No_logical_change
                  ; submission_batch = None
                  } )
          | [ Write ] ->
              consume_protection ();
              let submission_batch = Result.get_ok validated in
              let previous_sync_revision = database.sync_revision in
              let previous_projection = database.projection in
              let logical_before =
                match preparation.plan with
                | Accept_plan (_, _, Covered _) | Reject_definitive_plan _
                | Reject_stale_plan { covered = true; _ } ->
                  Some (snapshot_of_database database)
                | Submit_plan _ | Retry_plan _ | Accept_plan _
                | Reject_stale_plan _
                | Duplicate_plan -> None
              in
              let previous_outbox = database.outbox in
              let previous_receipts = database.receipts in
              let previous_records =
                List.map
                  (fun (record : outbox_record) ->
                     ( record
                     , record.transport_state
                     , record.dependency_shadows
                     , record.protected_transaction
                     , record.attempt_count
                     , record.blocked_prior_state
                     , record.blocked_reason
                     , record.same_id_retry_eligible
                     , record.acceptance_barrier
                     , record.submission_t_before
                     , record.submission_ordinal
                     , record.submission_count
                     , record.observed_origin_cursor
                     , record.stale_earliest_conflict_cursor
                     , record.stale_conflicts ))
                  database.outbox
              in
              let activity, affected_records =
                match preparation.plan with
                | Submit_plan records ->
                  let batch = Option.get submission_batch in
                  update_submitted database ~capture_dependency_shadows:true records batch;
                  Types.Logically_active, []
                | Retry_plan (id, records) ->
                  let batch = Option.get submission_batch in
                  if
                    not
                      (Types.Submission_batch_id.equal
                         id
                         (Types.submission_batch_id batch))
                  then invalid_arg "retry batch identity changed";
                  List.iter
                    (fun (record : outbox_record) ->
                       record.attempt_count <- record.attempt_count + 1)
                    records;
                  Types.Logically_active, []
                | Accept_plan (id, barrier, Awaiting_authoritative) ->
                  List.iter
                    (fun (record : outbox_record) ->
                       record.transport_state <- Types.Accepted_pending_authoritative id;
                       record.acceptance_barrier <- Some barrier)
                    (batch_records database id);
                  Types.Logically_active, []
                | Accept_plan (id, _, Covered { superseded }) ->
                  let records = batch_records database id in
                  let current_root = authoritative_database database in
                  let incorporated, mismatched =
                    List.partition
                      (fun (record : outbox_record) ->
                         match record.mutation with
                         | Save_block _
                         | Insert_blocks _
                         | Append_journal _
                         | Create_journal_page _
                         | Set_task_status _
                         | Clear_task_status _
                           when superseded -> true
                         | _ -> accepted_record_satisfied current_root records record)
                      records
                  in
                  List.iter
                    (fun (record : outbox_record) ->
                       record.blocked_prior_state <- Some record.transport_state;
                       record.blocked_reason <- Some Types.Authoritative_mismatch;
                       record.same_id_retry_eligible <- false;
                       record.acceptance_barrier <- None;
                       record.dependency_shadows <- empty_dependency_shadows;
                       record.transport_state <- Types.Blocked)
                    mismatched;
                  let receipt_revision = projection_revision database.projection in
                  database.receipts
                  <- List.fold_left
                       (fun receipts (record : outbox_record) ->
                          let commit =
                            { Types.mutation_id = record.mutation_id
                            ; status = Applied
                            ; generation = database.generation
                            ; before_projection_revision = receipt_revision
                            ; after_projection_revision = receipt_revision
                            ; logical_change_summary = No_logical_change
                            }
                          in
                          (record.mutation_id, record.fingerprint, Commit_receipt commit)
                          :: List.filter
                               (fun (candidate, _, _) ->
                                  not (Graph.Uuid.equal candidate record.mutation_id))
                               receipts)
                       database.receipts
                       incorporated;
                  database.outbox
                  <- List.filter
                       (fun (record : outbox_record) ->
                          not
                            (List.exists
                               (fun incorporated_record -> incorporated_record == record)
                               incorporated))
                       database.outbox;
                  Types.Logically_inactive, records
                | Reject_stale_plan { batch_id; through; _ } ->
                  let records = batch_records database batch_id in
                  List.iter
                    (fun (record : outbox_record) ->
                       record.transport_state
                       <- Types.Stale_rejected_pending_authoritative
                            { batch_id; through };
                       record.acceptance_barrier <- None;
                       record.stale_earliest_conflict_cursor <- None;
                       record.stale_conflicts <- [])
                    records;
                  Types.Logically_active, []
                | Reject_definitive_plan { batch_id; accepted; blocked; resend } ->
                  List.iter
                    (fun (record : outbox_record) ->
                       record.transport_state <- Types.Accepted_pending_authoritative batch_id)
                    accepted;
                  List.iter
                    (fun (record : outbox_record) ->
                       record.blocked_prior_state <- Some record.transport_state;
                       record.blocked_reason <- Some Types.Rejected;
                       record.same_id_retry_eligible <- false;
                       record.acceptance_barrier <- None;
                       record.dependency_shadows <- empty_dependency_shadows;
                       record.transport_state <- Types.Blocked)
                    blocked;
                  Option.iter
                    (fun batch ->
                       update_submitted
                         database
                         ~capture_dependency_shadows:false
                         resend
                         batch)
                    submission_batch;
                  ( (if accepted = [] && resend = []
                     then Types.Logically_inactive
                     else Logically_active)
                  , blocked )
                | Duplicate_plan -> assert false
              in
              let stale_batches, affected_records =
                match preparation.plan with
                | Reject_stale_plan _ ->
                  let candidate, executed, batches =
                    settle_stale_records
                      ~checkpoint:database.checkpoint
                      ~origins:[]
                      database.outbox
                  in
                  let candidate, _, no_change, _ =
                    replan_queued_ordinary
                      database
                      (authoritative_database database)
                      candidate
                  in
                  database.outbox <- candidate;
                  database.receipts
                  <- add_commit_receipts
                       database
                       ~status:Applied
                       executed
                       database.receipts
                     |> add_commit_receipts database ~status:No_change no_change;
                  batches, previous_outbox
                | _ -> [], affected_records
              in
              let logical_change_summary =
                match logical_before with
                | None -> Types.No_logical_change
                | Some before ->
                  let after =
                    snapshot_for_sources
                      database
                      (authoritative_database database)
                      database.outbox
                  in
                  logical_change_for_effects
                    database
                    ~before
                    ~after
                    (List.map
                       (fun (record : outbox_record) -> record.effect_footprint)
                       affected_records)
              in
              let logical_changed = logical_change_summary <> Types.No_logical_change in
              database.projection
              <- (if logical_changed then previous_projection + 1 else previous_projection);
              let terminal_batches =
                stale_batches
                @
                match preparation.plan with
                | Accept_plan (terminal_batch_id, terminal_acceptance_barrier, _) ->
                  [ { terminal_batch_id
                    ; terminal_outcome = Terminal_accepted terminal_acceptance_barrier
                    }
                  ]
                | Submit_plan _ | Retry_plan _ | Reject_definitive_plan _
                | Reject_stale_plan _ | Duplicate_plan -> []
              in
              database.sync_revision <- database.sync_revision + 1;
              let committed = ref false in
              let persisted =
                match persist_outbox ~terminal_batches ~committed database with
                | result -> result
                | exception exn ->
                  let backtrace = Printexc.get_raw_backtrace () in
                  persistence_exception := Some (exn, backtrace);
                  if !committed then Ok () else Error (Printexc.to_string exn)
              in
              let completed =
                Transition.Machine.step preparation.transition_state
                  (Persistence_finished persisted)
              in
              preparation.transition_state <- completed.next;
              (match completed.effects with
              | [ Roll_back error ] ->
                database.sync_revision <- previous_sync_revision;
                database.projection <- previous_projection;
                database.outbox <- previous_outbox;
                database.receipts <- previous_receipts;
                List.iter
                  (fun ( record
                       , transport_state
                       , dependency_shadows
                       , protected_transaction
                       , attempt_count
                       , blocked_prior_state
                       , blocked_reason
                       , same_id_retry_eligible
                       , acceptance_barrier
                       , submission_t_before
                       , submission_ordinal
                       , submission_count
                       , observed_origin_cursor
                       , stale_earliest_conflict_cursor
                       , stale_conflicts ) ->
                     record.transport_state <- transport_state;
                     record.dependency_shadows <- dependency_shadows;
                     record.protected_transaction <- protected_transaction;
                     record.attempt_count <- attempt_count;
                     record.blocked_prior_state <- blocked_prior_state;
                     record.blocked_reason <- blocked_reason;
                     record.same_id_retry_eligible <- same_id_retry_eligible;
                     record.acceptance_barrier <- acceptance_barrier;
                     record.submission_t_before <- submission_t_before;
                     record.submission_ordinal <- submission_ordinal;
                     record.submission_count <- submission_count;
                     record.observed_origin_cursor <- observed_origin_cursor;
                     record.stale_earliest_conflict_cursor
                     <- stale_earliest_conflict_cursor;
                     record.stale_conflicts <- stale_conflicts)
                  previous_records;
                None, Error error
              | [ Publish_commit ] ->
                refresh_queryable_outbox database;
                database.receipts <- [];
                let before_projection_revision =
                  projection_revision previous_projection
                in
                let after_projection_revision = projection_revision database.projection in
                let change =
                  Change_dispatcher.event
                    ~generation:database.generation
                    ~before_revision:before_projection_revision
                    ~after_revision:after_projection_revision
                    logical_change_summary
                in
                ( change
                , Ok
                    { Types.generation = database.generation
                    ; before_projection_revision
                    ; after_projection_revision
                    ; sync_token = sync_token database.sync_revision
                    ; transition = preparation.transition
                    ; activity
                    ; logical_change_summary
                    ; submission_batch
                    } )
              | _ -> assert false)
          | _ -> assert false)
        | _ -> assert false)
    in
    change, outcome
  in
  let outcome = serialize_commit database operation in
  match !persistence_exception with
  | None -> outcome
  | Some (exn, backtrace) -> Printexc.raise_with_backtrace exn backtrace
;;

let changed_entity_uuids before after transaction_data =
  transaction_data
  |> List.concat
  |> List.map (fun (datom : Datascript.datom) -> datom.e)
  |> List.sort_uniq Int.compare
  |> List.concat_map (fun entity ->
    [ uuid_of_entity before entity; uuid_of_entity after entity ]
    |> List.filter_map Fun.id)
  |> List.sort_uniq Graph.Uuid.compare
;;

let changed_reaction_targets before after transaction_data =
  transaction_data
  |> List.concat_map (List.concat_map (fun (datom : Datascript.datom) ->
    List.filter_map (fun db ->
      Option.bind (reaction_target_of_datom db datom) (uuid_of_entity db)) [before; after]))
  |> List.sort_uniq Graph.Uuid.compare
;;

let bot_author_dependents before after transaction_data ~maximum =
  let changed_authors = Hashtbl.create 16 in
  List.iter (List.iter (fun (datom : Datascript.datom) ->
    match datom.a with
    | "block/name" | "block/tags" | "logseq.property/deleted-at" ->
      Hashtbl.replace changed_authors datom.e ()
    | _ -> ())) transaction_data;
  let remaining = ref maximum in
  let overflow = ref false in
  let collect sequence use =
    let rec loop sequence =
      if not !overflow then
        match sequence () with
        | Seq.Nil -> ()
        | Seq.Cons (_, _) when !remaining = 0 -> overflow := true
        | Seq.Cons ((datom : Datascript.datom), rest) ->
          decr remaining;
          use datom.e;
          loop rest
    in
    loop sequence
  in
  let incoming database attribute entity =
    Datascript.datoms database Datascript.Avet ~a:attribute ~v:(Datascript.Ref entity) ()
  in
  let has_bot_class_identity database entity =
    Option.exists (fun tag_class -> is_bot_class database tag_class entity)
      (entity_of_ident database "logseq.class/Tag")
  in
  let changed_classes =
    Hashtbl.to_seq_keys changed_authors
    |> Seq.filter (fun entity ->
      has_bot_class_identity before entity <> has_bot_class_identity after entity)
    |> List.of_seq
  in
  List.iter
    (fun entity ->
      List.iter (fun database ->
        collect (incoming database "block/tags" entity)
          (fun page -> Hashtbl.replace changed_authors page ())) [before; after])
    changed_classes;
  let holders = Hashtbl.create 16 in
  Hashtbl.iter (fun author () ->
    if not !overflow && live_bot_page_entity before author <> live_bot_page_entity after author then
      List.iter (fun database ->
        collect (incoming database created_by_ident author) (fun entity ->
          Option.iter (fun uuid -> Hashtbl.replace holders (Graph.Uuid.to_string uuid) uuid)
            (uuid_of_entity database entity))) [before; after]) changed_authors;
  Hashtbl.to_seq_values holders |> List.of_seq, !overflow
;;

let page_dependents database page ~maximum =
  match entity_of_uuid database page with
  | None -> [], false
  | Some page_entity ->
    let rec collect remaining reversed sequence =
      match sequence () with
      | Seq.Nil -> List.rev reversed, false
      | Seq.Cons (_, _) when remaining = 0 -> List.rev reversed, true
      | Seq.Cons ((datom : Datascript.datom), rest) ->
        let reversed, remaining =
          match uuid_of_entity database datom.e with
          | None -> reversed, remaining
          | Some uuid -> uuid :: reversed, remaining - 1
        in
        collect remaining reversed rest
    in
    collect
      maximum
      []
      (Datascript.datoms
         database
         Datascript.Avet
         ~a:"block/page"
         ~v:(Datascript.Ref page_entity)
         ())
;;

let journal_membership = function
  | Some (record : Types.page_record) when not record.page.recycled ->
    (match record.page.kind with
     | Graph.Journal_page { journal_day } -> Some journal_day
     | Ordinary_page | Class_page | Property_page | Hidden_page | Built_in_page -> None)
  | None | Some _ -> None
;;

let property_holder_dependents before after transaction_data ~maximum =
  let definition database entity =
    Option.bind (entity_of_ident database "logseq.class/Property") (fun property_class ->
      Option.bind
        (Option.bind (one database entity "db/ident") ident_of_value)
        (fun ident -> property_definition_for_entity database property_class ident entity))
  in
  let attributes = Hashtbl.create 16 in
  let entities = Hashtbl.create 16 in
  List.iter
    (List.iter (fun (datom : Datascript.datom) -> Hashtbl.replace entities datom.e ()))
    transaction_data;
  Hashtbl.iter
    (fun entity () ->
       let old = definition before entity in
       let current = definition after entity in
       if old <> current
       then
         List.iter
           (fun (value : Graph.property_summary) ->
              Hashtbl.replace attributes value.ident ())
           (Option.to_list old @ Option.to_list current))
    entities;
  let holders = Hashtbl.create 16 in
  let remaining = ref maximum in
  let overflow = ref false in
  let inspect database attribute =
    let rec collect sequence =
      match sequence () with
      | Seq.Nil -> ()
      | Seq.Cons (_, _) when !remaining = 0 -> overflow := true
      | Seq.Cons ((datom : Datascript.datom), rest) ->
        decr remaining;
        Option.iter
          (fun uuid -> Hashtbl.replace holders (Graph.Uuid.to_string uuid) uuid)
          (uuid_of_entity database datom.e);
        collect rest
    in
    if not !overflow
    then collect (Datascript.datoms database Datascript.Aevt ~a:attribute ())
  in
  Hashtbl.iter
    (fun attribute () ->
       inspect before attribute;
       inspect after attribute)
    attributes;
  Hashtbl.to_seq_values holders |> List.of_seq, !overflow
;;

let favorite_membership_dependents before after transaction_data ~maximum =
  let targets = Hashtbl.create 16 in
  List.iter
    (List.iter (fun (datom : Datascript.datom) -> Hashtbl.replace targets datom.e ()))
    transaction_data;
  let memberships = Hashtbl.create 16 in
  let remaining = ref maximum in
  let overflow = ref false in
  let inspect database target =
    let rec collect sequence =
      match sequence () with
      | Seq.Nil -> ()
      | Seq.Cons (_, _) when !remaining = 0 -> overflow := true
      | Seq.Cons ((datom : Datascript.datom), rest) ->
        decr remaining;
        Option.iter
          (fun uuid -> Hashtbl.replace memberships (Graph.Uuid.to_string uuid) uuid)
          (uuid_of_entity database datom.e);
        collect rest
    in
    if not !overflow
    then
      collect
        (Datascript.datoms
           database
           Datascript.Avet
           ~a:"block/link"
           ~v:(Datascript.Ref target)
           ())
  in
  Hashtbl.iter
    (fun target () ->
       inspect before target;
       inspect after target)
    targets;
  Hashtbl.to_seq_values memberships |> List.of_seq, !overflow
;;

let asset_reference_dependents
      before
      after
      authoritative_before
      authoritative_after
      transaction_data
      ~maximum
  =
  let changed = Hashtbl.create 16 in
  List.iter
    (List.iter (fun (datom : Datascript.datom) -> Hashtbl.replace changed datom.e ()))
    transaction_data;
  let holders = Hashtbl.create 16 in
  let remaining = ref maximum in
  let overflow = ref false in
  let spend () =
    if !remaining = 0
    then (
      overflow := true;
      false)
    else (
      decr remaining;
      true)
  in
  let rec classify reversed sequence =
    match sequence () with
    | Seq.Nil -> List.rev reversed
    | Seq.Cons (_, _) when not (spend () && spend ()) -> List.rev reversed
    | Seq.Cons (entity, rest) ->
      let changed =
        match
          ( uuid_of_entity authoritative_after entity
          , uuid_of_entity authoritative_before entity )
        with
        | None, None -> false
        | current, old ->
          let uuid =
            Option.get
              (match current with
               | Some _ -> current
               | None -> old)
          in
          (match asset_descriptor_at before uuid, asset_descriptor_at after uuid with
           | Ok old, Ok current -> Option.is_some old <> Option.is_some current
           | _ -> true)
      in
      classify (if changed then entity :: reversed else reversed) rest
  in
  let targets = classify [] (Hashtbl.to_seq_keys changed) in
  let inspect database =
    let property_class = entity_of_ident database "logseq.class/Property" in
    let admitted attribute =
      attribute = "block/refs"
      || Option.fold
           ~none:false
           ~some:(fun property_class ->
             Option.is_some
               (property_definition_with_class database property_class attribute))
           property_class
    in
    let rec collect sequence =
      match sequence () with
      | Seq.Nil -> ()
      | Seq.Cons (_, _) when not (spend ()) -> ()
      | Seq.Cons ((datom : Datascript.datom), rest) ->
        Option.iter
          (fun uuid -> Hashtbl.replace holders (Graph.Uuid.to_string uuid) uuid)
          (uuid_of_entity database datom.e);
        collect rest
    in
    let rec attributes = function
      | [] -> ()
      | _ when !overflow -> ()
      | (attribute, (schema : Datascript.schema_attr)) :: rest ->
        if spend () && schema.value_type = Some Datascript.RefType && admitted attribute
        then
          List.iter
            (fun target ->
               if (not !overflow) && spend ()
               then
                 collect
                   (Datascript.datoms
                      database
                      Datascript.Avet
                      ~a:attribute
                      ~v:(Datascript.Ref target)
                      ()))
            targets;
        attributes rest
    in
    if targets <> [] && not !overflow then attributes (Datascript.schema database)
  in
  inspect authoritative_before;
  inspect authoritative_after;
  Hashtbl.to_seq_values holders |> List.of_seq, !overflow
;;

let logical_change_footprint
      ~before
      ~after
      ~authoritative_before
      ~authoritative_after
      ~transaction_data
      ~outbox_effects
  =
  let before_context=read_context before and after_context=read_context after in
  let direct =
    changed_entity_uuids authoritative_before authoritative_after transaction_data
  in
  let property_holders, property_overflow =
    property_holder_dependents
      authoritative_before
      authoritative_after
      transaction_data
      ~maximum:before.owner.dependencies.limits.change_max_items
  in
  let favorite_memberships, favorite_overflow =
    favorite_membership_dependents
      authoritative_before
      authoritative_after
      transaction_data
      ~maximum:before.owner.dependencies.limits.change_max_items
  in
  let asset_holders, asset_overflow =
    asset_reference_dependents
      before
      after
      authoritative_before
      authoritative_after
      transaction_data
      ~maximum:before.owner.dependencies.limits.change_max_items
  in
  let asset_pages, asset_blocks =
    List.partition
      (fun uuid ->
         Option.is_some (logical_page_at before uuid)
         || Option.is_some (logical_page_at after uuid))
      asset_holders
  in
  let outbox_blocks, outbox_pages =
    List.fold_left
      (fun (blocks, pages) (footprint : effect_footprint) ->
         footprint.block_uuids @ blocks, footprint.page_uuids @ pages)
      ([], [])
      outbox_effects
  in
  let page_candidates =
    List.sort_uniq Graph.Uuid.compare (direct @ outbox_pages @ property_holders)
  in
  let changed_pages =
    List.filter
      (fun uuid -> read_page before_context uuid <> read_page after_context uuid)
      page_candidates
  in
  let maximum_dependents = before.owner.dependencies.limits.change_max_items in
  let bot_holders, bot_overflow =
    bot_author_dependents authoritative_before authoritative_after transaction_data
      ~maximum:maximum_dependents
  in
  let page_dependent_blocks, dependent_overflow =
    let rec collect remaining reversed = function
      | [] -> List.rev reversed, false
      | _ when remaining = 0 -> List.rev reversed, true
      | page :: rest ->
        let before_values, before_overflow =
          page_dependents authoritative_before page ~maximum:remaining
        in
        let remaining = remaining - List.length before_values in
        if before_overflow || remaining = 0
        then List.rev_append reversed before_values, true
        else (
          let after_values, after_overflow =
            page_dependents authoritative_after page ~maximum:remaining
          in
          let remaining = remaining - List.length after_values in
          if after_overflow
          then List.rev_append reversed (before_values @ after_values), true
          else
            collect
              remaining
              (List.rev_append after_values (List.rev_append before_values reversed))
              rest)
    in
    collect maximum_dependents [] changed_pages
  in
  let block_candidates =
    List.sort_uniq
      Graph.Uuid.compare
      (direct @ outbox_blocks @ page_dependent_blocks @ property_holders @ bot_holders
       @ changed_reaction_targets authoritative_before authoritative_after transaction_data)
  in
  let block_uuids =
    List.filter
      (fun uuid ->
         let before_value = read_block before_context uuid in
         let after_value = read_block after_context uuid in
         before_value <> after_value)
      block_candidates
    |> fun changed ->
    List.sort_uniq Graph.Uuid.compare (changed @ favorite_memberships @ asset_blocks)
  in
  let parents, membership_pages =
    List.fold_left
      (fun (parents, pages) uuid ->
         let before = read_block before_context uuid in
         let after = read_block after_context uuid in
         let membership_equal =
           match before, after with
           | Some (before : Types.block_record), Some (after : Types.block_record) ->
             Graph.Uuid.equal before.block.parent after.block.parent
             && Graph.Uuid.equal before.block.page after.block.page
           | None, None -> true
           | None, Some _ | Some _, None -> false
         in
         if membership_equal
         then parents, pages
         else (
           let add_membership (parents, pages) = function
             | None -> parents, pages
             | Some (record : Types.block_record) ->
               record.block.parent :: parents, record.block.page :: pages
           in
           add_membership (add_membership (parents, pages) before) after))
      ([], [])
      block_uuids
  in
  let journal_changed =
    List.exists
      (fun uuid ->
         journal_membership (logical_page_at before uuid)
         <> journal_membership (logical_page_at after uuid))
      changed_pages
  in
  let membership_pages = List.sort_uniq Graph.Uuid.compare membership_pages in
  let structure_interests =
    List.map
      (fun parent -> Types.Children_interest parent)
      (List.sort_uniq Graph.Uuid.compare parents)
    @ List.map (fun page -> Types.Page_tree_interest page) membership_pages
    @ if journal_changed then [ Types.Journal_index_interest ] else []
  in
  ( block_uuids
  , List.sort_uniq Graph.Uuid.compare (changed_pages @ membership_pages @ asset_pages)
  , List.sort_uniq compare structure_interests
  , dependent_overflow || property_overflow || favorite_overflow || asset_overflow || bot_overflow )
;;

let replay_authoritative database prepared =
  let transactions = prepared.authoritative_transactions in
  let expected = prepared.authoritative_expected_tx_data in
  let count = List.length transactions in
  if List.length expected <> count
  then Error "authoritative replay expectation count changed"
  else (
    database.authoritative_reports := [];
    let commit_id =
      Printf.sprintf
        "overlay-commit:v1:%d"
        (prepared.authoritative_preparation.authoritative_revision + 1)
    in
    try
      List.iteri
        (fun ordinal operations ->
           ignore
             (Datascript.transact_conn
                ~tx_meta:
                  [ "skip-store?", Datascript.Bool true
                  ; "logseq-overlay/commit-id", String commit_id
                  ; "logseq-overlay/batch-ordinal", Int64 (Int64.of_int ordinal)
                  ; "logseq-overlay/batch-count", Int64 (Int64.of_int count)
                  ]
                database.authoritative_connection
                operations
              : Datascript.tx_report))
        transactions;
      let reports = List.rev !(database.authoritative_reports) in
      let matches ordinal expected (report : Datascript.tx_report) =
        report.tx_data = expected
        && List.assoc_opt "logseq-overlay/commit-id" report.tx_meta
           = Some (Datascript.String commit_id)
        && List.assoc_opt "logseq-overlay/batch-ordinal" report.tx_meta
           = Some (Datascript.Int64 (Int64.of_int ordinal))
        && List.assoc_opt "logseq-overlay/batch-count" report.tx_meta
           = Some (Datascript.Int64 (Int64.of_int count))
      in
      if
        List.length reports = count
        && List.for_all
             Fun.id
             (List.mapi
                (fun ordinal (expected, report) -> matches ordinal expected report)
                (List.combine expected reports))
      then Ok ()
      else Error "authoritative sparse listener replay diverged from staged reports"
    with
    | exn -> Error (Printexc.to_string exn))
;;

let report_timeline_commit graph_uuid checkpoint_before (commit : Types.authoritative_commit) =
  try
    let kind, blocks, pages, interests = match commit.logical_change_summary with
      | Types.No_logical_change -> "none", [], [], []
      | Logical_resync_required _ -> "resync", [], [], []
      | Exact_logical_change value ->
        "exact", value.block_uuids, value.page_uuids, value.structure_interests
    in
    let uuids values = `List (List.take 16 values |> List.map (fun u -> `String (Graph.Uuid.to_string u))) in
    let interest = function
      | Types.Children_interest u -> `Assoc ["kind", `String "children"; "target", `String (Graph.Uuid.to_string u)]
      | Page_tree_interest u -> `Assoc ["kind", `String "page-tree"; "target", `String (Graph.Uuid.to_string u)]
      | Journal_index_interest -> `Assoc ["kind", `String "journal-index"]
    in
    let fields =
      [ "stage", `String "overlay-commit"
      ; "graph", `String (Graph.Uuid.to_string graph_uuid)
      ; "generation", `String (Types.Generation.to_string commit.generation)
      ; "checkpointBefore", `String (Int64.to_string (Types.Server_cursor.to_int64 checkpoint_before))
      ; "checkpoint", `String (Int64.to_string (Types.Server_cursor.to_int64 commit.checkpoint))
      ; "beforeProjection", `String (Types.Projection_revision.to_string commit.before_projection_revision)
      ; "projection", `String (Types.Projection_revision.to_string commit.after_projection_revision)
      ; "changeKind", `String kind
      ; "blockCount", `Int (List.length blocks); "blocks", uuids blocks
      ; "pageCount", `Int (List.length pages); "pages", uuids pages
      ; "interestCount", `Int (List.length interests)
      ; "interests", `List (List.take 16 interests |> List.map interest)
      ; "truncated", `Bool (List.length blocks > 16 || List.length pages > 16 || List.length interests > 16)
      ] in
    let text = Yojson.Safe.to_string (`Assoc fields) in
    if String.length text <= 8192 then report_warning ("journal-timeline: " ^ text ^ "\n")
  with _ -> ()
;;

let commit_authoritative_candidate database prepared =
  let checkpoint_before = ref None in
  let outcome = serialize_commit database (fun () ->
    let change, outcome =
      Eio.Mutex.use_rw ~protect:true database.lock (fun () ->
        let preparation = prepared.authoritative_preparation in
        if preparation.authoritative_owner != database
        then None, Error Types.Authoritative_commit_generation_invalidated
        else if database.closed
        then None, Error Types.Authoritative_commit_database_closed
        else if database.sync_revision <> preparation.authoritative_revision
        then None, Error Types.Authoritative_commit_token_conflict
        else (
          let staged =
            Result.bind (authoritative_writer database) (fun writer ->
              Storage_session.stage_transact_batch
                writer
                ~authoritative_before:(authoritative_database database)
                prepared.authoritative_transactions
              |> Result.map (fun staged -> writer, staged)
              |> Result.map_error storage_session_error)
          in
          match staged with
          | Error error ->
            None, Error (Types.Authoritative_commit_persistence_failed error)
          | Ok (writer, staged) ->
            let through =
              Types.authoritative_batch_through preparation.authoritative_batch
            in
            let authoritative_after = prepared.authoritative_db_after in
            let authoritative_before = authoritative_database database in
            let local_sequences = Hashtbl.create (List.length database.outbox) in
            List.iter (fun (record : outbox_record) ->
              Hashtbl.replace local_sequences (Graph.Uuid.to_string record.mutation_id)
                record.sequence) database.outbox;
            let origin_sequences = Hashtbl.create (List.length prepared.validated_origins) in
            List.iter (fun (id, cursor) ->
              Option.iter (fun sequence ->
                Hashtbl.replace origin_sequences (Types.Server_cursor.to_int64 cursor) sequence)
                (Hashtbl.find_opt local_sequences (Graph.Uuid.to_string id)))
              prepared.validated_origins;
            let _, conflict_contexts = List.fold_left2
              (fun (before, contexts) transaction after ->
                let origin = Hashtbl.find_opt origin_sequences
                  (Types.Server_cursor.to_int64
                    (Types.authoritative_transaction_cursor transaction)) in
                after, Rrbvec.push_back contexts (before, after, origin))
              (authoritative_before, Rrbvec.empty)
              (Types.authoritative_batch_transactions preparation.authoritative_batch)
              prepared.authoritative_roots_after in
            let module Conflict_set = Set.Make (struct
              type t = Types.delete_conflict_kind
              let compare = Stdlib.compare
            end) in
            let queued_delete_conflicts (record : outbox_record) =
              let earlier = function Some sequence -> sequence < record.sequence | None -> false in
              if not (Rrbvec.exists (fun (_, _, origin) -> earlier origin) conflict_contexts)
              then delete_conflict_kinds_between authoritative_before authoritative_after record
              else
                Rrbvec.fold_left
                  (fun conflicts (before, after, origin) ->
                    if earlier origin then conflicts
                    else List.fold_left
                      (fun conflicts kind -> Conflict_set.add kind conflicts)
                      conflicts (delete_conflict_kinds_between before after record))
                  Conflict_set.empty conflict_contexts
                |> Conflict_set.elements
            in
            let remote_won_queued =
              List.filter_map
                (fun (record : outbox_record) ->
                   match record.transport_state, record.mutation with
                   | Queued, Types.Delete_blocks { root; _ } ->
                     let after = block_of_database authoritative_after root in
                     let conflicts =
                       queued_delete_conflicts record
                     in
                     if conflicts <> [] && Option.is_some after
                     then Some (record, conflicts)
                     else None
                   | _ -> None)
                database.outbox
            in
            let remote_won_submitted =
              List.filter_map
                (fun (mutation_id, batch_id, cursor, conflicts) ->
                   List.find_opt
                     (fun (record : outbox_record) ->
                        Graph.Uuid.equal record.mutation_id mutation_id)
                     database.outbox
                   |> Option.map (fun record -> record, batch_id, cursor, conflicts))
                prepared.submitted_remote_won
            in
            let record_for id =
              List.find_opt
                (fun (record : outbox_record) -> Graph.Uuid.equal record.mutation_id id)
                database.outbox
            in
            let stale_remote_won =
              List.filter_map
                (fun (id, batch_id, earliest, rejection_through, conflicts) ->
                   record_for id
                   |> Option.map (fun record ->
                     record, batch_id, earliest, rejection_through, conflicts))
                prepared.stale_remote_won
            in
            let resolved_stale =
              List.filter_map
                (fun (id, batch_id) ->
                   record_for id |> Option.map (fun record -> record, batch_id))
                prepared.stale_no_change
            in
            let blocked_stale =
              List.filter_map
                (fun (id, batch_id) ->
                   record_for id |> Option.map (fun record -> record, batch_id))
                prepared.stale_blocked
            in
            let covered_accepted =
              List.filter
                (fun (record : outbox_record) ->
                   match record.transport_state, record.acceptance_barrier with
                   | Accepted_pending_authoritative _, Some barrier ->
                     Types.Server_cursor.compare barrier.through through <= 0
                   | _ -> false)
                database.outbox
            in
            let authoritative_root_at barrier =
              let target = barrier.Types.through in
              if Types.Server_cursor.compare target database.checkpoint <= 0
              then Some authoritative_before
              else
                List.combine
                  (Types.authoritative_batch_transactions preparation.authoritative_batch)
                  prepared.authoritative_roots_after
                |> List.find_map (fun (transaction, root) ->
                  if
                    Types.Server_cursor.equal
                      (Types.authoritative_transaction_cursor transaction)
                      target
                  then Some root
                  else None)
            in
            let accepted_requirement_satisfied (record : outbox_record) =
              match record.acceptance_barrier with
              | None -> false
              | Some barrier ->
                let barrier_cursor = barrier.through in
                (match record.mutation with
                 | Save_block _
                 | Insert_blocks _
                 | Append_journal _
                 | Create_journal_page _
                 | Set_task_status _
                 | Clear_task_status _
                   when Types.Server_cursor.compare barrier_cursor database.checkpoint < 0
                   -> true
                 | _ ->
                   (match authoritative_root_at barrier, record.transport_state with
                    | Some root, Accepted_pending_authoritative batch_id ->
                      accepted_record_satisfied
                        root
                        (batch_records database batch_id)
                        record
                    | None, _ | Some _, _ -> false))
            in
            let resolved_accepted, mismatched_accepted =
              List.partition accepted_requirement_satisfied covered_accepted
            in
            let resolved_records = List.map fst resolved_stale @ resolved_accepted in
            let candidate_outbox =
              List.filter_map
                (fun (record : outbox_record) ->
                   if
                     List.exists (fun resolved -> resolved == record) resolved_records
                     || List.exists
                          (fun (remote_won, _) -> remote_won == record)
                          remote_won_queued
                     || List.exists
                          (fun (remote_won, _, _, _) -> remote_won == record)
                          remote_won_submitted
                     || List.exists
                          (fun (remote_won, _, _, _, _) -> remote_won == record)
                          stale_remote_won
                   then None
                   else if
                     List.exists
                       (fun mismatched -> mismatched == record)
                       mismatched_accepted
                   then
                     Some
                       { record with
                         transport_state = Blocked
                       ; dependency_shadows = empty_dependency_shadows
                       ; blocked_prior_state = Some record.transport_state
                       ; blocked_reason = Some Authoritative_mismatch
                       ; same_id_retry_eligible = false
                       ; acceptance_barrier = None
                       }
                   else if
                     List.exists (fun (blocked, _) -> blocked == record) blocked_stale
                   then
                     Some
                       { record with
                         transport_state = Blocked
                       ; dependency_shadows = empty_dependency_shadows
                       ; blocked_prior_state = Some record.transport_state
                       ; blocked_reason = Some Stale_barrier
                       ; same_id_retry_eligible = false
                       ; acceptance_barrier = None
                       }
                   else (
                     let record_with_origin_evidence () =
                       match
                         List.find_opt
                           (fun (id, _) -> Graph.Uuid.equal id record.mutation_id)
                           prepared.validated_origins
                       with
                       | None -> record
                       | Some (_, cursor) ->
                         { record with observed_origin_cursor = Some cursor }
                     in
                     match
                       List.find_opt
                         (fun (id, _, _) -> Graph.Uuid.equal id record.mutation_id)
                         prepared.stale_updates
                     with
                     | None -> Some (record_with_origin_evidence ())
                     | Some (_, earliest, conflicts) ->
                       Some
                         { (record_with_origin_evidence ()) with
                           stale_earliest_conflict_cursor = earliest
                         ; stale_conflicts = conflicts
                         }))
                database.outbox
            in
            let candidate_outbox, stale_executed, stale_batches =
              settle_stale_records
                ~checkpoint:through
                ~origins:prepared.validated_origins
                candidate_outbox
            in
            let resolved_records = resolved_records @ stale_executed in
            let candidate_outbox, replanned_queued, no_change_queued, blocked_queued =
              replan_queued_ordinary database authoritative_after candidate_outbox
            in
            let receipt_revision = projection_revision database.projection in
            let candidate_receipts =
              List.fold_left
                (fun receipts (record : outbox_record) ->
                   let commit =
                     { Types.mutation_id = record.mutation_id
                     ; status =
                         (if
                            List.exists (fun (stale, _) -> stale == record) resolved_stale
                          then No_change
                          else Applied)
                     ; generation = database.generation
                     ; before_projection_revision = receipt_revision
                     ; after_projection_revision = receipt_revision
                     ; logical_change_summary = No_logical_change
                     }
                   in
                   (record.mutation_id, record.fingerprint, Commit_receipt commit)
                   :: List.filter
                        (fun (candidate, _, _) ->
                           not (Graph.Uuid.equal candidate record.mutation_id))
                        receipts)
                database.receipts
                resolved_records
            in
            let candidate_receipts =
              List.fold_left
                (fun receipts ((record : outbox_record), conflicts) ->
                   ( record.mutation_id
                   , record.fingerprint
                   , Remote_won_entry
                       (remote_won_before_submission ~conflict_kinds:conflicts record) )
                   :: List.filter
                        (fun (candidate, _, _) ->
                           not (Graph.Uuid.equal candidate record.mutation_id))
                        receipts)
                candidate_receipts
                remote_won_queued
            in
            let candidate_receipts =
              List.fold_left
                (fun receipts (record, batch_id, cursor, conflicts) ->
                   ( record.mutation_id
                   , record.fingerprint
                   , Remote_won_entry
                       (remote_won_proven_unexecuted
                          ~conflict_kinds:conflicts
                          record
                          ~batch_id
                          ~earliest_conflict_cursor:cursor) )
                   :: List.filter
                        (fun (candidate, _, _) ->
                           not (Graph.Uuid.equal candidate record.mutation_id))
                        receipts)
                candidate_receipts
                remote_won_submitted
            in
            let candidate_receipts =
              List.fold_left
                (fun receipts
                  (record, batch_id, earliest, rejection_through, conflicts) ->
                   ( record.mutation_id
                   , record.fingerprint
                   , Remote_won_entry
                       (remote_won_proven_unexecuted
                          ~rejection_through
                          ~conflict_kinds:conflicts
                          record
                          ~batch_id
                          ~earliest_conflict_cursor:earliest) )
                   :: List.filter
                        (fun (candidate, _, _) ->
                           not (Graph.Uuid.equal candidate record.mutation_id))
                        receipts)
                candidate_receipts
                stale_remote_won
            in
            let candidate_receipts =
              List.fold_left
                (fun receipts (record : outbox_record) ->
                   let commit =
                     { Types.mutation_id = record.mutation_id
                     ; status = No_change
                     ; generation = database.generation
                     ; before_projection_revision = receipt_revision
                     ; after_projection_revision = receipt_revision
                     ; logical_change_summary = No_logical_change
                     }
                   in
                   (record.mutation_id, record.fingerprint, Commit_receipt commit)
                   :: List.filter
                        (fun (candidate, _, _) ->
                           not (Graph.Uuid.equal candidate record.mutation_id))
                        receipts)
                candidate_receipts
                no_change_queued
            in
            let terminal_receipts =
              List.map
                (fun (record : outbox_record) ->
                   let receipt =
                     if List.exists (fun (stale, _) -> stale == record) resolved_stale
                     then
                       Types.No_change_receipt
                         { mutation_id = record.mutation_id
                         ; fingerprint = typed_mutation_fingerprint record.fingerprint
                         }
                     else
                       Applied_receipt
                         { mutation_id = record.mutation_id
                         ; fingerprint = typed_mutation_fingerprint record.fingerprint
                         }
                   in
                   Types.{ receipt; transport_disposition = Clear_transport_owner })
                resolved_records
            in
            let terminal_receipts =
              terminal_receipts
              @ List.map
                  (fun ((record : outbox_record), conflicts) ->
                     Types.
                       { receipt =
                           Remote_won_receipt
                             (remote_won_before_submission
                                ~conflict_kinds:conflicts
                                record)
                       ; transport_disposition = No_transport_owner
                       })
                  remote_won_queued
            in
            let terminal_receipts =
              terminal_receipts
              @ List.map
                  (fun (record, batch_id, cursor, conflicts) ->
                     Types.
                       { receipt =
                           Remote_won_receipt
                             (remote_won_proven_unexecuted
                                ~conflict_kinds:conflicts
                                record
                                ~batch_id
                                ~earliest_conflict_cursor:cursor)
                       ; transport_disposition =
                           Retain_terminal_owner_until_response batch_id
                       })
                  remote_won_submitted
            in
            let terminal_receipts =
              terminal_receipts
              @ List.map
                  (fun (record, batch_id, earliest, rejection_through, conflicts) ->
                     Types.
                       { receipt =
                           Remote_won_receipt
                             (remote_won_proven_unexecuted
                                ~rejection_through
                                ~conflict_kinds:conflicts
                                record
                                ~batch_id
                                ~earliest_conflict_cursor:earliest)
                       ; transport_disposition = Clear_transport_owner
                       })
                  stale_remote_won
            in
            let terminal_receipts =
              terminal_receipts
              @ List.map
                  (fun (record : outbox_record) ->
                     Types.
                       { receipt =
                           No_change_receipt
                             { mutation_id = record.mutation_id
                             ; fingerprint = typed_mutation_fingerprint record.fingerprint
                             }
                       ; transport_disposition = No_transport_owner
                       })
                  no_change_queued
            in
            let terminal_batches =
              stale_batches
              @ List.map
                  (fun (record, batch_id, _cursor, _conflicts) ->
                     { terminal_batch_id = batch_id
                     ; terminal_outcome =
                         Terminal_proven_unexecuted
                           { mutation_id = record.mutation_id
                           ; fingerprint = record.fingerprint
                           }
                     })
                  remote_won_submitted
              @ List.map
                  (fun (record, batch_id, _, _, _) ->
                     { terminal_batch_id = batch_id
                     ; terminal_outcome =
                         Terminal_proven_unexecuted
                           { mutation_id = record.mutation_id
                           ; fingerprint = record.fingerprint
                           }
                     })
                  stale_remote_won
              @ List.map
                  (fun (record, batch_id) ->
                     { terminal_batch_id = batch_id
                     ; terminal_outcome =
                         Terminal_proven_unexecuted
                           { mutation_id = record.mutation_id
                           ; fingerprint = record.fingerprint
                           }
                     })
                  (resolved_stale @ blocked_stale)
            in
            let checksum =
              Types.authoritative_batch_checksum preparation.authoritative_batch
              |> Option.map Types.Checksum.to_string
              |> Option.map Transition.checksum_payload
              |> Option.value ~default:database.checkpoint_metadata.checksum
            in
            let metadata =
              Logseq_db_types.Sync_checkpoint.create
                ~graph_id:database.graph_uuid
                ~schema:database.schema
                ~applied_server_t:through
                ~checksum
              |> Result.get_ok
            in
            let outbox_delta, durable_outbox =
              outbox_write_set
                database
                ~revision:(database.sync_revision + 1)
                candidate_outbox
            in
            let receipts =
              List.filter_map Persistence_receipt_v1.encode_mutation candidate_receipts
            in
            (match
               Storage_session.commit_staged_with_sync_metadata_outbox_and_receipts
                 ~outbox_delta
                 writer
                 staged
                 metadata
                 []
                 receipts
                 (List.map Persistence_receipt_v1.encode_terminal_batch terminal_batches)
             with
             | Error error ->
               ( None
               , Error
                   (Types.Authoritative_commit_persistence_failed
                      (storage_session_error error)) )
             | Ok () ->
               database.durable_outbox <- durable_outbox;
               database.durable_sync_revision <- database.sync_revision + 1;
               preparation.authoritative_state <- Authoritative_consumed;
               checkpoint_before := Some database.checkpoint;
               let before_projection = database.projection in
               let before_snapshot = snapshot_of_database database in
               (match replay_authoritative database prepared with
                | Error message ->
                  database.closed <- true;
                  None, Error (Types.Authoritative_commit_fatal_state message)
                | Ok () ->
                  database.outbox <- candidate_outbox;
                  database.receipts <- [];
                  refresh_queryable_outbox database;
                  let candidate_projection = before_projection + 1 in
                  let after_snapshot =
                    snapshot_for_sources database authoritative_after candidate_outbox
                  in
                  let transitioned_records =
                    resolved_records
                    @ List.map fst remote_won_queued
                    @ List.map (fun (record, _, _, _) -> record) remote_won_submitted
                    @ List.map (fun (record, _, _, _, _) -> record) stale_remote_won
                    @ List.map fst blocked_stale
                    @ mismatched_accepted
                    @ no_change_queued
                    @ blocked_queued
                    @ replanned_queued
                  in
                  let block_uuids, page_uuids, structure_interests, fanout_overflow =
                    logical_change_footprint
                      ~before:before_snapshot
                      ~after:after_snapshot
                      ~authoritative_before
                      ~authoritative_after
                      ~transaction_data:prepared.authoritative_expected_tx_data
                      ~outbox_effects:
                        (List.map
                           (fun (record : outbox_record) -> record.effect_footprint)
                           transitioned_records)
                  in
                  let changed =
                    fanout_overflow
                    || block_uuids <> []
                    || page_uuids <> []
                    || structure_interests <> []
                  in
                  database.projection
                  <- (if changed then candidate_projection else before_projection);
                  database.checkpoint <- through;
                  database.checkpoint_metadata <- metadata;
                  database.sync_revision <- database.sync_revision + 1;
                  let before_revision = projection_revision before_projection in
                  let after_revision = projection_revision database.projection in
                  let logical_change_summary =
                    if fanout_overflow
                    then Types.Logical_resync_required Change_limit_exceeded
                    else if changed
                    then
                      bounded_logical_summary
                        database
                        ~block_uuids
                        ~page_uuids
                        ~structure_interests
                    else No_logical_change
                  in
                  let change =
                    Change_dispatcher.event
                      ~generation:database.generation
                      ~before_revision
                      ~after_revision
                      logical_change_summary
                  in
                  ( change
                  , Ok
                      { Types.generation = database.generation
                      ; before_projection_revision = before_revision
                      ; after_projection_revision = after_revision
                      ; checkpoint = through
                      ; sync_token = sync_token database.sync_revision
                      ; terminal_receipts
                      ; replanned_queued_ids =
                          List.map
                            (fun (record : outbox_record) -> record.mutation_id)
                            replanned_queued
                      ; blocked_ids =
                          List.map
                            (fun (record : outbox_record) -> record.mutation_id)
                            mismatched_accepted
                          @ List.map (fun (record, _) -> record.mutation_id) blocked_stale
                          @ List.map
                              (fun (record : outbox_record) -> record.mutation_id)
                              blocked_queued
                      ; logical_change_summary
                      } )))))
    in
    change, outcome) in
  (match outcome, !checkpoint_before with
   | Ok commit, Some before -> report_timeline_commit database.graph_uuid before commit
   | _ -> ());
  outcome
;;

let apply_authoritative database preparation ~decrypted =
  match prepare_authoritative_candidate preparation ~decrypted with
  | Error error -> Error error
  | Ok (`Deferred reason) -> Ok (Authoritative_deferred reason)
  | Ok (`Candidate candidate) ->
    Result.map
      (fun commit -> Authoritative_applied commit)
      (commit_authoritative_candidate database candidate)
;;

type asset_page =
  { assets : Logseq_db_types.Asset_descriptor.t list
  ; next_cursor : Graph.Cursor.t option
  }

let get_asset_descriptors snapshot uuids =
  with_snapshot_read snapshot (fun snapshot ->
    if List.length uuids > 200
    then Error Types.Read_limit_exceeded
    else (
      let rec read acc = function
        | [] -> Ok (List.rev acc)
        | uuid :: rest ->
          Result.bind (asset_descriptor_at snapshot uuid) (function
            | None -> read acc rest
            | Some descriptor -> read (descriptor :: acc) rest)
      in
      read [] uuids))
;;

type asset_frame =
  | Asset_reference of Graph.Uuid.t
  | Asset_node of Graph.Uuid.t * int
  | Asset_attributes of Graph.Uuid.t * string * int
  | Asset_children of Graph.Uuid.t * int * int
  | Asset_local_children of Graph.Uuid.t * int * int
[@@deriving yojson]

type asset_cursor_wire =
  { version : string
  ; roots : string
  ; frames : asset_frame list
  }
[@@deriving yojson]

let get_assets_under_roots snapshot ~recursive ~roots ~limit ~cursor =
  with_snapshot_read snapshot (fun snapshot ->
    let exception Read_error of Types.read_error in
    let require = function
      | Ok value -> value
      | Error error -> raise (Read_error error)
    in
    let invalid message = raise (Read_error (Types.Invalid_read_request message)) in
    try
      if (not (valid_page_limit limit)) || List.length roots > 64
      then invalid "Invalid asset query bounds";
      let version = state_digest snapshot.version
      and roots_key = state_digest (recursive, roots) in
      let validate_frame = function
        | Asset_reference _ as frame -> frame
        | Asset_node (_, depth) as frame
          when depth >= 0 && depth <= 256 && (recursive || depth = 0) -> frame
        | Asset_attributes (_, attribute, after) as frame
          when String.length attribute <= 1024 && after >= -1 && after < max_int -> frame
        | Asset_children (_, depth, after) as frame
          when recursive && depth >= 0 && depth <= 256 && after >= 0 && after < max_int ->
          frame
        | Asset_local_children (_, depth, after) as frame
          when recursive && depth >= 0 && depth <= 256 && after >= 0 -> frame
        | _ -> invalid "Invalid asset cursor frame"
      in
      let frames =
        match cursor with
        | None -> List.map (fun uuid -> Asset_node (uuid, 0)) roots
        | Some cursor ->
          let source = Graph.Cursor.to_string cursor in
          if String.length source > 16384 then invalid "Oversized asset cursor";
          let json =
            try Yojson.Safe.from_string source with
            | Yojson.Json_error _ -> invalid "Invalid asset cursor JSON"
          in
          (match Logseq_db_types.Json_codec.decode asset_cursor_wire_of_yojson json with
           | Ok cursor ->
             if cursor.version <> version then raise (Read_error Types.Stale_read_cursor);
             if cursor.roots <> roots_key then invalid "Asset cursor roots changed";
             if List.length cursor.frames > 1024
             then invalid "Oversized asset cursor stack";
             List.map validate_frame cursor.frames
           | Error _ -> invalid "Unsupported or invalid asset cursor")
      in
      let database = Option.get snapshot.authoritative_database in
      let tree_cache =
        { hydration = hydration_cache ~index_idents:false database
        ; entities = Hashtbl.create 16
        ; fields = Hashtbl.create 16
        ; authoritative_candidates = Hashtbl.create 16
        ; logical_candidates = Hashtbl.create 16
        }
      in
      let rec live seen uuid =
        if List.length seen >= 256 then raise (Read_error Types.Read_limit_exceeded);
        if List.exists (Graph.Uuid.equal uuid) seen
        then raise (Read_error (Types.Fatal_read_state "Cyclic asset root ancestry"));
        if block_is_tombstoned snapshot uuid
        then false
        else (
          let entity = entity_of_uuid database uuid in
          if
            Option.bind entity (fun e -> one database e "logseq.property/deleted-at")
            <> None
          then false
          else (
            match logical_tree_candidate snapshot tree_cache uuid with
            | Some candidate -> live (uuid :: seen) candidate.tree_parent
            | None ->
              (match logical_page_at ~cache:tree_cache.hydration snapshot uuid with
               | Some { page; _ } -> not page.recycled
               | None -> Option.is_some entity)))
      in
      let peek sequence =
        match sequence () with
        | Seq.Nil -> None
        | Seq.Cons (value, _) -> Some value
      in
      let descriptor_for_entity entity =
        match uuid_of_entity database entity with
        | None -> None
        | Some uuid -> require (asset_descriptor_at snapshot uuid)
      in
      let overrides uuid attribute =
        let effects =
          Uuid_map.find_opt
            (Graph.Uuid.to_string uuid)
            (Option.get snapshot.block_effects)
          |> Option.value ~default:Rrbvec.empty
        in
        Rrbvec.fold_left
          (fun refs (record : outbox_record) ->
             if not (record_is_logically_active record)
             then refs
             else (
               match record.mutation with
               | Types.Insert_blocks { parent; tree; asset = Some metadata; _ }
                 when Graph.Uuid.equal parent uuid
                      && attribute = "logseq.property/asset"
                      && Option.is_some metadata.replace_reference -> Some [ tree.uuid ]
               | Types.Set_asset_reference { block; asset; _ }
                 when Graph.Uuid.equal block uuid && attribute = "logseq.property/asset"
                 -> Some [ asset ]
               | _ ->
                 (match record.delete_artifacts with
                  | None -> refs
                  | Some artifacts ->
                    if attribute = "block/refs"
                    then (
                      match
                        List.find_opt
                          (fun patch -> Graph.Uuid.equal patch.block_uuid uuid)
                          artifacts.block_patches
                      with
                      | Some patch -> Some patch.refs
                      | None -> refs)
                    else (
                      match
                        List.find_opt
                          (fun patch ->
                             Graph.Uuid.equal patch.holder_uuid uuid
                             && patch.property_ident = attribute)
                          artifacts.property_patches
                      with
                      | Some patch -> Some [ patch.replacement_uuid ]
                      | None -> refs))))
          None
          effects
      in
      let admitted_attribute attribute =
        attribute = "block/refs"
        ||
        match tree_cache.hydration.property_class with
        | None -> false
        | Some property_class ->
          Option.is_some
            (property_definition_with_class database property_class attribute)
      in
      let rec walk work remaining found frames =
        if List.length frames > 1024 then raise (Read_error Types.Read_limit_exceeded);
        if work = 0 || remaining = 0
        then found, frames
        else (
          let emit item rest =
            match item with
            | Some item
              when not
                     (List.exists
                        (fun old ->
                           Graph.Uuid.equal
                             old.Asset_descriptor.uuid
                             item.Asset_descriptor.uuid)
                        found) -> walk (work - 1) (remaining - 1) (item :: found) rest
            | None | Some _ -> walk (work - 1) remaining found rest
          in
          match frames with
          | [] -> found, []
          | Asset_reference uuid :: rest ->
            emit (require (asset_descriptor_at snapshot uuid)) rest
          | Asset_node (uuid, depth) :: rest ->
            if not (live [] uuid)
            then walk (work - 1) remaining found rest
            else
              emit
                (require (asset_descriptor_at snapshot uuid))
                ((overrides uuid "logseq.property/asset"
                  |> Option.value ~default:[]
                  |> List.map (fun target -> Asset_reference target))
                 @ (Asset_attributes (uuid, "", -1)
                    ::
                    (if recursive then Asset_children (uuid, depth, 0) :: rest else rest)
                   ))
          | Asset_attributes (uuid, attribute, after) :: rest ->
            (match entity_of_uuid database uuid with
             | None -> walk (work - 1) remaining found rest
             | Some entity ->
               if after = -1
               then (
                 match
                   peek
                     (Datascript.seek_datoms
                        database
                        Datascript.Eavt
                        ~e:entity
                        ~a:attribute
                        ())
                 with
                 | Some d when d.e = entity ->
                   let next =
                     if
                       admitted_attribute d.a
                       && not
                            (d.a = "logseq.property/asset"
                             && Option.is_some (overrides uuid d.a))
                     then Asset_attributes (uuid, d.a, 0)
                     else Asset_attributes (uuid, d.a ^ "\000", -1)
                   in
                   walk (work - 1) remaining found (next :: rest)
                 | _ -> walk (work - 1) remaining found rest)
               else (
                 let next =
                   match overrides uuid attribute with
                   | Some refs ->
                     refs
                     |> List.filter_map (entity_of_uuid database)
                     |> List.sort_uniq Int.compare
                     |> List.find_opt (fun target -> target > after)
                   | None ->
                     (match
                        peek
                          (Datascript.seek_datoms
                             database
                             Datascript.Eavt
                             ~e:entity
                             ~a:attribute
                             ~v:(Datascript.Ref (after + 1))
                             ())
                      with
                      | Some { e; a; v = Ref target; _ } when e = entity && a = attribute
                        -> Some target
                      | _ -> None)
                 in
                 match next with
                 | None ->
                   walk
                     (work - 1)
                     remaining
                     found
                     (Asset_attributes (uuid, attribute ^ "\000", -1) :: rest)
                 | Some target ->
                   emit
                     (descriptor_for_entity target)
                     (Asset_attributes (uuid, attribute, target) :: rest)))
          | Asset_children (uuid, depth, after) :: rest ->
            let next =
              Option.bind (entity_of_uuid database uuid) (fun parent ->
                match
                  peek
                    (Datascript.seek_datoms
                       database
                       Datascript.Avet
                       ~a:"block/parent"
                       ~v:(Datascript.Ref parent)
                       ~e:(after + 1)
                       ())
                with
                | Some { e; a = "block/parent"; v = Ref actual; _ } when actual = parent
                  -> Some e
                | _ -> None)
            in
            (match next with
             | None ->
               walk
                 (work - 1)
                 remaining
                 found
                 (Asset_local_children (uuid, depth, 0) :: rest)
             | Some entity ->
               let rest = Asset_children (uuid, depth, entity) :: rest in
               (match uuid_of_entity database entity with
                | None -> walk (work - 1) remaining found rest
                | Some child ->
                  if depth >= 256 then raise (Read_error Types.Read_limit_exceeded);
                  walk (work - 1) remaining found (Asset_node (child, depth + 1) :: rest)))
          | Asset_local_children (uuid, depth, offset) :: rest ->
            (match
               List.nth_opt
                 (local_child_facts ~cache:tree_cache.hydration snapshot uuid)
                 offset
             with
             | None -> walk (work - 1) remaining found rest
             | Some (_, child) ->
               if depth >= 256 then raise (Read_error Types.Read_limit_exceeded);
               walk
                 (work - 1)
                 remaining
                 found
                 (Asset_node (child, depth + 1)
                  :: Asset_local_children (uuid, depth, offset + 1)
                  :: rest)))
      in
      let assets, remaining = walk (limit * 32) limit [] frames in
      let next_cursor =
        match remaining with
        | [] -> None
        | frames ->
          let source =
            asset_cursor_wire_to_yojson { version; roots = roots_key; frames }
            |> Yojson.Safe.to_string
          in
          if String.length source > 16384
          then raise (Read_error Types.Read_limit_exceeded);
          Some (token Graph.Cursor.of_string source)
      in
      let result = { assets = List.rev assets; next_cursor } in
      if
        String.length (Marshal.to_string result [])
        > snapshot.owner.dependencies.limits.response_budget_bytes
      then Error Types.Read_limit_exceeded
      else Ok result
    with
    | Read_error error -> Error error)
;;

let publish_asset_metadata database ~expected ~mutation_id ~asset ~version =
  commit_local
    database
    ~expected
    (Types.Publish_asset { mutation_id; block = asset; version })
;;

let inspect_local_mutation database mutation =
  Eio.Mutex.use_rw ~protect:true database.lock (fun () ->
    if database.closed
    then Error Types.Local_database_closed
    else
      existing_mutation database (mutation_id mutation) (fingerprint mutation))
;;

let set_asset_reference database ~expected ~mutation_id ~block ~previous ~asset =
  commit_local
    database
    ~expected
    (Types.Set_asset_reference { mutation_id; block; previous; asset })
;;
