module Graph = Logseq_db_types.Graph_types
module Worker = Journal_worker_coordination.Worker_api

type purpose =
  | Updated of { block_id : string }
  | Update_conflict_refresh of { block_id : string }
  | Delete_conflict_refresh of { block_id : string }

type read =
  { purpose : purpose
  ; block_id : string
  ; block : Graph.Uuid.t
  ; children : Worker_pure_data.child_member Rrbvec.t
  ; version : (string * string * string) option
  ; retries : int
  ; stamp : int64
  ; after : Worker_pure_data.child_member Worker.continuation option
  }

type confirmation =
  { purpose : purpose
  ; block_id : string
  ; value : Worker_pure_data.block_record
  ; revision : string
  ; page : Graph.page
  ; page_revision : string
  ; scope_revision : string
  ; children : Worker_pure_data.child_member Rrbvec.t
  }

let target_id = function
  | Updated { block_id }
  | Update_conflict_refresh { block_id }
  | Delete_conflict_refresh { block_id } -> block_id
;;

let worker_query (read : read) =
  Worker.Block_summary { block = read.block; after = read.after }
;;

module Latest = Map.Make (String)

module Machine = struct
  type phase = Awaiting | Finished
  type target = { stamp : int64; phase : phase }
  type t = target Latest.t
  type config = unit
  type init_error = |

  type input_event =
    | Reset
    | Start of { purpose : purpose; stamp : int64 }
    | Stale_cursor of { read : read; stamp : int64 }
    | Read_failed of { read : read; message : string }
    | Summary of { read : read; stamp : int64; value : Worker.block_summary }

  type output_instruction =
    | Read_summary of { source_epoch : int64; read : read }
    | Confirmed of confirmation
    | Absent of { purpose : purpose; block_id : string }
    | Retry_exhausted
    | Failed of string

  type transition = { next : t; effects : output_instruction list }

  let initial () = Ok Latest.empty

  let phase t (read : read) =
    match Latest.find_opt read.block_id t with
    | Some target when target.stamp = read.stamp -> Some target.phase
    | _ -> None
  ;;

  let current t read = Option.is_some (phase t read)
  let awaiting t read = phase t read = Some Awaiting
  let emit next instruction = { next; effects = [instruction] }

  let finish t (read : read) instruction =
    let next = Latest.add read.block_id { stamp = read.stamp; phase = Finished } t in
    emit next instruction
  ;;

  let plan t ~stamp (read : read) =
    let next = Latest.add read.block_id { stamp; phase = Awaiting } t in
    emit next (Read_summary { source_epoch = stamp; read = { read with stamp } })
  ;;

  let start t ~stamp purpose =
    let block_id = target_id purpose in
    match Graph.Uuid.of_string block_id with
    | Error message -> emit t (Failed ("block UUID: " ^ message))
    | Ok block ->
      plan t ~stamp
        { purpose; block_id; block; children = Rrbvec.empty; version = None
        ; retries = 0; stamp; after = None }
  ;;

  let retry t ~stamp (read : read) exhausted =
    if read.retries >= 2
    then finish t read exhausted
    else
      plan t ~stamp
        { read with children = Rrbvec.empty; version = None
        ; retries = read.retries + 1; after = None }
  ;;

  let receive_summary t ~stamp (read : read) (summary : Worker.block_summary) =
    let { Worker.lookup; page; items; next; scope_revision; generation; projection_revision } =
      summary
    in
    let version = generation, projection_revision, scope_revision in
    if Option.is_some next && next = read.after
    then finish t read (Failed "The target child cursor did not advance.")
    else if Option.is_some read.version && read.version <> Some version
    then retry t ~stamp read (Failed "The target changed repeatedly during confirmation.")
    else
      match lookup, page with
      | ( Worker_pure_data.V2_present_block { value; revision }
        , Some (Worker_pure_data.V2_present_page { page; revision = page_revision }) )
        when String.equal (Graph.Uuid.to_string value.block.uuid) read.block_id
             && Graph.Uuid.equal value.block.page page.uuid
             && List.for_all (fun (item : Worker_pure_data.child_member) ->
               Graph.Uuid.equal item.value.block.parent value.block.uuid
               && Graph.Uuid.equal item.value.block.page page.uuid) items ->
        let children = Rrbvec.append_list read.children items in
        (match next with
         | Some _ ->
           plan t ~stamp { read with children; version = Some version; after = next }
         | None ->
           finish t read
             (Confirmed
                { purpose = read.purpose; block_id = read.block_id; value; revision; page
                ; page_revision; scope_revision; children }))
      | Worker_pure_data.V2_missing_block { uuid; _ }, _
        when Graph.Uuid.to_string uuid = read.block_id
             && read.after = None && items = [] && next = None && Rrbvec.is_empty read.children ->
        (match read.purpose with
         | Delete_conflict_refresh _ ->
           finish t read (Absent { purpose = read.purpose; block_id = read.block_id })
         | Updated _ | Update_conflict_refresh _ ->
           finish t read (Failed "The canonical mutation target is unavailable."))
      | _ -> finish t read (Failed "The canonical mutation target is unavailable or mismatched.")
  ;;

  let step t = function
    | Reset -> { next = Latest.empty; effects = [] }
    | Start { purpose; stamp } -> start t ~stamp purpose
    | (Stale_cursor { read; _ } | Read_failed { read; _ } | Summary { read; _ })
      when not (awaiting t read) ->
      if current t read
      then { next = t; effects = [] }
      else emit t (Failed "The target confirmation was superseded.")
    | Stale_cursor { read; stamp } -> retry t ~stamp read Retry_exhausted
    | Read_failed { read; message } -> finish t read (Failed message)
    | Summary { read; stamp; value } -> receive_summary t ~stamp read value
  ;;

  let show_input_event = function
    | Reset -> "Reset"
    | Start { purpose; stamp } -> Printf.sprintf "Start(%s, %Ld)" (target_id purpose) stamp
    | Stale_cursor { read; stamp } ->
      Printf.sprintf "Stale_cursor(%s, %Ld -> %Ld)" read.block_id read.stamp stamp
    | Read_failed { read; _ } -> Printf.sprintf "Read_failed(%s, %Ld)" read.block_id read.stamp
    | Summary { read; stamp; _ } ->
      Printf.sprintf "Summary(%s, %Ld -> %Ld)" read.block_id read.stamp stamp
  ;;

  let show t = Printf.sprintf "Confirmation targets: %d" (Latest.cardinal t)
end

include Machine

module Test = struct
  include Machine

  let last_stamp state =
    Latest.fold (fun _ target latest -> Int64.max target.stamp latest) state 0L
  ;;

  let precond state = function
    | Reset | Read_failed _ -> true
    | Start { stamp; _ } | Stale_cursor { stamp; _ } | Summary { stamp; _ } ->
      stamp > last_stamp state
  ;;

  let unchanged before after = Latest.equal ( = ) before after

  let other_targets_unchanged before after block_id =
    unchanged (Latest.remove block_id before) (Latest.remove block_id after)
  ;;

  let is_finished state (read : read) =
    Latest.find_opt read.block_id state = Some { stamp = read.stamp; phase = Finished }
  ;;

  let finished before after (read : read) =
    is_finished after read && other_targets_unchanged before after read.block_id
  ;;

  let scheduled before after ~purpose ~stamp ~after_cursor ~version ~retries ~children
      ~source_epoch (read : read) =
    read.purpose = purpose
    && read.block_id = target_id purpose
    && Option.exists (Graph.Uuid.equal read.block)
         (Graph.Uuid.of_string read.block_id |> Result.to_option)
    && read.stamp = stamp && source_epoch = stamp
    && read.after = after_cursor && read.version = version && read.retries = retries
    && Rrbvec.to_list read.children = children
    && Latest.find_opt read.block_id after = Some { stamp; phase = Awaiting }
    && other_targets_unchanged before after read.block_id
  ;;

  let restarted before after ~stamp (previous : read) ~source_epoch read =
    scheduled before after ~purpose:previous.purpose ~stamp ~after_cursor:None ~version:None
      ~retries:(previous.retries + 1) ~children:[] ~source_epoch read
  ;;

  let check_summary before after ~stamp (read : read) (value : Worker.block_summary) effects =
    let snapshot = value.generation, value.projection_revision, value.scope_revision in
    let stalled = Option.exists (fun cursor -> Some cursor = read.after) value.next in
    let changed = Option.exists (fun previous -> previous <> snapshot) read.version in
    let terminal = finished before after read in
    match value.lookup, value.page, effects with
    | _, _, [Read_summary { source_epoch; read = next }] when changed ->
      not stalled && read.retries < 2 && restarted before after ~stamp read ~source_epoch next
    | V2_present_block actual, Some (V2_present_page owner), _
      when not stalled && not changed
           && Graph.Uuid.to_string actual.value.block.uuid = read.block_id
           && Graph.Uuid.equal actual.value.block.page owner.page.uuid
           && List.for_all
                (fun (item : Worker_pure_data.child_member) ->
                  let child = item.value.block in
                  Graph.Uuid.equal child.parent actual.value.block.uuid
                  && Graph.Uuid.equal child.page owner.page.uuid)
                value.items ->
      let children = Rrbvec.to_list read.children @ value.items in
      (match value.next, effects with
       | Some _, [Read_summary { source_epoch; read = next }] ->
         scheduled before after ~purpose:read.purpose ~stamp ~after_cursor:value.next
           ~version:(Some snapshot) ~retries:read.retries ~children ~source_epoch next
       | None, [Confirmed confirmed] ->
         terminal && confirmed.purpose = read.purpose && confirmed.block_id = read.block_id
         && confirmed.value = actual.value && confirmed.revision = actual.revision
         && confirmed.page = owner.page && confirmed.page_revision = owner.revision
         && confirmed.scope_revision = value.scope_revision
         && Rrbvec.to_list confirmed.children = children
       | _ -> false)
    | V2_missing_block missing, _, _ when not stalled && not changed
        && Graph.Uuid.to_string missing.uuid = read.block_id
        && read.after = None && Rrbvec.is_empty read.children
        && value.items = [] && value.next = None ->
      (match read.purpose, effects with
       | Delete_conflict_refresh _, [Absent { purpose; block_id }] ->
         terminal && purpose = read.purpose && block_id = read.block_id
       | (Updated _ | Update_conflict_refresh _), [Failed _] -> terminal
       | _ -> false)
    | _, _, [Failed _] -> terminal && (stalled || not changed || read.retries >= 2)
    | _ -> false
  ;;

  let postcond before event { next; effects } =
    match event, effects with
    | Reset, [] -> Latest.is_empty next
    | Start { purpose; stamp }, [Read_summary { source_epoch; read }] ->
      scheduled before next ~purpose ~stamp ~after_cursor:None ~version:None ~retries:0
        ~children:[] ~source_epoch read
    | Start { purpose; _ }, [Failed _] ->
      Result.is_error (Graph.Uuid.of_string (target_id purpose)) && unchanged before next
    | (Stale_cursor { read; _ } | Read_failed { read; _ } | Summary { read; _ }), _
      when is_finished before read ->
      effects = [] && unchanged before next
    | (Stale_cursor { read; _ } | Read_failed { read; _ } | Summary { read; _ }), _
      when not (current before read) ->
      effects = [Failed "The target confirmation was superseded."] && unchanged before next
    | Stale_cursor { read; stamp }, [Read_summary { source_epoch; read = next_read }] ->
      read.retries < 2 && restarted before next ~stamp read ~source_epoch next_read
    | Stale_cursor { read; _ }, [Retry_exhausted] ->
      read.retries >= 2 && finished before next read
    | Read_failed { read; message }, [Failed reason] ->
      String.equal reason message && finished before next read
    | Summary { read; stamp; value }, _ -> check_summary before next ~stamp read value effects
    | _ -> false
  ;;

  let arb_input_event state =
    let latest = last_stamp state in
    let gen =
      if latest = Int64.max_int then QCheck.Gen.return Reset
      else
        let stamp = Int64.succ latest in
        let start block_id = Start { purpose = Updated { block_id }; stamp } in
        let fresh = start (Printf.sprintf "f1000000-0000-4000-8000-%012Lx" stamp) in
        let existing = Latest.fold (fun target _ events -> start target :: events) state [] in
        QCheck.Gen.oneof_list (fresh :: Reset :: existing)
    in
    QCheck.make ~print:show_input_event gen
  ;;
end

let reference_fragment (summary : read) ~target ~final_children =
  Rrbvec.push_front
    (Rrbvec.map
       (fun (item : Worker_pure_data.child_member) -> item.value)
       (Rrbvec.append_list summary.children final_children))
    target
;;

module Insertion_machine = struct
  type choice =
    { revision : int64
    ; task_state : Journal_model.task_state
    ; resolved : Graph.Uuid.t option
    }
  type plan =
    | Mutation of {mutation_id:Graph.Uuid.t;command:Worker.mutation_command}
    | Append of {mutation_id:Graph.Uuid.t;day:Worker.journal_day;root:Worker_pure_data.append_node}
  type payload =
    | Unbound of plan
    | Bound of Worker.durable_intent * Worker.presentation
  type stage =
    { payload : payload
    ; creation : bool
    ; choice : choice
    ; outcome : Worker.mutation_progress option
    ; acknowledged : bool
    ; submission_recovered : bool
    ; acknowledgement_recovered : bool
    }
  type phase = Writing of int | Canonical of int * bool | Parent | Applying | Acknowledging of int | Finished
  type recovery = {mutation_id:string;round:int64;delay:float}
  type recovery_status = Idle | Scheduled of recovery | Paused of string
  let maximum_recovery_delay = 5.0
  let maximum_automatic_recoveries = 12
  let recovery_delay backoff = min maximum_recovery_delay (0.5 *. (2. ** float_of_int backoff))

  type binding =
    { index : int
    ; round : int64
    ; intent : Worker.durable_intent
    ; presentation : Worker.presentation
    }

  type t =
    { command : Journal_graph_projection.create_child
    ; page : Graph.page option
    ; append_day : int option
    ; capture : Journal_graph_projection.capture option
    ; desired : choice
    ; stages : stage Rrbvec.t
    ; phase : phase
    ; round : int64
    ; canonical : Worker.block_summary option
    ; failure : Worker.error option
    ; current : Worker.presentation option
    ; applied : Worker.presentation option
    ; origin : Worker.session option
    ; read_recovered : bool
    ; recovery : recovery option
    ; backoff : int
    ; paused : string option
    ; automatic_recoveries : int
    }
  type config =
    | Create_child of
        { command : Journal_graph_projection.create_child
        ; page : Graph.page
        ; resolved_status : Graph.Uuid.t option
        ; insert : Worker.mutation_command
        }
    | Capture of
        { command : Journal_graph_projection.capture
        ; resolved_status : Graph.Uuid.t option
        ; root : Worker_pure_data.append_node
        }

  type init_error = string

  type input_event =
    | Retarget_child of Journal_graph_projection.create_child * Graph.Uuid.t option
    | Retarget_capture of Journal_graph_projection.capture * Graph.Uuid.t option
    | Bind of binding
    | Rebind_ack of binding
    | Retry_requested
    | Mutation_progress of int * int64 * Worker.mutation_progress
    | Write_interrupted of int * int64 * string
    | Child_read_finished of int64 * Worker.block_summary
    | Read_failed of int64 * string
    | Parent_projection_ready of int64
    | Presentation_applied of int64 * Worker.presentation
    | Acknowledgement_finished of int * int64 * (unit, string) result
    | Recovery_elapsed of recovery

  type output_instruction =
    | Write of int * int64
    | Read_child of int64
    | Read_parent of int64 * Worker.block_summary
    | Present of int64
    | Acknowledge of int * int64 * Worker.durable_intent * Worker.presentation
    | Complete
    | Ignore
    | Wait of string
    | Schedule_recovery of recovery
    | Binding_refused of Worker.error
    | Retarget_refused of string

  type transition =
    { next : t
    ; effects : output_instruction list
    }

  let command t = t.command
  let page t = Option.get t.page
  let failure t = t.failure
  let stage t index = Rrbvec.nth t.stages index
  let stage_id stage = match stage.payload with
    |Unbound(Mutation{mutation_id;_}|Append{mutation_id;_})->mutation_id
    |Bound(intent,_)->Worker.durable_intent_id intent
  let stage_binding stage=match stage.payload with Bound(intent,presentation)->Some(intent,presentation)|Unbound _->None
  let stage_intent session stage = match stage.payload with
    |Unbound(Mutation{mutation_id;command})->
      Worker.mutation_intent session ~mutation_id command
      |> Result.map(fun intent->Worker.Mutation_intent intent)
    |Unbound(Append{mutation_id;day;root})->
      Worker.append_intent ?bot_page:root.bot_page session ~mutation_id ~block_id:root.block_id ~day ~title:root.title
        ~task_status:root.task_status ~children:root.children
      |> Result.map(fun intent->Worker.Append_intent intent)
    |Bound(intent,_)->
      Worker.validate_request session (match intent with
        |Worker.Append_intent intent->Worker.Append intent|Mutation_intent intent->Worker.Mutate intent)
      |> Result.map(fun()->intent)
  let replace_stage t index value =
    {t with stages=Rrbvec.mapi (fun i old -> if i=index then value else old) t.stages}
  let status_mutation_id ~domain ~mutation_id ~revision ~block status =
    let selection=match status with None->"clear"|Some id->"set:" ^ Graph.Uuid.to_string id in
    let bytes=Printf.sprintf "logseq-journal:%s-status:v1:%s:%s:%Ld:%s"
      domain (String.lowercase_ascii mutation_id) (Graph.Uuid.to_string block) revision selection
      |> Digest.BLAKE128.string |> Bytes.of_string in
    Bytes.set bytes 6 (Char.chr ((Char.code(Bytes.get bytes 6) land 0x0f) lor 0x80));
    Bytes.set bytes 8 (Char.chr ((Char.code(Bytes.get bytes 8) land 0x3f) lor 0x80));
    let hex=Digest.BLAKE128.to_hex(Bytes.to_string bytes) in
    Printf.sprintf "%s-%s-%s-%s-%s" (String.sub hex 0 8) (String.sub hex 8 4)
      (String.sub hex 12 4) (String.sub hex 16 4) (String.sub hex 20 12)
      |> Graph.Uuid.of_string |> Result.get_ok
  let writing t index =
    if t.round=Int64.max_int then t,Wait "Child attempt counter exhausted."
    else let round=Int64.succ t.round in
      {t with phase=Writing index;round;recovery=None},Write(index,round)
  let recovery_status t = match t.paused,t.recovery with
    | Some message,_->Paused message
    | None,Some recovery->Scheduled recovery
    | None,None->Idle
  let paused t = t.paused
  let successful t = {t with paused=None;recovery=None}
  let progressed t = {(successful t) with automatic_recoveries=0;backoff=0}
  let choice_matches task_state resolved = match task_state,resolved with
    | Journal_model.No_status,None | Default_status,Some _ -> true
    | Status value,Some id -> String.lowercase_ascii value=Graph.Uuid.to_string id
    | _ -> false
  let fresh ~creation plan choice = {payload=Unbound plan;creation;choice;outcome=None;acknowledged=false;submission_recovered=false;acknowledgement_recovered=false}
  let start_value ~(command:Journal_graph_projection.create_child) ~page ~resolved_status ~append_day plan =
    let desired={revision=command.status_intent_revision;task_state=command.task_state;
      resolved=resolved_status} in
    let value=fresh ~creation:true plan desired in
    if command.status_intent_revision<0L || not(choice_matches command.task_state resolved_status)
    then Error "The initial child payload does not match its admitted business command."
    else Ok({command;page;append_day;capture=None;desired;stages=Rrbvec.singleton value;phase=Writing 0;round=1L;
      canonical=None;failure=None;current=None;applied=None;origin=None;read_recovered=false;recovery=None;backoff=0;
      paused=None;automatic_recoveries=0})
  let start ~(command:Journal_graph_projection.create_child) ~page ~resolved_status ~(insert:Worker.mutation_command) =
    let valid=match insert with
      |Worker.Insert_blocks{parent;roots=[root];initial_task_status;_}->
        Graph.Uuid.to_string parent=String.lowercase_ascii command.parent_block_id
        && Graph.Uuid.to_string root.uuid=String.lowercase_ascii command.block_id
        && root.title=command.source && root.children=[]
        && initial_task_status=resolved_status
      |_->false in
    if not valid then Error "The initial child payload does not match its admitted business command."
    else Result.bind(Graph.Uuid.of_string command.mutation_id)(fun mutation_id->
      start_value ~command ~page:(Some page) ~resolved_status ~append_day:None
        (Mutation{mutation_id;command=insert}))
  let capture_command (capture:Journal_graph_projection.capture) : Journal_graph_projection.create_child =
    {mutation_id=capture.mutation_id;calendar_generation=0L;block_id=capture.block_id;
      parent_block_id="";expected_parent_revision="";sibling_order=capture.sibling_order;
      source=capture.source;task_state=capture.task_state;status_confirmation=capture.status_confirmation;
      status_intent_revision=capture.status_intent_revision;creation_time=capture.creation_time}
  let start_capture ~(command:Journal_graph_projection.capture) ~resolved_status ~(root:Worker_pure_data.append_node) =
    let day=Journal_time.local_day command.creation_time in
    if Graph.Uuid.to_string root.block_id<>String.lowercase_ascii command.block_id
       || root.title<>command.source || root.task_status<>resolved_status
       || root.bot_page<>command.bot_page
       || not(Worker_pure_data.valid_append_node root)
       || Rrbvec.length root.children<>List.length command.children
       || not(Seq.for_all2 (fun (node:Worker_pure_data.append_node) (child:Journal_graph_projection.capture_child)->
           Graph.Uuid.to_string node.block_id=String.lowercase_ascii child.block_id
           && node.title=child.source && Rrbvec.is_empty node.children
           && node.bot_page=None
           && choice_matches child.task_state node.task_status)
           (Rrbvec.to_seq root.children)(List.to_seq command.children))
    then Error "The atomic Capture children do not match the admitted payload."
    else Result.bind(Graph.Uuid.of_string command.mutation_id)(fun mutation_id->
      match Worker.journal_day day with
      |Error error->Error(Journal_worker_coordination_host.error_message error)
      |Ok journal_day->Result.map(fun t->{t with capture=Some command})
        (start_value ~command:(capture_command command) ~page:None ~resolved_status ~append_day:(Some day)
          (Append{mutation_id;day=journal_day;root})))
  let initial = function
    | Create_child {command;page;resolved_status;insert} ->
      start ~command ~page ~resolved_status ~insert
    | Capture {command;resolved_status;root} ->
      start_capture ~command ~resolved_status ~root
  let insert_rejected t = Rrbvec.exists (fun stage -> stage.creation &&
    match stage.outcome with Some(Worker.Rejected _)->true|_->false) t.stages
  let terminal t = t.phase=Finished
  let choose_child t ~(command:Journal_graph_projection.create_child) ~resolved_status =
    let original=t.command in
    if terminal t then Error "This child operation is already settled."
    else if {command with task_state=original.task_state;status_intent_revision=original.status_intent_revision;
         status_confirmation=original.status_confirmation} <> original
    then Error "The retry does not belong to the frozen child insertion."
    else if command.status_intent_revision<t.desired.revision then Error "The child choice is obsolete."
    else if command.status_intent_revision=t.desired.revision then
      if command.task_state<>t.desired.task_state then Error "One child choice revision has two meanings."
      else Ok t
    else if not(choice_matches command.task_state resolved_status) then Error "The child status choice is invalid."
    else Ok {t with command;desired={revision=command.status_intent_revision;
      task_state=command.task_state;resolved=resolved_status};applied=None}
  let matches_child t (command:Journal_graph_projection.create_child) =
    let original=t.command in
    t.capture=None && t.append_day=None &&
      {command with task_state=original.task_state;status_confirmation=original.status_confirmation;
        status_intent_revision=original.status_intent_revision}=original
  let matches_capture t (command:Journal_graph_projection.capture) = match t.capture with
    | Some original->{command with task_state=original.task_state;
        status_confirmation=original.status_confirmation;
        status_intent_revision=original.status_intent_revision}=original
    | None->false
  let choose_capture t ~(command:Journal_graph_projection.capture) ~resolved_status =
    match t.capture with
    | Some original when {command with task_state=original.task_state;
        status_confirmation=original.status_confirmation;
        status_intent_revision=original.status_intent_revision}=original ->
      Result.map(fun t->{t with capture=Some command})
        (choose_child t ~command:(capture_command command) ~resolved_status)
    | _->Error "Capture retry does not belong to its frozen atomic payload."
  let bind_write t ~index ~round ~intent ~presentation =
    match t.phase with
    | Writing expected when expected=index && round=t.round ->
      let current=stage t index in
      let same_origin=Option.fold ~none:true ~some:(fun previous->Worker.same_logical_graph
        previous (Worker.presentation_session presentation)) t.origin in
      if not same_origin then Error (Worker.Invalid_input "The child presentation belongs to another logical graph.") else
      (match stage_intent (Worker.presentation_session presentation) current with
       | Error error -> Error error
       | Ok expected when Worker.encode_durable_intent expected=Worker.encode_durable_intent intent ->
         Ok {(replace_stage t index {current with payload=Bound(intent,presentation);acknowledged=false}) with current=Some presentation;origin=Some(Worker.presentation_session presentation)}
       | Ok _ -> Error (Worker.Invalid_input "The child intent does not match its admitted payload."))
    | _ -> Error (Worker.Invalid_input "The child attempt no longer owns this stage and round.")
  let exact_child t (summary:Worker.block_summary) =
    match summary.lookup,summary.page with
    | Worker_pure_data.V2_present_block {value;_},Some(Worker_pure_data.V2_present_page {page;_}) ->
      Graph.Uuid.to_string value.block.uuid=t.command.block_id
      && value.block.page=page.uuid && not page.recycled
      && Option.for_all
        (fun capture -> Option.for_all
          (fun page -> List.exists (Graph.Uuid.equal page) value.block.refs) capture.Journal_graph_projection.bot_page)
        t.capture
      && (match t.append_day with
        | Some day->value.block.parent=page.uuid && page.kind=Graph.Journal_page{journal_day=day}
        | None->Graph.Uuid.to_string value.block.parent=t.command.parent_block_id
          && Option.exists(fun (original:Graph.page)->page.uuid=original.uuid)t.page)
    | _ -> false
  let status_plan t (summary:Worker.block_summary) =
    match summary.lookup with
    | Worker_pure_data.V2_present_block {value;revision} ->
      let block=value.block.uuid in
      let mutation_id=status_mutation_id ~domain:(if t.append_day=None then "child" else "capture") ~mutation_id:t.command.mutation_id
        ~revision:t.desired.revision ~block t.desired.resolved in
      let preconditions:Worker_pure_data.preconditions={blocks=[block,revision];pages=[];scopes=[]} in
      let command=match t.desired.resolved with
        |None->Worker.Clear_task_status{block;preconditions}
        |Some status->Worker.Set_task_status{block;status;preconditions} in
      Mutation{mutation_id;command}
    | _ -> assert false
  let canonical_state t (summary:Worker.block_summary) =
    let page=match summary.page with Some(Worker_pure_data.V2_present_page{page;_})->Some page|_->t.page in
    {t with canonical=Some summary;page}
  let schedule_recovery t message =
    match t.paused with
    | Some paused->t,Wait paused
    | None when t.recovery<>None->t,Wait message
    | None when t.automatic_recoveries>=maximum_automatic_recoveries->
      {t with paused=Some message;recovery=None},Wait message
    | None->
      let delay=recovery_delay t.backoff in
      {t with recovery=Some{mutation_id=t.command.mutation_id;round=t.round;delay};
        automatic_recoveries=t.automatic_recoveries+1;backoff=min 4(t.backoff+1)},Wait message
  let canonical_mismatch t ~index message =
    let t=match t.phase with
      | Writing _->{t with phase=Canonical(index,false)}
      | Canonical _|Parent|Applying|Acknowledging _|Finished->t in
    schedule_recovery t message
  let after_child t ~index summary =
    if not(exact_child t summary) then
      canonical_mismatch t ~index "The canonical child is absent or belongs to another parent."
    else
      let t=successful(canonical_state t summary) in
      if t.append_day<>None then {t with phase=Applying},Present t.round
      else {t with phase=Parent},Read_parent(t.round,summary)
  let next_choice t ~index summary =
    if not(exact_child t summary) then
      canonical_mismatch t ~index "The saved child is no longer available in its parent."
    else
      let previous=stage t (Rrbvec.length t.stages-1) in
      let next=fresh ~creation:false (status_plan t summary) t.desired in
      writing (progressed {(canonical_state t summary) with stages=Rrbvec.of_list [previous;next];
        failure=None;applied=None}) 1
  let retry t = match t.phase with
    | Writing index->writing t index
    | Finished ->t,Ignore
    | Canonical(index,next) ->
      if t.round=Int64.max_int then t,Wait "Child attempt counter exhausted."
      else let round=Int64.succ t.round in
        {t with phase=Canonical(index,next);round;recovery=None},Read_child round
    | Parent|Applying|Acknowledging _->
      let index=Rrbvec.length t.stages-1 in
      writing {t with applied=None} index
  let recover t message =
    if t.paused<>None then t,Wait(Option.get t.paused) else
    let next=match t.phase with
      | Writing index ->
        let current=stage t index in
        if current.submission_recovered then None
        else Some(replace_stage t index {current with submission_recovered=true})
      | Acknowledging index ->
        let current=stage t index in
        if current.acknowledgement_recovered then None
        else Some(replace_stage t index {current with acknowledgement_recovered=true})
      | Canonical _|Parent|Applying|Finished ->
        if t.read_recovered then None else Some{t with read_recovered=true} in
    match next with
    |Some next->retry next
    |None->schedule_recovery t message
  let resume_recovery t recovery =
    if t.recovery=Some recovery then retry t else t,Ignore

  let receive t ~index ~round progress =
    match t.phase with
    | Writing expected when expected=index && round=t.round ->
      let current=stage t index in
      (match stage_binding current,progress with
       | Some(intent,presentation),Worker.Confirmed confirmation
         when Worker.confirmation_presentation confirmation=presentation
           && Worker.encode_durable_intent(Worker.receipt_intent(Worker.confirmation_receipt confirmation))
              =Worker.encode_durable_intent intent ->
         let original=match current.outcome with
           | Some(Worker.Confirmed value)->Some(Worker.confirmation_receipt value)
           | Some(Committed_pending_presentation receipt)->Some receipt
           | _->None in
         if Option.exists(fun old->Worker.receipt_revisions old<>
             Worker.receipt_revisions(Worker.confirmation_receipt confirmation)) original
         then t,Wait "The original child commit proof changed; it has been retained."
         else let next=replace_stage t index {current with outcome=Some progress} in
         (match Worker.confirmation_primary confirmation with
          | Worker.Confirmed_block summary when exact_child next summary ->
            after_child (successful next) ~index summary
          | Worker.Confirmed_block _ ->
            canonical_mismatch next ~index "The canonical child is absent or belongs to another parent."
          | _->
            canonical_mismatch next ~index "The committed child is no longer available in its parent.")
       | Some _,Worker.Rejected _ when (match current.outcome with
           | Some(Worker.Confirmed _|Committed_pending_presentation _)->true|_->false) ->
         t,Wait "A committed child operation cannot become a rejection."
       | Some _,Worker.Rejected error ->
         let next=successful(replace_stage t index {current with outcome=Some progress}) in
         if current.creation
         then {next with failure=Some error;phase=Applying},Present t.round
         else {next with failure=Some error;phase=Canonical(index,false)},Read_child t.round
       | Some _,(Worker.Outcome_unknown|Outcome_unknown_with_cause _|Committed_pending_presentation _)
         when t.paused<>None -> t,Wait(Option.get t.paused)
       | Some _,(Worker.Outcome_unknown|Outcome_unknown_with_cause _|Committed_pending_presentation _) ->
         let outcome=match current.outcome,progress with
           | (Some(Worker.Confirmed _|Committed_pending_presentation _) as known),_->known
           | (Some(Worker.Outcome_unknown_with_cause _) as known),Worker.Outcome_unknown->known
           | _->Some progress in
         let next=replace_stage t index {current with outcome} in
         let message=match outcome with
           | Some(Worker.Outcome_unknown_with_cause cause) ->
             Logseq_db_types.Failure_diagnostic.encode cause
           | _ -> "The save could not be confirmed." in
         recover next message
       | _->t,Wait "The child confirmation does not match its bound operation.")
    | _->t,Ignore
  let read_child t ~round summary =
    match t.phase with
    | Canonical(index,true) when round=t.round -> next_choice t ~index summary
    | Canonical(index,false) when round=t.round -> after_child t ~index summary
    | _->t,Ignore
  let projection_ready t ~round = match t.phase with
    | Parent when t.round=round ->{t with phase=Applying},Present t.round
    | _->t,Ignore
  let canonical t = t.canonical
  let presentation t = t.current
  let rec settle_from t presentation index =
    if index=Rrbvec.length t.stages then
      let latest=stage t (index-1) in
      if latest.choice.revision=t.desired.revision || insert_rejected t
      then {t with phase=Finished},Complete
      else if t.round=Int64.max_int then t,Wait "Child attempt counter exhausted."
      else let round=Int64.succ t.round in
        {t with phase=Canonical(index-1,true);round;applied=None},Read_child round
    else
      let current=stage t index in
      if current.acknowledged then settle_from t presentation (index+1)
      else match stage_binding current,current.outcome with
        | Some(intent,initiator),Some(Worker.Rejected _) when initiator=presentation ->
          if t.round=Int64.max_int then t,Wait "Child attempt counter exhausted."
          else let round=Int64.succ t.round in
            {t with phase=Acknowledging index;round},Acknowledge(index,round,intent,presentation)
        | Some(intent,_),Some(Worker.Confirmed proof)
          when Worker.confirmation_presentation proof=presentation ->
          if t.round=Int64.max_int then t,Wait "Child attempt counter exhausted."
          else let round=Int64.succ t.round in
            {t with phase=Acknowledging index;round},Acknowledge(index,round,intent,presentation)
        | Some _,Some(Worker.Rejected _|Confirmed _) ->
          writing {t with applied=None} index
        | _->t,Wait "An unknown child operation cannot be acknowledged."
  let applied t ~round presentation = match t.phase with
    | Applying when t.round=round && t.current=Some presentation ->
      settle_from {t with applied=Some presentation} presentation 0
    | _->t,Ignore
  let acknowledged t ~index ~round result = match t.phase,t.applied with
    | Acknowledging expected,Some presentation when expected=index && round=t.round ->
      (match result with
       | Error message->recover t message
       | Ok ()->settle_from (replace_stage (progressed t) index {(stage t index)with acknowledged=true}) presentation (index+1))
    | _->t,Ignore

  let rebind_acknowledgement t ~index ~round ~intent ~presentation =
    match t.phase with
    | Acknowledging expected when expected=index && round=t.round ->
      bind_write {t with phase=Writing index;applied=None} ~index ~round ~intent ~presentation
    | _ -> Error (Worker.Invalid_input "The child acknowledgement no longer owns this stage and round.")

  let resolved_status t = t.desired.resolved
  let interrupted t ~index ~round message = match t.phase with
    | Writing expected | Acknowledging expected when expected=index && t.round=round ->
      let message=match (stage t index).outcome with
        | Some(Worker.Outcome_unknown_with_cause cause)->Logseq_db_types.Failure_diagnostic.encode cause
        | _->message in
      recover t message
    | _ -> t,Ignore
  let read_failed t ~round message =
    if t.round=round && (match t.phase with Parent|Canonical _|Writing _->true|_->false)
    then recover t message else t,Ignore

  let step t event =
    let reply refusal = function
      | Ok next -> {next;effects=[]}
      | Error error -> {next=t;effects=[refusal error]} in
    let continue (next,instruction) =
      let effects = match t.recovery,next.recovery with
        | None,Some recovery -> [Schedule_recovery recovery;instruction]
        | _ -> [instruction] in
      {next;effects} in
    match event with
    | Retarget_child (command,resolved_status) ->
      reply (fun message -> Retarget_refused message) (choose_child t ~command ~resolved_status)
    | Retarget_capture (command,resolved_status) ->
      reply (fun message -> Retarget_refused message) (choose_capture t ~command ~resolved_status)
    | Bind {index;round;intent;presentation} ->
      reply (fun error -> Binding_refused error) (bind_write t ~index ~round ~intent ~presentation)
    | Rebind_ack {index;round;intent;presentation} ->
      reply (fun error -> Binding_refused error) (rebind_acknowledgement t ~index ~round ~intent ~presentation)
    | Retry_requested ->
      let t=match t.paused with
        | Some _->{t with paused=None;recovery=None;automatic_recoveries=0;backoff=0}
        | None->t in
      continue (retry t)
    | Mutation_progress (index,round,progress) -> continue (receive t ~index ~round progress)
    | Write_interrupted (index,round,message) -> continue (interrupted t ~index ~round message)
    | Child_read_finished (round,summary) -> continue (read_child t ~round summary)
    | Read_failed (round,message) -> continue (read_failed t ~round message)
    | Parent_projection_ready round -> continue (projection_ready t ~round)
    | Presentation_applied (round,presentation) -> continue (applied t ~round presentation)
    | Acknowledgement_finished (index,round,result) -> continue (acknowledged t ~index ~round result)
    | Recovery_elapsed recovery -> continue (resume_recovery t recovery)

  let show t =
    let phase = match t.phase with
      | Writing _ -> "writing"
      | Canonical _ -> "canonical"
      | Parent -> "parent"
      | Applying -> "applying"
      | Acknowledging _ -> "acknowledging"
      | Finished -> "finished" in
    Printf.sprintf "%s (round %Ld)" phase t.round

  let show_input_event = function
    | Retarget_child _ -> "retarget child"
    | Retarget_capture _ -> "retarget capture"
    | Bind _ -> "bind write"
    | Rebind_ack _ -> "rebind acknowledgement"
    | Retry_requested -> "retry requested"
    | Mutation_progress _ -> "mutation progress"
    | Write_interrupted _ -> "write interrupted"
    | Child_read_finished _ -> "child read finished"
    | Read_failed _ -> "read failed"
    | Parent_projection_ready _ -> "parent projection ready"
    | Presentation_applied _ -> "presentation applied"
    | Acknowledgement_finished _ -> "acknowledgement finished"
    | Recovery_elapsed _ -> "recovery elapsed"

end

module Pure_insertion = struct
  include Insertion_machine

  module Test = struct
    include Insertion_machine

    let owns state phase round = state.phase=phase && state.round=round

    let owns_ack state index round =
      owns state (Acknowledging index) round && Option.is_some state.applied

    let can_read state round =
      round=state.round &&
      match state.phase with Parent | Canonical _ | Writing _ -> true | _ -> false

    let precond state = function
      | Mutation_progress (index,round,_) ->
        not (owns state (Writing index) round)
        || Option.is_some (stage_binding (stage state index))
      | _ -> true

    let stale state = function
      | Mutation_progress (index,round,_) -> not (owns state (Writing index) round)
      | Write_interrupted (index,round,_) ->
        not (owns state (Writing index) round || owns state (Acknowledging index) round)
      | Child_read_finished (round,_) ->
        (match state.phase with Canonical _ -> round<>state.round | _ -> true)
      | Read_failed (round,_) -> not (can_read state round)
      | Parent_projection_ready round -> not (owns state Parent round)
      | Presentation_applied (round,presentation) ->
        not (owns state Applying round) || state.current<>Some presentation
      | Acknowledgement_finished (index,round,_) -> not (owns_ack state index round)
      | Recovery_elapsed token -> state.recovery<>Some token
      | Retry_requested -> state.phase=Finished
      | Bind _ | Rebind_ack _ | Retarget_child _ | Retarget_capture _ -> false

    let commit_proof = function
      | Some (Worker.Confirmed proof) -> Some (Worker.confirmation_receipt proof)
      | Some (Worker.Committed_pending_presentation receipt) -> Some receipt
      | _ -> None

    let preserves_bound_intent old current =
      match stage_binding old,stage_binding current with
      | None,_ -> true
      | Some (original,_),Some (intent,_) ->
        Worker.encode_durable_intent original=Worker.encode_durable_intent intent
      | Some _,None -> false

    let preserves_proof old current =
      match commit_proof old.outcome,commit_proof current.outcome with
      | None,_ -> true
      | Some original,Some proof ->
        Worker.receipt_revisions original=Worker.receipt_revisions proof
        && Worker.encode_durable_intent (Worker.receipt_intent original)
           =Worker.encode_durable_intent (Worker.receipt_intent proof)
      | Some _,None -> false

    let ack_is_authorized state index intent presentation =
      let current=stage state index in
      state.applied=Some presentation && not current.acknowledged
      && (match stage_binding current,current.outcome with
          | Some (bound,initiator),Some (Worker.Rejected _) ->
            bound=intent && initiator=presentation
          | Some (bound,_),Some (Worker.Confirmed proof) ->
            bound=intent && Worker.confirmation_presentation proof=presentation
          | _ -> false)
      && Rrbvec.for_all Fun.id
           (Rrbvec.mapi (fun i earlier -> i>=index || earlier.acknowledged) state.stages)

    let settlement_is_authorized state =
      let latest=stage state (Rrbvec.length state.stages-1) in
      let choice_settled=latest.choice.revision=state.desired.revision in
      state.phase=Finished && Option.is_some state.applied
      && (choice_settled || insert_rejected state)
      && Rrbvec.for_all (fun stage ->
        stage.acknowledged &&
        match stage.outcome with Some (Worker.Confirmed _ | Worker.Rejected _) -> true | _ -> false)
        state.stages

    let instruction_holds before next = function
      | Write (index,round) ->
        owns next (Writing index) round && round=Int64.succ before.round
        && next.recovery=None
      | Read_child round ->
        round=next.round &&
        (match next.phase with Canonical _ -> true | _ -> false)
      | Read_parent (round,summary) ->
        owns next Parent round && next.append_day=None && next.canonical=Some summary
      | Present round -> owns next Applying round && Option.is_some next.current
      | Acknowledge (index,round,intent,presentation) ->
        owns next (Acknowledging index) round && round=Int64.succ before.round
        && ack_is_authorized next index intent presentation
      | Complete -> settlement_is_authorized next
      | Ignore | Binding_refused _ | Retarget_refused _ -> next=before
      | Schedule_recovery token ->
        next.recovery=Some token && before.recovery=None && before.paused=None && next.paused=None
        && token.mutation_id=before.command.mutation_id && token.round=next.round
        && token.delay=recovery_delay before.backoff
        && before.automatic_recoveries<maximum_automatic_recoveries
        && next.automatic_recoveries=before.automatic_recoveries+1
      | Wait _ -> true

    let ordered_effects before next effects =
      match effects,before.recovery,next.recovery with
      | [Schedule_recovery _;Wait _],None,Some _ -> true
      | _,None,Some _ -> false
      | [Schedule_recovery _],_,_ -> false
      | ([] | [_]),_,_ -> true
      | _ -> false

    let confirmation_holds before next old current confirmation effects =
      let receipt=Worker.confirmation_receipt confirmation in
      let matches_binding=match stage_binding old with
        | Some (intent,presentation) ->
          Worker.confirmation_presentation confirmation=presentation
          && Worker.encode_durable_intent (Worker.receipt_intent receipt)
             =Worker.encode_durable_intent intent
        | None -> false in
      let matches_proof=match commit_proof old.outcome with
        | Some original -> Worker.receipt_revisions original=Worker.receipt_revisions receipt
        | None -> true in
      if not (matches_binding && matches_proof) then
        next=before && (match effects with [Wait _] -> true | _ -> false)
      else
        current.outcome=Some (Worker.Confirmed confirmation)
        && match Worker.confirmation_primary confirmation,effects with
        | Worker.Confirmed_block summary,[Read_parent (_,readback)] ->
          readback=summary
        | Worker.Confirmed_block summary,[Present _] ->
          next.append_day<>None && next.canonical=Some summary
        | Worker.Confirmed_block summary,([Wait _]|[Schedule_recovery _;Wait _]) ->
          not(exact_child before summary) && next.canonical=before.canonical
          && next.phase<>Applying && next.phase<>Finished
        | _,[Wait _] -> next.round=before.round && next.canonical=before.canonical
        | _,[Schedule_recovery _;Wait _] -> next.round=before.round && next.canonical=before.canonical
        | _ -> false

    let progress_holds before next index progress effects =
      let old=stage before index and current=stage next index in
      preserves_bound_intent old current && preserves_proof old current &&
      match stage_binding old,progress with
      | None,_ -> next=before && (match effects with [Wait _] -> true | _ -> false)
      | Some _,(Worker.Outcome_unknown | Worker.Outcome_unknown_with_cause _
               | Worker.Committed_pending_presentation _) when before.paused<>None ->
        next=before && (match effects with [Wait _] -> true | _ -> false)
      | Some _,Worker.Rejected error when Option.is_none (commit_proof old.outcome) ->
        current.outcome=Some progress && next.failure=Some error
        && (if old.creation then effects=[Present before.round]
            else effects=[Read_child before.round])
      | Some _,Worker.Rejected _ -> next=before
      | Some _,(Worker.Outcome_unknown | Worker.Outcome_unknown_with_cause _
               | Worker.Committed_pending_presentation _) ->
        (match commit_proof old.outcome with
         | Some _ -> current.outcome=old.outcome
         | None -> current.outcome=Some progress ||
           (match old.outcome,progress with
            | Some (Worker.Outcome_unknown_with_cause _),Worker.Outcome_unknown ->
              current.outcome=old.outcome
            | _ -> false))
        && (match effects with [Write _] | [Wait _] | [Schedule_recovery _;Wait _] -> true | _ -> false)
      | Some _,Worker.Confirmed confirmation ->
        confirmation_holds before next old current confirmation effects

    let binding_holds before next (binding:binding) phase effects =
      match effects with
      | [Binding_refused _] -> next=before
      | [] ->
        owns before phase binding.round && owns next (Writing binding.index) binding.round
        && next.current=Some binding.presentation
        && stage_binding (stage next binding.index)=Some (binding.intent,binding.presentation)
        && preserves_bound_intent (stage before binding.index) (stage next binding.index)
      | _ -> false

    let postcond before event {next;effects} =
      if stale before event then next=before && effects=[Ignore]
      else
        next.round>=before.round
        && Rrbvec.length next.stages>=1 && Rrbvec.length next.stages<=2
        && (next.paused=None || (next.recovery=None && next.phase<>Finished))
        && (next.paused=None || next.paused=before.paused || (before.paused=None
              && (match effects with [Wait _] -> true | _ -> false)))
        && ordered_effects before next effects
        && List.for_all (instruction_holds before next) effects
        && match event with
        | Mutation_progress (index,_,progress) -> progress_holds before next index progress effects
        | Bind binding -> binding_holds before next binding (Writing binding.index) effects
        | Rebind_ack binding ->
          binding_holds before next binding (Acknowledging binding.index) effects
        | Retarget_child _ | Retarget_capture _ ->
          next.phase=before.phase && next.round=before.round && next.stages=before.stages
          && next.desired.revision>=before.desired.revision
          && (match effects with [] | [Retarget_refused _] -> true | _ -> false)
        | Acknowledgement_finished (index,_,result) ->
          let original=stage before index and current=stage next index in
          current.acknowledged=Result.is_ok result
          && current.outcome=original.outcome && preserves_bound_intent original current
        | Recovery_elapsed _ when before.round<Int64.max_int && before.phase<>Finished ->
          next.recovery=None && next.round=Int64.succ before.round
        | _ -> true

    let arb_input_event state =
      let round=state.round in
      let interrupted index=Write_interrupted (index,round,"Generated interruption") in
      let read_failed=Read_failed (round,"Generated read failure") in
      let active=match state.phase with
        | Writing index ->
          (match stage_binding (stage state index) with
           | None ->
             let bind_current presentation =
               match stage_intent (Worker.presentation_session presentation) (stage state index) with
               | Ok intent -> Some (Bind {index;round;intent;presentation})
               | Error _ -> None in
             interrupted index ::
             Option.to_list (Option.bind state.current bind_current)
           | Some (intent,presentation) ->
             let binding={index;round;intent;presentation} in
             let retained=match (stage state index).outcome with
               | Some (Worker.Confirmed _ | Committed_pending_presentation _) as proof ->
                 Option.map (fun progress -> Mutation_progress (index,round,progress)) proof
               | _ -> None in
             [Bind binding;interrupted index;
              Mutation_progress (index,round,Worker.Outcome_unknown);
              Mutation_progress (index,round,Worker.Rejected (Worker.Service_failed "Generated rejection"));
              Mutation_progress (index,Int64.pred round,Worker.Outcome_unknown)]
             @ Option.to_list retained)
        | Canonical _ ->
          read_failed :: Option.to_list (Option.map (fun summary ->
            Child_read_finished (round,summary)) state.canonical)
        | Parent -> [Parent_projection_ready round;read_failed]
        | Applying ->
          Option.to_list (Option.map (fun presentation ->
            Presentation_applied (round,presentation)) state.current)
        | Acknowledging index ->
          [Acknowledgement_finished (index,round,Ok ());
           Acknowledgement_finished (index,round,Error "Generated ACK failure");
           Acknowledgement_finished (index,Int64.pred round,Ok ())]
        | Finished -> [Parent_projection_ready round] in
      let timer=Option.to_list (Option.map (fun token -> Recovery_elapsed token) state.recovery) in
      QCheck.oneof_list ~print:show_input_event (Retry_requested :: (active @ timer))
  end
end
