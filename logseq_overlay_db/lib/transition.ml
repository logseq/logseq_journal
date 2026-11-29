module Graph = Logseq_db_types.Graph_types
module Cursor = Types.Server_cursor

type member =
  { id : Graph.Uuid.t
  ; sequence : int
  ; transport : Types.transport_state
  ; operation : Types.outliner_operation
  ; plaintext_bytes : int
  ; has_protected_wire : bool
  ; baseline : Types.server_cursor option
  ; ordinal : int option
  ; count : int option
  ; observed_origin : Types.server_cursor option
  ; requires : Graph.Uuid.t list
  ; introduces : Graph.Uuid.t list
  }

type terminal =
  | Terminal_stale of
      { through : Types.server_cursor
      ; executed_through : Types.server_cursor option
      }
  | Terminal_accepted of Types.acceptance_barrier
  | Terminal_proven_unexecuted

type target =
  | Submission of member list
  | Existing_batch of
      { id : Types.submission_batch_id
      ; members : member list
      ; terminal : (terminal option, string) result
      }

type config =
  { checkpoint : Types.server_cursor
  ; checkpoint_checksum : string
  ; maximum_wire_bytes : int
  ; revision : int
  }

type acceptance_position =
  | Awaiting_authoritative
  | Covered of { superseded : bool }

type plan =
  | Submit of Graph.Uuid.t list
  | Retry of Types.submission_batch_id
  | Accept of Types.submission_batch_id * Types.acceptance_barrier * acceptance_position
  | Reject_stale of
      { batch_id : Types.submission_batch_id
      ; through : Types.server_cursor
      ; covered : bool
      }
  | Reject_definitive of
      { batch_id : Types.submission_batch_id
      ; accepted : Graph.Uuid.t list
      ; blocked : Graph.Uuid.t list
      ; resend : Graph.Uuid.t list
      }
  | Duplicate

type instruction =
  | Capture_evidence
  | Check_dependencies
  | Apply of plan
  | Deny of Types.outbox_transition_error
  | Validate_commit
  | Write
  | Complete_duplicate
  | Publish_commit
  | Roll_back of Types.outbox_transition_error

type dependency_candidate =
  { mutation_id : Graph.Uuid.t
  ; owner_sequence : int
  ; introduced : Graph.Uuid.t list Lazy.t
  }

type dependency_evidence =
  { required : Graph.Uuid.t list Lazy.t list
  ; candidates : dependency_candidate Seq.t
  }

type input_event =
  | Begin of
      { request : Types.outbox_transition
      ; database_closed : bool
      ; token_matches : bool
      }
  | Captured of target
  | Dependencies_observed of dependency_evidence
  | Commit_requested of
      { owner_matches : bool
      ; database_closed : bool
      }
  | Commit_checked of
      { revision : int
      ; validation : (unit, Types.outbox_transition_error) result
      }
  | Persistence_finished of (unit, string) result

type prepared =
  { revision : int
  ; duplicate : bool
  }

type state =
  | Awaiting_request of config
  | Awaiting_evidence of config * Types.outbox_transition
  | Awaiting_dependencies of config * member list
  | Prepared of prepared
  | Validating of prepared
  | Writing
  | Consumed
  | Denied

let invalid message = Deny (Types.Outbox_transition_invalid message)
let uuid_member id ids = List.exists (Graph.Uuid.equal id) ids
let same_batch = Types.Submission_batch_id.equal
let member_ids = List.map (fun (member : member) -> member.id)
let covered checkpoint through = Cursor.compare through checkpoint <= 0

(* Submission ordinals are small local offsets. Never narrow server progress to int. *)
let advance_cursor cursor count =
  let value = Cursor.to_int64 cursor in
  let count = Int64.of_int count in
  if count < 0L || value > Int64.sub Int64.max_int count
  then Error "server cursor interval overflows int64"
  else
    Cursor.of_int64 (Int64.add value count)
    |> Result.map_error (fun `Negative_cursor -> "negative server cursor interval")
;;

let expected_origin_cursor ~baseline ~ordinal ~count =
  match baseline, ordinal, count with
  | Some t_before, Some ordinal, Some count when ordinal >= 0 && ordinal < count ->
    advance_cursor t_before (ordinal + 1)
  | _ -> Error "own transaction omitted its frozen submission interval"
;;

let checksum_payload value =
  let prefix = "checksum:v1:" in
  if String.starts_with ~prefix value
  then String.sub value (String.length prefix) (String.length value - String.length prefix)
  else value
;;

let acceptance_barriers_equal
      (left : Types.acceptance_barrier)
      (right : Types.acceptance_barrier)
  =
  Cursor.equal left.through right.through
  && Types.Checksum.equal left.checksum right.checksum
;;

let uuid_lists_equal left right =
  List.length left = List.length right && List.for_all2 Graph.Uuid.equal left right
;;

let rec ordered_after previous (members : member list) =
  match members with
  | [] -> true
  | member :: rest -> member.sequence > previous && ordered_after member.sequence rest
;;

let validate_submission_request ids =
  if ids = []
  then Error "empty submit group"
  else (
    let seen = Hashtbl.create (List.length ids) in
    if
      List.exists
        (fun id ->
           let key = Graph.Uuid.to_string id in
           if Hashtbl.mem seen key
           then true
           else (
             Hashtbl.add seen key ();
             false))
        ids
    then Error "duplicate submit member"
    else Ok ())
;;

let validate_submission_members config ids members =
  if not (uuid_lists_equal (member_ids members) ids)
  then Error "submit member is missing"
  else if List.exists (fun member -> member.transport <> Types.Queued) members
  then Error "submit member is not queued"
  else if Result.is_error (advance_cursor config.checkpoint (List.length members))
  then Error "server cursor interval overflows int64"
  else if not (ordered_after 0 members)
  then Error "submit members are reordered"
  else Ok ()
;;

let first_dependency_conflict (members : member list) evidence =
  let key = Graph.Uuid.to_string in
  let selected_ids = Hashtbl.create (List.length members) in
  List.iter (fun (member : member) -> Hashtbl.add selected_ids (key member.id) ()) members;
  let owners = Hashtbl.create 16 in
  let remaining = ref evidence.candidates in
  (* Reuse the scanned prefix for later members. The first introduction of a
     UUID establishes its owner for every subsequent member. *)
  let rec scan_before sequence unresolved =
    if Hashtbl.length unresolved = 0
    then false
    else (
      match !remaining () with
      | Seq.Cons (candidate, rest) when candidate.owner_sequence < sequence ->
        remaining := rest;
        let unselected = not (Hashtbl.mem selected_ids (key candidate.mutation_id)) in
        List.exists
          (fun introduced ->
             let uuid = key introduced in
             if Hashtbl.mem owners uuid
             then false
             else (
               Hashtbl.add owners uuid unselected;
               let was_required = Hashtbl.mem unresolved uuid in
               if was_required then Hashtbl.remove unresolved uuid;
               unselected && was_required))
          (Lazy.force candidate.introduced)
        || scan_before sequence unresolved
      | _ -> false)
  in
  let rec check members requirements =
    match members, requirements with
    | [], [] -> None
    | (member : member) :: rest, required :: remaining_requirements ->
      let unresolved = Hashtbl.create 4 in
      if
        List.exists
          (fun required ->
             let uuid = key required in
             match Hashtbl.find_opt owners uuid with
             | Some unselected -> unselected
             | None ->
               Hashtbl.replace unresolved uuid ();
               false)
          (Lazy.force required)
        || scan_before member.sequence unresolved
      then Some member.id
      else check rest remaining_requirements
    | _ -> invalid_arg "outbox dependency evidence does not match its members"
  in
  check members evidence.required
;;

let submit config members = function
  | Some id -> Deny (Types.Outbox_dependency_ineligible id)
  | None ->
    if
      List.length members > 1
      && List.exists
           (fun member -> member.operation = Types.Delete_blocks_operation)
           members
    then Deny Types.Outbox_delete_requires_singleton
    else if
      List.fold_left (fun total member -> total + member.plaintext_bytes) 0 members
      > config.maximum_wire_bytes
    then Deny Types.Outbox_limit_exceeded
    else Apply (Submit (member_ids members))
;;

let has_submitted_wire member =
  match member.transport with
  | Submitted _ -> true
  | _ -> false
;;

let retry id members =
  if members = []
  then invalid "retry batch is missing"
  else if not (List.for_all has_submitted_wire members)
  then invalid "retry batch is not transport-uncertain"
  else if not (List.for_all (fun member -> member.has_protected_wire) members)
  then invalid "retry batch has no protected bytes"
  else Apply (Retry id)
;;

let validate_acceptance_member position through member =
  Result.bind
    (expected_origin_cursor
       ~baseline:member.baseline
       ~ordinal:member.ordinal
       ~count:member.count)
    (fun expected ->
       if Cursor.compare expected through > 0
       then Error "acceptance barrier precedes its own submission interval"
       else (
         match position, member.observed_origin with
         | Awaiting_authoritative, _ -> Ok ()
         | Covered _, Some cursor when Cursor.equal cursor expected -> Ok ()
         | Covered _, _ -> Error "covered acceptance has no durable origin evidence"))
;;

let accept state id (barrier : Types.acceptance_barrier) members terminal =
  match terminal with
  | Error message -> invalid message
  | Ok (Some (Terminal_stale { through; executed_through })) ->
    (match executed_through with
     | Some executed
       when Cursor.compare executed barrier.through <= 0
            && Cursor.compare barrier.through through <= 0 -> Apply Duplicate
     | _ -> invalid "acceptance contradicts settled Stale evidence")
  | Ok (Some (Terminal_accepted accepted)) ->
    if acceptance_barriers_equal accepted barrier
    then Apply Duplicate
    else invalid "terminal acceptance mismatch"
  | Ok (Some Terminal_proven_unexecuted) ->
    invalid "acceptance contradicts proven conditional non-execution"
  | Ok None when members = [] -> invalid "accept batch is missing"
  | Ok None ->
    let relative_to_checkpoint = Cursor.compare barrier.through state.checkpoint in
    let position =
      if relative_to_checkpoint > 0
      then Awaiting_authoritative
      else Covered { superseded = relative_to_checkpoint < 0 }
    in
    let valid =
      List.fold_left
        (fun result member ->
           Result.bind result (fun () ->
             validate_acceptance_member position barrier.through member))
        (Ok ())
        members
    in
    (match valid with
     | Error message -> invalid message
     | Ok () ->
       if
         relative_to_checkpoint = 0
         && not
              (String.equal
                 (checksum_payload (Types.Checksum.to_string barrier.checksum))
                 (checksum_payload state.checkpoint_checksum))
       then invalid "acceptance checksum mismatch"
       else Apply (Accept (id, barrier, position)))
;;

let is_accepted member =
  match member.transport with
  | Accepted_pending_authoritative _ -> true
  | _ -> false
;;

let pending_stale member =
  match member.transport with
  | Stale_rejected_pending_authoritative { through; _ } -> Some through
  | _ -> None
;;

let advances_frozen_baseline through member =
  Option.exists (fun baseline -> Cursor.compare through baseline > 0) member.baseline
;;

let reject_stale state batch_id through members =
  if not (List.for_all (advances_frozen_baseline through) members)
  then invalid "Stale barrier does not advance the submitted baseline"
  else if List.exists is_accepted members
  then invalid "Stale rejection contradicts acceptance"
  else (
    match List.find_map pending_stale members with
    | Some previous when Cursor.equal previous through -> Apply Duplicate
    | Some _ -> invalid "pending Stale rejection mismatch"
    | None ->
      Apply
        (Reject_stale { batch_id; through; covered = covered state.checkpoint through }))
;;

let reject_definitive batch_id members (partition : Types.rejection_member_partition) =
  let failed = Option.to_list partition.failed_member in
  let actual = partition.accepted_prefix @ failed @ partition.unexecuted_suffix in
  if failed = []
  then invalid "definitive rejection has no failed member"
  else if not (uuid_lists_equal (member_ids members) actual)
  then invalid "rejection members do not form the submitted batch partition"
  else if
    Bool.equal
      (partition.accepted_prefix = [])
      (Option.is_some partition.acceptance_barrier)
  then invalid "accepted prefix and acceptance barrier are inconsistent"
  else (
    let after_prefix = List.drop (List.length partition.accepted_prefix) members in
    match after_prefix with
    | [] -> assert false
    | failed_member :: suffix ->
      let _, blocked, resend =
        List.fold_left
          (fun (unavailable, blocked, resend) member ->
             if List.exists (fun id -> uuid_member id unavailable) member.requires
             then member.introduces @ unavailable, member.id :: blocked, resend
             else unavailable, blocked, member.id :: resend)
          (partition.missing_uuids @ failed_member.introduces, [ failed_member.id ], [])
          suffix
      in
      Apply
        (Reject_definitive
           { batch_id
           ; accepted = partition.accepted_prefix
           ; blocked = List.rev blocked
           ; resend = List.rev resend
           }))
;;

let reject state id (resolution : Types.rejection_resolution) members terminal =
  match terminal with
  | Error message -> invalid message
  | Ok (Some (Terminal_stale { through; _ })) ->
    (match resolution with
     | Stale current when Cursor.equal through current.through -> Apply Duplicate
     | _ -> invalid "terminal Stale rejection mismatch")
  | Ok (Some (Terminal_accepted _)) -> invalid "batch already accepted"
  | Ok (Some Terminal_proven_unexecuted) -> Apply Duplicate
  | Ok None when members = [] -> invalid "reject batch is missing"
  | Ok None ->
    (match resolution with
     | Stale { through } -> reject_stale state id through members
     | Definitive { partition; _ } -> reject_definitive id members partition)
;;

module Machine = struct
  type t = state
  type nonrec input_event = input_event
  type output_instruction = instruction

  type transition =
    { next : t
    ; effects : output_instruction list
    }

  type nonrec config = config
  type init_error = unit

  let initial config = Ok (Awaiting_request config)
  let emit next instruction = { next; effects = [ instruction ] }
  let deny next error = emit next (Deny error)

  let planned (config : config) = function
    | Apply plan as instruction ->
      emit
        (Prepared { revision = config.revision; duplicate = plan = Duplicate })
        instruction
    | instruction -> emit Denied instruction
  ;;

  let step state event =
    match state, event with
    | Awaiting_request config, Begin { request; database_closed; token_matches } ->
      if database_closed
      then deny Denied Types.Outbox_database_closed
      else if not token_matches
      then deny Denied Types.Outbox_sync_token_conflict
      else (
        match request with
        | Types.Submit_group ids ->
          (match validate_submission_request ids with
           | Error message -> emit Denied (invalid message)
           | Ok () -> emit (Awaiting_evidence (config, request)) Capture_evidence)
        | _ -> emit (Awaiting_evidence (config, request)) Capture_evidence)
    | Awaiting_evidence (config, Submit_group ids), Captured (Submission members) ->
      (match validate_submission_members config ids members with
       | Error message -> emit Denied (invalid message)
       | Ok () -> emit (Awaiting_dependencies (config, members)) Check_dependencies)
    | Awaiting_evidence (config, request), Captured target ->
      (match target, request with
       | Existing_batch { id; members; _ }, Retry_group batch_id
         when same_batch id batch_id -> planned config (retry id members)
       | Existing_batch { id; members; terminal }, Accept_group { batch_id; barrier }
         when same_batch id batch_id ->
         planned config (accept config id barrier members terminal)
       | Existing_batch { id; members; terminal }, Reject_group { batch_id; resolution }
         when same_batch id batch_id ->
         planned config (reject config id resolution members terminal)
       | _ -> emit Denied (invalid "outbox request does not match its captured target"))
    | Awaiting_dependencies (config, members), Dependencies_observed evidence ->
      planned config (submit config members (first_dependency_conflict members evidence))
    | ( (Prepared _ | Writing | Consumed)
      , Commit_requested { owner_matches; database_closed } ) ->
      if not owner_matches
      then deny state Types.Outbox_commit_generation_invalidated
      else if database_closed
      then deny state Types.Outbox_commit_database_closed
      else (
        match state with
        | Prepared prepared -> emit (Validating prepared) Validate_commit
        | _ -> deny state Types.Outbox_preparation_consumed)
    | Validating prepared, Commit_checked { revision; validation } ->
      (match validation with
       | Error error -> deny (Prepared prepared) error
       | Ok () when revision <> prepared.revision ->
         deny (Prepared prepared) Types.Outbox_commit_token_conflict
       | Ok () ->
         if prepared.duplicate
         then emit Consumed Complete_duplicate
         else emit Writing Write)
    | Writing, Persistence_finished result ->
      (match result with
       | Ok () -> emit Consumed Publish_commit
       | Error message ->
         emit Consumed (Roll_back (Types.Outbox_commit_persistence_failed message)))
    | _ -> { next = state; effects = [] }
  ;;

  let show_request = function
    | Types.Submit_group ids ->
      "submit [" ^ String.concat ", " (List.map Graph.Uuid.to_string ids) ^ "]"
    | Retry_group id -> "retry " ^ Types.Submission_batch_id.to_string id
    | Accept_group { batch_id; barrier } ->
      Printf.sprintf
        "accept %s through %Ld"
        (Types.Submission_batch_id.to_string batch_id)
        (Cursor.to_int64 barrier.through)
    | Reject_group { batch_id; resolution = Stale { through } } ->
      Printf.sprintf
        "reject Stale %s through %Ld"
        (Types.Submission_batch_id.to_string batch_id)
        (Cursor.to_int64 through)
    | Reject_group { batch_id; resolution = Definitive _ } ->
      "reject definitive " ^ Types.Submission_batch_id.to_string batch_id
  ;;

  let show_input_event = function
    | Begin { request; database_closed; token_matches } ->
      Printf.sprintf
        "begin %s (closed=%b, current=%b)"
        (show_request request)
        database_closed
        token_matches
    | Captured (Submission _) -> "captured submission"
    | Captured (Existing_batch _) -> "captured batch"
    | Dependencies_observed _ -> "observed submission dependencies"
    | Commit_requested { owner_matches; database_closed } ->
      Printf.sprintf
        "commit requested (owner=%b, closed=%b)"
        owner_matches
        database_closed
    | Commit_checked { revision; validation } ->
      Printf.sprintf
        "commit checked at revision %d (valid=%b)"
        revision
        (Result.is_ok validation)
    | Persistence_finished (Ok ()) -> "persistence succeeded"
    | Persistence_finished (Error message) -> "persistence failed: " ^ message
  ;;

  let show = function
    | Awaiting_request _ -> "awaiting request"
    | Awaiting_evidence (_, request) -> "awaiting evidence for " ^ show_request request
    | Awaiting_dependencies _ -> "awaiting dependencies"
    | Prepared { revision; _ } -> Printf.sprintf "prepared at revision %d" revision
    | Validating { revision; _ } ->
      Printf.sprintf "validating preparation at revision %d" revision
    | Writing -> "writing"
    | Consumed -> "consumed"
    | Denied -> "denied"
  ;;
end

module Test = struct
  include Machine

  let matches request target =
    match request, target with
    | Types.Submit_group _, Submission _ -> true
    | ( ( Retry_group batch_id
        | Accept_group { batch_id; _ }
        | Reject_group { batch_id; _ } )
      , Existing_batch { id; _ } ) -> same_batch id batch_id
    | _ -> false
  ;;

  let precond state (event : input_event) =
    match state, event with
    | Awaiting_request _, Begin _
    | Denied, Commit_requested _
    | (Prepared _ | Writing | Consumed), Commit_requested _
    | Validating _, Commit_checked _
    | Writing, Persistence_finished _ -> true
    | Awaiting_evidence (_, request), Captured target -> matches request target
    | Awaiting_dependencies (_, members), Dependencies_observed { required; _ } ->
      List.length members = List.length required
    | _ -> false
  ;;

  let submit_contract state members dependency instruction =
    let includes_delete =
      List.exists (fun member -> member.operation = Types.Delete_blocks_operation) members
    in
    let count = List.length members in
    let bytes =
      List.fold_left (fun sum member -> sum + member.plaintext_bytes) 0 members
    in
    match dependency, instruction with
    | Some id, Deny (Outbox_dependency_ineligible rejected) ->
      Graph.Uuid.equal id rejected
    | None, Apply (Submit sent) ->
      uuid_lists_equal (member_ids members) sent
      && ((not includes_delete) || count = 1)
      && bytes <= state.maximum_wire_bytes
    | None, Deny Outbox_delete_requires_singleton -> includes_delete && count > 1
    | None, Deny Outbox_limit_exceeded ->
      ((not includes_delete) || count = 1) && bytes > state.maximum_wire_bytes
    | _ -> false
  ;;

  let earliest_dependency_conflict (members : member list) evidence =
    let ids = member_ids members in
    List.combine members evidence.required
    |> List.find_map (fun ((member : member), required) ->
      let is_ineligible uuid =
        (* The reference contract checks one requirement at a time. *)
        evidence.candidates
        |> Seq.take_while (fun candidate -> candidate.owner_sequence < member.sequence)
        |> Seq.find (fun candidate -> uuid_member uuid (Lazy.force candidate.introduced))
        |> Option.exists (fun candidate -> not (uuid_member candidate.mutation_id ids))
      in
      if List.exists is_ineligible (Lazy.force required) then Some member.id else None)
  ;;

  let proves_acceptance checkpoint (barrier : Types.acceptance_barrier) member =
    match member.baseline, member.ordinal, member.count with
    | Some baseline, Some ordinal, Some count ->
      let distance cursor =
        Int64.sub (Cursor.to_int64 cursor) (Cursor.to_int64 baseline)
      in
      let offset = Int64.succ (Int64.of_int ordinal) in
      ordinal >= 0
      && ordinal < count
      && distance barrier.through >= offset
      && (Cursor.compare barrier.through checkpoint > 0
          || Option.exists (fun origin -> distance origin = offset) member.observed_origin
         )
    | _ -> false
  ;;

  let current_checksum_matches state (barrier : Types.acceptance_barrier) =
    let token = Types.Checksum.to_string barrier.checksum in
    token = state.checkpoint_checksum
    || token = "checksum:v1:" ^ state.checkpoint_checksum
  ;;

  let accepts_live_batch state barrier members =
    members <> []
    && List.for_all (proves_acceptance state.checkpoint barrier) members
    && ((not (Cursor.equal barrier.Types.through state.checkpoint))
        || current_checksum_matches state barrier)
  ;;

  let definite_contract
        id
        members
        (partition : Types.rejection_member_partition)
        instruction
    =
    let suffix = partition.unexecuted_suffix in
    let failed = Option.to_list partition.failed_member in
    let valid =
      failed <> []
      && member_ids members = partition.accepted_prefix @ failed @ suffix
      && partition.accepted_prefix <> [] = Option.is_some partition.acceptance_barrier
    in
    match instruction with
    | Deny (Outbox_transition_invalid _) -> not valid
    | Apply (Reject_definitive { batch_id; accepted; blocked; resend }) ->
      let in_suffix ids =
        List.filter (fun member_id -> uuid_member member_id ids) suffix
      in
      let introduction_is_unavailable ~before required =
        List.exists
          (fun member ->
             member.sequence < before
             && uuid_member member.id blocked
             && uuid_member required member.introduces)
          members
      in
      same_batch batch_id id
      && valid
      && accepted = partition.accepted_prefix
      && blocked = failed @ in_suffix blocked
      && resend = in_suffix resend
      && List.for_all
           (fun member ->
              if uuid_member member.id suffix
              then (
                let must_block =
                  List.exists
                    (fun required ->
                       uuid_member required partition.missing_uuids
                       || introduction_is_unavailable ~before:member.sequence required)
                    member.requires
                in
                uuid_member member.id blocked = must_block
                && uuid_member member.id resend <> must_block)
              else true)
           members
    | _ -> false
  ;;

  let reply_contract ~duplicate instruction =
    match instruction with
    | Apply Duplicate -> duplicate
    | Deny (Outbox_transition_invalid _) -> not duplicate
    | _ -> false
  ;;

  let batch_contract state id members terminal event instruction =
    match event with
    | Types.Retry_group _ ->
      let reusable =
        members <> []
        && List.for_all
             (fun member ->
                member.transport = Types.Submitted id && member.has_protected_wire)
             members
      in
      (match instruction with
       | Apply (Retry batch_id) -> reusable && same_batch batch_id id
       | Deny (Outbox_transition_invalid _) -> not reusable
       | _ -> false)
    | Accept_group { barrier; _ } ->
      (match terminal with
       | Ok None ->
         let allowed = accepts_live_batch state barrier members in
         (match instruction with
          | Apply (Accept (batch_id, planned, position)) ->
            same_batch batch_id id
            && barrier = planned
            && allowed
            &&
              (match position with
              | Awaiting_authoritative ->
                Cursor.compare state.checkpoint barrier.through < 0
              | Covered { superseded } ->
                Cursor.compare state.checkpoint barrier.through >= 0
                && superseded = (Cursor.compare state.checkpoint barrier.through > 0))
          | Deny (Outbox_transition_invalid _) -> not allowed
          | _ -> false)
       | _ ->
         let duplicate =
           match terminal with
           | Ok (Some (Terminal_accepted accepted)) -> barrier = accepted
           | Ok (Some (Terminal_stale { through; executed_through = Some executed })) ->
             Cursor.compare barrier.through through <= 0
             && Cursor.compare barrier.through executed >= 0
           | _ -> false
         in
         reply_contract ~duplicate instruction)
    | Reject_group { resolution; _ } ->
      (match terminal, resolution with
       | Ok (Some Terminal_proven_unexecuted), _ ->
         reply_contract ~duplicate:true instruction
       | Ok (Some (Terminal_stale { through; _ })), Stale stale ->
         reply_contract ~duplicate:(Cursor.equal through stale.through) instruction
       | Ok None, Definitive { partition; _ } ->
         definite_contract id members partition instruction
       | Ok None, Stale { through } ->
         let eligible =
           members <> []
           && List.for_all
                (fun member ->
                   match member.baseline, member.transport with
                   | Some baseline, (Submitted _ | Stale_rejected_pending_authoritative _)
                     -> Cursor.compare baseline through < 0
                   | _ -> false)
                members
         in
         let pending = List.find_map pending_stale members in
         (match instruction with
          | Apply (Reject_stale plan) ->
            eligible
            && pending = None
            && same_batch plan.batch_id id
            && Cursor.equal plan.through through
            && plan.covered = (Cursor.compare state.checkpoint through >= 0)
          | Apply Duplicate -> eligible && pending = Some through
          | Deny (Outbox_transition_invalid _) ->
            (not eligible)
            || Option.exists (fun previous -> not (Cursor.equal previous through)) pending
          | _ -> false)
       | _ -> reply_contract ~duplicate:false instruction)
    | Submit_group _ -> false
  ;;

  let check_plan (config : config) next = function
    | [ Apply plan ] ->
      next = Prepared { revision = config.revision; duplicate = plan = Duplicate }
    | [ Deny _ ] -> next = Denied
    | _ -> false
  ;;

  let postcond state input { next; effects } =
    let denied error = next = Denied && effects = [ Deny error ] in
    let invalid reason = denied (Types.Outbox_transition_invalid reason) in
    let rejected retained error = next = retained && effects = [ Deny error ] in
    precond state input
    &&
    match state, input with
    | Awaiting_request config, Begin { request; database_closed; token_matches } ->
      (match database_closed, token_matches, request with
       | true, _, _ -> denied Outbox_database_closed
       | false, false, _ -> denied Outbox_sync_token_conflict
       | false, true, Submit_group [] -> invalid "empty submit group"
       | false, true, Submit_group ids
         when List.length ids <> List.length (List.sort_uniq Graph.Uuid.compare ids) ->
         invalid "duplicate submit member"
       | false, true, _ ->
         next = Awaiting_evidence (config, request) && effects = [ Capture_evidence ])
    | Awaiting_evidence (config, Submit_group ids), Captured (Submission members) ->
      let sequences = List.map (fun member -> member.sequence) members in
      if not (uuid_lists_equal ids (member_ids members))
      then invalid "submit member is missing"
      else if not (List.for_all (fun member -> member.transport = Types.Queued) members)
      then invalid "submit member is not queued"
      else if
        Int64.of_int (List.length ids)
        > Int64.sub Int64.max_int (Cursor.to_int64 config.checkpoint)
      then invalid "server cursor interval overflows int64"
      else if
        sequences <> List.sort_uniq Int.compare sequences
        || List.exists (fun sequence -> sequence <= 0) sequences
      then invalid "submit members are reordered"
      else
        next = Awaiting_dependencies (config, members) && effects = [ Check_dependencies ]
    | ( Awaiting_evidence (config, request)
      , Captured (Existing_batch { id; members; terminal }) ) ->
      check_plan config next effects
      &&
        (match effects with
        | [ instruction ] -> batch_contract config id members terminal request instruction
        | _ -> false)
    | Awaiting_dependencies (config, members), Dependencies_observed evidence ->
      check_plan config next effects
      &&
        (match effects with
        | [ instruction ] ->
          submit_contract
            config
            members
            (earliest_dependency_conflict members evidence)
            instruction
        | _ -> false)
    | ( (Prepared _ | Writing | Consumed)
      , Commit_requested { owner_matches; database_closed } ) ->
      (match owner_matches, database_closed, state with
       | false, _, _ -> rejected state Outbox_commit_generation_invalidated
       | true, true, _ -> rejected state Outbox_commit_database_closed
       | true, false, Prepared prepared ->
         next = Validating prepared && effects = [ Validate_commit ]
       | true, false, _ -> rejected state Outbox_preparation_consumed)
    | Validating prepared, Commit_checked { revision; validation } ->
      (match validation with
       | Error error -> rejected (Prepared prepared) error
       | Ok () ->
         if revision = prepared.revision
         then
           if prepared.duplicate
           then next = Consumed && effects = [ Complete_duplicate ]
           else next = Writing && effects = [ Write ]
         else rejected (Prepared prepared) Outbox_commit_token_conflict)
    | Writing, Persistence_finished result ->
      next = Consumed
      &&
        (match result with
        | Ok () -> effects = [ Publish_commit ]
        | Error message ->
          effects = [ Roll_back (Outbox_commit_persistence_failed message) ])
    | Denied, Commit_requested _ -> next = Denied && effects = []
    | _ -> false
  ;;

  let alternate_checksum = Result.get_ok (Types.Checksum.of_string "checksum:v1:other")

  let barrier_at state through =
    let token =
      if String.starts_with ~prefix:"checksum:v1:" state.checkpoint_checksum
      then state.checkpoint_checksum
      else "checksum:v1:" ^ state.checkpoint_checksum
    in
    let checksum =
      Types.Checksum.of_string token
      |> Result.fold ~ok:Fun.id ~error:(fun _ -> alternate_checksum)
    in
    Types.{ through; checksum }
  ;;

  let batch_events state id members terminal =
    let cursors =
      (state.checkpoint
       :: (Result.to_option (advance_cursor state.checkpoint 1) |> Option.to_list))
      @ List.concat_map
          (fun member ->
             Option.to_list member.baseline
             @ Option.to_list member.observed_origin
             @ Option.to_list (pending_stale member))
          members
    in
    let barriers = List.map (barrier_at state) cursors in
    let barriers =
      match terminal with
      | Ok (Some (Terminal_accepted accepted)) -> accepted :: barriers
      | Ok (Some (Terminal_stale { through; executed_through })) ->
        List.map (barrier_at state) (through :: Option.to_list executed_through)
        @ barriers
      | _ -> barriers
    in
    let replies =
      List.concat_map
        (fun (barrier : Types.acceptance_barrier) ->
           [ Types.Accept_group { batch_id = id; barrier }
           ; Accept_group
               { batch_id = id; barrier = { barrier with checksum = alternate_checksum } }
           ; Reject_group
               { batch_id = id; resolution = Stale { through = barrier.through } }
           ])
        barriers
    in
    let definitive partition =
      Types.Reject_group
        { batch_id = id
        ; resolution = Definitive { reason = Missing_dependencies; partition }
        }
    in
    let rec partitions prefix = function
      | [] ->
        [ definitive
            { accepted_prefix = List.rev prefix
            ; failed_member = None
            ; unexecuted_suffix = []
            ; acceptance_barrier = None
            ; missing_uuids = []
            ; diagnostics = []
            }
        ]
      | failed :: suffix ->
        let partition =
          Types.
            { accepted_prefix = List.rev prefix
            ; failed_member = Some failed
            ; unexecuted_suffix = suffix
            ; acceptance_barrier =
                (if prefix = [] then None else Some (barrier_at state state.checkpoint))
            ; missing_uuids = []
            ; diagnostics = []
            }
        in
        definitive partition
        :: definitive { partition with unexecuted_suffix = failed :: suffix }
        :: partitions (failed :: prefix) suffix
    in
    (Types.Retry_group id :: replies) @ partitions [] (member_ids members)
  ;;

  let missing =
    "ffffffff-ffff-4fff-8fff-ffffffffffff" |> Graph.Uuid.of_string |> Result.get_ok
  ;;

  let arb_request state target =
    let events =
      match target with
      | Submission members ->
        let ids = member_ids members in
        List.map
          (fun ids -> Types.Submit_group ids)
          ([]
           :: ids
           :: List.rev ids
           :: (ids @ [ missing ])
           :: List.concat_map (fun id -> [ [ id ]; [ id; id ] ]) ids)
      | Existing_batch { id; members; terminal } -> batch_events state id members terminal
    in
    QCheck.oneof_list ~print:show_request events
  ;;

  let commit_events =
    [ Commit_requested { owner_matches = true; database_closed = false }
    ; Commit_requested { owner_matches = false; database_closed = true }
    ; Commit_requested { owner_matches = true; database_closed = true }
    ]
  ;;

  let arb_input_event state =
    let events =
      match state with
      | Awaiting_request _ ->
        [ Begin
            { request = Submit_group [ missing ]
            ; database_closed = false
            ; token_matches = true
            }
        ; Begin
            { request = Submit_group []; database_closed = true; token_matches = false }
        ; Begin
            { request = Submit_group []; database_closed = false; token_matches = false }
        ; Begin
            { request = Submit_group []; database_closed = false; token_matches = true }
        ; Begin
            { request = Submit_group [ missing; missing ]
            ; database_closed = false
            ; token_matches = true
            }
        ]
      | Awaiting_evidence (_, Submit_group _) -> [ Captured (Submission []) ]
      | Awaiting_evidence
          ( _
          , ( Retry_group id
            | Accept_group { batch_id = id; _ }
            | Reject_group { batch_id = id; _ } ) ) ->
        [ Captured (Existing_batch { id; members = []; terminal = Ok None })
        ; Captured
            (Existing_batch
               { id; members = []; terminal = Ok (Some Terminal_proven_unexecuted) })
        ]
      | Awaiting_dependencies (_, members) ->
        let required = List.map (fun (_ : member) -> lazy [ missing ]) members in
        let no_owner = Dependencies_observed { required; candidates = Seq.empty } in
        (match members with
         | [] -> [ no_owner ]
         | member :: _ ->
           let owner =
             { mutation_id = missing
             ; owner_sequence = member.sequence - 1
             ; introduced = lazy [ missing ]
             }
           in
           [ no_owner; Dependencies_observed { required; candidates = Seq.return owner } ])
      | Prepared _ | Consumed -> commit_events
      | Validating { revision; _ } ->
        [ Commit_checked { revision; validation = Ok () }
        ; Commit_checked { revision = revision + 1; validation = Ok () }
        ; Commit_checked
            { revision = revision + 1; validation = Error Outbox_crypto_required }
        ]
      | Writing ->
        Persistence_finished (Ok ())
        :: Persistence_finished (Error "write failed")
        :: commit_events
      | Denied ->
        (* A denied request has no continuation. *)
        [ Commit_requested { owner_matches = true; database_closed = false } ]
    in
    QCheck.oneof_list ~print:show_input_event events
  ;;
end
