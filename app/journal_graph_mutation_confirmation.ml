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
    | (Stale_cursor { read; _ } | Summary { read; _ }) when not (awaiting t read) ->
      if current t read
      then { next = t; effects = [] }
      else emit t (Failed "The target confirmation was superseded.")
    | Stale_cursor { read; stamp } -> retry t ~stamp read Retry_exhausted
    | Summary { read; stamp; value } -> receive_summary t ~stamp read value
  ;;

  let show_input_event = function
    | Reset -> "Reset"
    | Start { purpose; stamp } -> Printf.sprintf "Start(%s, %Ld)" (target_id purpose) stamp
    | Stale_cursor { read; stamp } ->
      Printf.sprintf "Stale_cursor(%s, %Ld -> %Ld)" read.block_id read.stamp stamp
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
    | Reset -> true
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
    | (Stale_cursor { read; _ } | Summary { read; _ }), _ when is_finished before read ->
      effects = [] && unchanged before next
    | (Stale_cursor { read; _ } | Summary { read; _ }), _ when not (current before read) ->
      effects = [Failed "The target confirmation was superseded."] && unchanged before next
    | Stale_cursor { read; stamp }, [Read_summary { source_epoch; read = next_read }] ->
      read.retries < 2 && restarted before next ~stamp read ~source_epoch next_read
    | Stale_cursor { read; _ }, [Retry_exhausted] ->
      read.retries >= 2 && finished before next read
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

module Pure_insertion = struct
  type choice =
    { revision : int64
    ; task_state : Journal_model.task_state
    ; resolved : Graph.Uuid.t option
    ; required : bool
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
    ; choice : choice option
    ; outcome : Worker.mutation_progress option
    ; acknowledged : bool
    ; submission_recovered : bool
    ; acknowledgement_recovered : bool
    }
  type phase = Writing of int | Canonical of int * bool | Parent | Applying | Acknowledging of int | Finished
  type recovery = {mutation_id:string;round:int64;delay:float}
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
    ; recovery_armed : bool
    ; backoff : int
    }
  type action =
    | Write of int * int64
    | Read_child of int64
    | Read_parent of int64 * Worker.block_summary
    | Present of int64
    | Acknowledge of int * int64 * Worker.durable_intent * Worker.presentation
    | Complete
    | Ignore
    | Wait of string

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
      Worker.append_intent session ~mutation_id ~block_id:root.block_id ~day ~title:root.title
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
      {t with phase=Writing index;round;recovery=None;recovery_armed=false},Write(index,round)
  let choice_matches task_state resolved = match task_state,resolved with
    | Journal_model.No_status,None | Default_status,Some _ -> true
    | Status value,Some id -> String.lowercase_ascii value=Graph.Uuid.to_string id
    | _ -> false
  let fresh ~creation plan choice = {payload=Unbound plan;creation;choice;outcome=None;acknowledged=false;submission_recovered=false;acknowledgement_recovered=false}
  let start_value ~(command:Journal_graph_projection.create_child) ~page ~resolved_status ~append_day plan =
    let desired={revision=command.status_intent_revision;task_state=command.task_state;
      resolved=resolved_status;required=command.status_confirmation} in
    let value=fresh ~creation:true plan (Option.map(fun _->desired)append_day) in
    if command.status_intent_revision<0L || not(choice_matches command.task_state resolved_status)
    then Error "The initial child payload does not match its admitted business command."
    else Ok({command;page;append_day;capture=None;desired;stages=Rrbvec.singleton value;phase=Writing 0;round=1L;
      canonical=None;failure=None;current=None;applied=None;origin=None;read_recovered=false;recovery=None;recovery_armed=false;backoff=0},Write(0,1L))
  let start ~(command:Journal_graph_projection.create_child) ~page ~resolved_status ~(insert:Worker.mutation_command) =
    let valid=match insert with
      |Worker.Insert_blocks{parent;roots=[root];_}->
        Graph.Uuid.to_string parent=String.lowercase_ascii command.parent_block_id
        && Graph.Uuid.to_string root.uuid=String.lowercase_ascii command.block_id
        && root.title=command.source && root.children=[]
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
       || not(Worker_pure_data.valid_append_node root)
       || Rrbvec.length root.children<>List.length command.children
       || not(Seq.for_all2 (fun (node:Worker_pure_data.append_node) (child:Journal_graph_projection.capture_child)->
           Graph.Uuid.to_string node.block_id=String.lowercase_ascii child.block_id
           && node.title=child.source && Rrbvec.is_empty node.children
           && choice_matches child.task_state node.task_status)
           (Rrbvec.to_seq root.children)(List.to_seq command.children))
    then Error "The atomic Capture children do not match the admitted payload."
    else Result.bind(Graph.Uuid.of_string command.mutation_id)(fun mutation_id->
      match Worker.journal_day day with
      |Error error->Error(Journal_worker_coordination_host.error_message error)
      |Ok journal_day->Result.map(fun(t,action)->{t with capture=Some command},action)
        (start_value ~command:(capture_command command) ~page:None ~resolved_status ~append_day:(Some day)
          (Append{mutation_id;day=journal_day;root})))
  let insert_rejected t = Rrbvec.exists (fun stage -> stage.creation &&
    match stage.outcome with Some(Worker.Rejected _)->true|_->false) t.stages
  let terminal t = t.phase=Finished
  let retarget t ~(command:Journal_graph_projection.create_child) ~resolved_status =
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
      task_state=command.task_state;resolved=resolved_status;required=true};applied=None}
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
  let retarget_capture t ~(command:Journal_graph_projection.capture) ~resolved_status =
    match t.capture with
    | Some original when {command with task_state=original.task_state;
        status_confirmation=original.status_confirmation;
        status_intent_revision=original.status_intent_revision}=original ->
      Result.map(fun t->{t with capture=Some command})
        (retarget t ~command:(capture_command command) ~resolved_status)
    | _->Error "Capture retry does not belong to its frozen atomic payload."
  let bind t ~index ~round ~intent ~presentation =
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
  let after_child t summary =
    if not(exact_child t summary) then t,Wait "The canonical child is absent or belongs to another parent."
    else if t.append_day<>None then {(canonical_state t summary) with phase=Applying},Present t.round
    else {(canonical_state t summary) with phase=Parent},Read_parent(t.round,summary)
  let next_choice t summary =
    if not(exact_child t summary) then t,Wait "The saved child is no longer available in its parent."
    else
      let previous=stage t (Rrbvec.length t.stages-1) in
      let next=fresh ~creation:false (status_plan t summary)(Some t.desired) in
      (* Only acknowledged history may be compacted. Rounds reject callbacks
         from earlier indices, while each wire retains its original intent. *)
      writing {(canonical_state t summary) with stages=Rrbvec.of_list [previous;next];
        failure=None;applied=None} 1
  let retry t = match t.phase with
    | Writing index->writing t index
    | Finished when terminal t ->t,Ignore
    | Canonical(index,next) ->
      if t.round=Int64.max_int then t,Wait "Child attempt counter exhausted."
      else let round=Int64.succ t.round in
        {t with phase=Canonical(index,next);round;recovery=None;recovery_armed=false},Read_child round
    | Parent|Applying|Acknowledging _|Finished->
      let index=Rrbvec.length t.stages-1 in
      writing {t with applied=None} index
  let recover t message =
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
    |None when t.recovery<>None->t,Wait message
    |None->let delay=min 30.(0.5 *. (2. ** float_of_int t.backoff))in
      {t with recovery=Some{mutation_id=t.command.mutation_id;round=t.round;delay};recovery_armed=false;backoff=min 6(t.backoff+1)},Wait message
  let take_recovery t = match t.recovery,t.recovery_armed with
    |Some recovery,false->{t with recovery_armed=true},Some recovery
    |_->t,None
  let resume_recovery t recovery =
    if t.recovery=Some recovery && t.recovery_armed then retry t else t,Ignore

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
          | Worker.Confirmed_block summary when index<Rrbvec.length t.stages-1 ->
            if exact_child next summary then after_child next summary
            else next,Wait "The committed child is no longer available in its parent."
          | Worker.Confirmed_block summary->after_child next summary
          | _->next,Wait "The committed child is no longer available in its parent.")
       | Some _,Worker.Rejected _ when (match current.outcome with
           | Some(Worker.Confirmed _|Committed_pending_presentation _)->true|_->false) ->
         t,Wait "A committed child operation cannot become a rejection."
       | Some _,Worker.Rejected error ->
         let next=replace_stage t index {current with outcome=Some progress} in
         if current.creation
         then {next with failure=Some error;phase=Applying},Present t.round
         else {next with failure=Some error;phase=Canonical(index,false)},Read_child t.round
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
    | Canonical(_,true) when round=t.round -> next_choice t summary
    | Canonical(_,false) when round=t.round -> after_child t summary
    | _->t,Ignore
  let projection_ready t ~round = match t.phase with
    | Parent when t.round=round ->{t with phase=Applying},Present t.round
    | _->t,Ignore
  let canonical t = t.canonical
  let presentation t = t.current
  let rec settle_from t presentation index =
    if index=Rrbvec.length t.stages then
      let latest=stage t (index-1) in
      let matches=match latest.choice with
        | Some choice->choice.revision=t.desired.revision
        | None->not t.desired.required && t.desired.resolved=None in
      if matches || insert_rejected t then {t with phase=Finished},Complete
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
       | Ok ()->settle_from (replace_stage t index {(stage t index)with acknowledged=true}) presentation (index+1))
    | _->t,Ignore

  let rebind_ack t ~index ~round ~intent ~presentation =
    match t.phase with
    | Acknowledging expected when expected=index && round=t.round ->
      bind {t with phase=Writing index;applied=None} ~index ~round ~intent ~presentation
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

end
