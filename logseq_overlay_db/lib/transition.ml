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
  | Submission of
      { members : member list
      ; queued_dependency_owners : (Graph.Uuid.t * Graph.Uuid.t list) list
      }
  | Existing_batch of
      { id : Types.submission_batch_id
      ; members : member list
      ; terminal : (terminal option, string) result
      }

type config =
  { checkpoint : Types.server_cursor
  ; checkpoint_checksum : string
  ; maximum_wire_bytes : int
  ; target : target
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
  | Apply of plan
  | Deny of Types.outbox_transition_error

type state = config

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

let rec distinct_ids = function
  | [] -> true
  | id :: rest -> (not (uuid_member id rest)) && distinct_ids rest
;;

let rec ordered_after previous = function
  | [] -> true
  | member :: rest -> member.sequence > previous && ordered_after member.sequence rest
;;

let submit state ids members queued_dependency_owners =
  if ids = []
  then invalid "empty submit group"
  else if not (distinct_ids ids)
  then invalid "duplicate submit member"
  else (
    let selected =
      List.filter_map
        (fun id ->
           List.find_opt (fun (member : member) -> Graph.Uuid.equal id member.id) members)
        ids
    in
    if List.length selected <> List.length ids
    then invalid "submit member is missing"
    else if List.exists (fun member -> member.transport <> Types.Queued) selected
    then invalid "submit member is not queued"
    else if Result.is_error (advance_cursor state.checkpoint (List.length selected))
    then invalid "server cursor interval overflows int64"
    else if not (ordered_after 0 selected)
    then invalid "submit members are reordered"
    else (
      let unselected_dependency =
        List.find_opt
          (fun id ->
             List.assoc_opt id queued_dependency_owners
             |> Option.exists (List.exists (fun owner -> not (uuid_member owner ids))))
          ids
      in
      match unselected_dependency with
      | Some id -> Deny (Types.Outbox_dependency_ineligible id)
      | None ->
        if
          List.length selected > 1
          && List.exists
               (fun member -> member.operation = Types.Delete_blocks_operation)
               selected
        then Deny Types.Outbox_delete_requires_singleton
        else if
          List.fold_left (fun total member -> total + member.plaintext_bytes) 0 selected
          > state.maximum_wire_bytes
        then Deny Types.Outbox_limit_exceeded
        else Apply (Submit ids)))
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
  type input_event = Types.outbox_transition
  type output_instruction = instruction

  type transition =
    { next : t
    ; effects : output_instruction list
    }

  type nonrec config = config
  type init_error = unit

  let initial config = Ok config

  let step state (event : input_event) =
    let instruction =
      match state.target, event with
      | Submission { members; queued_dependency_owners }, Submit_group ids ->
        submit state ids members queued_dependency_owners
      | Existing_batch { id; members; _ }, Retry_group batch_id
        when same_batch id batch_id -> retry id members
      | Existing_batch { id; members; terminal }, Accept_group { batch_id; barrier }
        when same_batch id batch_id -> accept state id barrier members terminal
      | Existing_batch { id; members; terminal }, Reject_group { batch_id; resolution }
        when same_batch id batch_id -> reject state id resolution members terminal
      | _ -> invalid "outbox request does not match its captured target"
    in
    { next = state; effects = [ instruction ] }
  ;;

  let show_input_event = function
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

  let show state =
    let target, members =
      match state.target with
      | Submission { members; _ } -> "submission", members
      | Existing_batch { id; members; _ } ->
        Types.Submission_batch_id.to_string id, members
    in
    Printf.sprintf
      "%s with %d members at checkpoint %Ld"
      target
      (List.length members)
      (Cursor.to_int64 state.checkpoint)
  ;;
end

module Test = struct
  include Machine

  let precond state (event : input_event) =
    match state.target, event with
    | Submission _, Submit_group _ -> true
    | ( Existing_batch { id; _ }
      , ( Retry_group batch_id
        | Accept_group { batch_id; _ }
        | Reject_group { batch_id; _ } ) ) -> same_batch id batch_id
    | _ -> false
  ;;

  let submit_contract state members queued_dependency_owners ids instruction =
    let sorted = List.sort_uniq Graph.Uuid.compare ids in
    let selected =
      List.filter (fun member -> uuid_member member.id ids) members
      |> List.sort_uniq (fun first second -> Graph.Uuid.compare first.id second.id)
      |> List.sort (fun first second -> Int.compare first.sequence second.sequence)
    in
    let sequences = List.map (fun member -> member.sequence) selected in
    let invalid_members =
      ids = []
      || List.length sorted <> List.length ids
      || (not (uuid_lists_equal (member_ids selected) ids))
      || (not
            (List.for_all
               (fun member -> member.transport = Types.Queued && member.sequence > 0)
               selected))
      || sequences <> List.sort_uniq Int.compare sequences
      || Int64.of_int (List.length ids)
         > Int64.sub Int64.max_int (Cursor.to_int64 state.checkpoint)
    in
    let excluded =
      List.filter_map
        (fun (id, owners) ->
           if
             uuid_member id ids
             && List.exists (fun owner -> not (uuid_member owner sorted)) owners
           then Some id
           else None)
        queued_dependency_owners
    in
    let dependency = List.find_opt (fun id -> uuid_member id excluded) ids in
    let includes_delete =
      List.exists
        (fun member -> member.operation = Types.Delete_blocks_operation)
        selected
    in
    let bytes =
      List.fold_left (fun sum member -> sum + member.plaintext_bytes) 0 selected
    in
    match instruction with
    | Apply (Submit sent) ->
      uuid_lists_equal ids sent
      && (not invalid_members)
      && dependency = None
      && ((not includes_delete) || List.length ids = 1)
      && bytes <= state.maximum_wire_bytes
    | Deny (Outbox_transition_invalid _) -> invalid_members
    | Deny (Outbox_dependency_ineligible id) ->
      (not invalid_members) && Option.exists (Graph.Uuid.equal id) dependency
    | Deny Outbox_delete_requires_singleton ->
      (not invalid_members) && dependency = None && includes_delete && List.length ids > 1
    | Deny Outbox_limit_exceeded ->
      (not invalid_members)
      && dependency = None
      && ((not includes_delete) || List.length ids = 1)
      && bytes > state.maximum_wire_bytes
    | _ -> false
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

  let postcond state input { next; effects } =
    state = next
    && precond state input
    &&
    match state.target, input, effects with
    | Submission { members; queued_dependency_owners }, Submit_group ids, [ instruction ]
      -> submit_contract state members queued_dependency_owners ids instruction
    | Existing_batch { id; members; terminal }, event, [ instruction ] ->
      batch_contract state id members terminal event instruction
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

  let arb_input_event state =
    let events =
      match state.target with
      | Submission { members; _ } ->
        let ids = member_ids members in
        let missing =
          "ffffffff-ffff-4fff-8fff-ffffffffffff" |> Graph.Uuid.of_string |> Result.get_ok
        in
        List.map
          (fun ids -> Types.Submit_group ids)
          ([]
           :: ids
           :: List.rev ids
           :: (ids @ [ missing ])
           :: List.concat_map (fun id -> [ [ id ]; [ id; id ] ]) ids)
      | Existing_batch { id; members; terminal } -> batch_events state id members terminal
    in
    QCheck.oneof_list ~print:show_input_event events
  ;;
end
