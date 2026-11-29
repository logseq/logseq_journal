module Uuid = Logseq_db_types.Graph_types.Uuid

type tag_id = Uuid.t
type status_id = Uuid.t
type unit_ = Days | Weeks
type preset = Past_14_days | Past_3_months
type relative_time = [ `Preset of preset | `Custom of int * unit_ ]
type time_error = Invalid_count

let preset value = `Preset value
let default_time = preset Past_3_months

let custom ~count ~unit_ =
  let multiplier = match unit_ with Days -> 1 | Weeks -> 7 in
  if count <= 0 || count > max_int / multiplier
  then Error Invalid_count
  else Ok (`Custom (count, unit_))
;;

let time_choice time = time

type criteria = { tags : tag_id list; statuses : status_id list; time : relative_time }

let criteria ~tags ~statuses ~time =
  { tags = List.sort_uniq Uuid.compare tags; statuses = List.sort_uniq Uuid.compare statuses; time }
;;

let all = criteria ~tags:[] ~statuses:[] ~time:default_time
let tags criteria = criteria.tags
let statuses criteria = criteria.statuses
let time criteria = criteria.time

let active_count criteria =
  Bool.to_int (criteria.tags <> [])
  + Bool.to_int (criteria.statuses <> [])
  + Bool.to_int (criteria.time <> default_time)
;;

type time_control = Preset of preset | Custom of { count_text : string; unit_ : unit_ }
type sheet = { draft_tags : tag_id list; draft_statuses : status_id list; draft_time : time_control }

type preferences = { definitions : (string * criteria) list; selected_name : string option }
type preference_error = Empty_name | Duplicate_name | Name_too_long | Too_many_filters | Too_many_selections | Unknown_selection

let empty_preferences = { definitions = []; selected_name = None }
let definitions preferences = preferences.definitions
let selected_name preferences = preferences.selected_name

let preferences ~definitions ~selected_name =
  let rec validate seen = function
    | [] ->
      let definitions = List.rev seen in
      if Option.exists (fun name -> not (List.mem_assoc name definitions)) selected_name
      then Error Unknown_selection
      else Ok { definitions; selected_name }
    | (name, criteria) :: rest ->
      let name = String.trim name in
      if List.length seen = 5 then Error Too_many_filters
      else if name = "" then Error Empty_name
      else if String.length name > 128 || not (String.is_valid_utf_8 name) then Error Name_too_long
      else if List.mem_assoc name seen then Error Duplicate_name
      else if List.length criteria.tags > 100 || List.length criteria.statuses > 100
      then Error Too_many_selections
      else validate ((name, criteria) :: seen) rest
  in
  validate [] definitions
;;

type t = { applied : criteria; sheet : sheet option; preferences : preferences }
type config = preferences
type init_error = |

let initial preferences =
  let applied = Option.bind preferences.selected_name (fun name -> List.assoc_opt name preferences.definitions) in
  Ok { applied = Option.value applied ~default:all; sheet = None; preferences }
;;

type entry = Configure_directly | Native_menu of { names : string list; active_name : string option }

let entry state =
  match state.preferences.definitions with
  | [] -> Configure_directly
  | definitions -> Native_menu { names = List.map fst definitions; active_name = state.preferences.selected_name }
;;

let applied state = state.applied
let sheet state = state.sheet
let draft_tags sheet = sheet.draft_tags
let draft_statuses sheet = sheet.draft_statuses
let draft_time sheet = sheet.draft_time

let validate_draft_time sheet =
  match sheet.draft_time with
  | Preset value -> Ok (preset value)
  | Custom { count_text; unit_ } ->
    if not (String.for_all (function '0' .. '9' -> true | _ -> false) count_text)
    then Error Invalid_count
    else (
      match int_of_string_opt count_text with
      | None -> Error Invalid_count
      | Some count -> custom ~count ~unit_)
;;

let draft criteria =
  let draft_time =
    match time_choice criteria.time with
    | `Preset value -> Preset value
    | `Custom (count, unit_) -> Custom { count_text = string_of_int count; unit_ }
  in
  { draft_tags = criteria.tags; draft_statuses = criteria.statuses; draft_time }
;;

type edit = Toggle_tag of tag_id | Toggle_status of status_id | Set_time of time_control | Reset

let toggle id ids =
  if List.exists (Uuid.equal id) ids
  then List.filter (fun candidate -> not (Uuid.equal id candidate)) ids
  else id :: ids
;;

let edit_draft sheet = function
  | Toggle_tag id -> { sheet with draft_tags = toggle id sheet.draft_tags }
  | Toggle_status id -> { sheet with draft_statuses = toggle id sheet.draft_statuses }
  | Set_time draft_time -> { sheet with draft_time }
  | Reset -> draft all
;;

type command = Apply | Save_as of string | Select of string | Clear | Delete of string
type error = Invalid_time of time_error | Invalid_preferences of preference_error | No_open_sheet | Unknown_name
type input_event = Open_sheet | Edit of edit | Cancel | Submit of command
type output_instruction = Submitted of (preferences option, error) result
type transition = { next : t; effects : output_instruction list }

let validate_draft sheet =
  match validate_draft_time sheet with
  | Error error -> Error (Invalid_time error)
  | Ok time ->
    let applied = criteria ~tags:sheet.draft_tags ~statuses:sheet.draft_statuses ~time in
    if List.length applied.tags > 100 || List.length applied.statuses > 100
    then Error (Invalid_preferences Too_many_selections)
    else Ok applied
;;

let submit state command =
  let previous = state.preferences in
  let reject error = { next = state; effects = [Submitted (Error error)] } in
  let finish applied sheet preferences =
    let replacement = if preferences = previous then None else Some preferences in
    { next = { applied; sheet; preferences }; effects = [Submitted (Ok replacement)] }
  in
  let using_draft f =
    match state.sheet with
    | None -> reject No_open_sheet
    | Some sheet ->
      (match validate_draft sheet with
       | Error error -> reject error
       | Ok applied -> f applied)
  in
  match command with
  | Clear -> finish all state.sheet { previous with selected_name = None }
  | Select name ->
    (match List.assoc_opt name previous.definitions with
     | None -> reject Unknown_name
     | Some applied -> finish applied state.sheet { previous with selected_name = Some name })
  | Delete name ->
    (match state.sheet with
     | None -> reject No_open_sheet
     | Some sheet ->
       if not (List.mem_assoc name previous.definitions) then reject Unknown_name else
       let definitions = List.remove_assoc name previous.definitions in
       if previous.selected_name = Some name then
         let unchanged =
           List.sort Uuid.compare sheet.draft_tags = state.applied.tags
           && List.sort Uuid.compare sheet.draft_statuses = state.applied.statuses
           && sheet.draft_time = (draft state.applied).draft_time in
         finish all (Some (if unchanged then draft all else sheet)) { definitions; selected_name = None }
       else finish state.applied state.sheet { previous with definitions })
  | Apply -> using_draft (fun applied -> finish applied None { previous with selected_name = None })
  | Save_as name ->
    using_draft (fun applied ->
      let selected_name = Some (String.trim name) in
      match preferences ~definitions:(previous.definitions @ [name, applied]) ~selected_name with
      | Ok preferences -> finish applied None preferences
      | Error error -> reject (Invalid_preferences error))
;;

let step state event =
  match event, state.sheet with
  | Open_sheet, Some _ | Edit _, None -> { next = state; effects = [] }
  | Open_sheet, None -> { next = { state with sheet = Some (draft state.applied) }; effects = [] }
  | Edit change, Some sheet ->
    { next = { state with sheet = Some (edit_draft sheet change) }; effects = [] }
  | Cancel, _ -> { next = { state with sheet = None }; effects = [] }
  | Submit command, _ -> submit state command
;;

let show_input_event = function
  | Open_sheet -> "Open_sheet"
  | Edit (Toggle_tag _) -> "Edit(Toggle_tag)"
  | Edit (Toggle_status _) -> "Edit(Toggle_status)"
  | Edit (Set_time _) -> "Edit(Set_time)"
  | Edit Reset -> "Edit(Reset)"
  | Cancel -> "Cancel"
  | Submit Apply -> "Submit(Apply)"
  | Submit (Save_as _) -> "Submit(Save_as)"
  | Submit (Select _) -> "Submit(Select)"
  | Submit Clear -> "Submit(Clear)"
  | Submit (Delete _) -> "Submit(Delete)"
;;

let show state =
  Printf.sprintf
    "Timeline_filter(sheet=%s, saved=%d, selected=%b, active_groups=%d)"
    (if Option.is_some state.sheet then "open" else "closed")
    (List.length state.preferences.definitions)
    (Option.is_some state.preferences.selected_name)
    (active_count state.applied)
;;

module Test : Stm_spec.TEST
  with type t = t
   and type input_event = input_event
   and type output_instruction = output_instruction
   and type transition = transition
   and type config = config
   and type init_error = init_error = struct
  type nonrec t = t
  type nonrec input_event = input_event
  type nonrec output_instruction = output_instruction
  type nonrec transition = transition = { next : t; effects : output_instruction list }
  type nonrec config = config
  type nonrec init_error = init_error

  let initial = initial
  let step = step
  let show_input_event = show_input_event
  let show = show

  let precond state = function
    | Edit _ | Submit (Apply | Save_as _ | Delete _) -> Option.is_some state.sheet
    | Open_sheet | Cancel | Submit (Select _ | Clear) -> true
  ;;

  let same_ids left right = List.sort Uuid.compare left = List.sort Uuid.compare right

  let draft_matches criteria sheet =
    same_ids criteria.tags sheet.draft_tags
    && same_ids criteria.statuses sheet.draft_statuses
    && (match criteria.time, sheet.draft_time with
        | `Preset value, Preset draft_value -> value = draft_value
        | `Custom (count, unit_), Custom raw ->
          raw.count_text = string_of_int count && raw.unit_ = unit_
        | _ -> false)
  ;;

  let toggled id before after =
    let matches value = Uuid.equal id value in
    let others = List.filter (fun value -> not (matches value)) in
    let expected_count = if List.exists matches before then 0 else 1 in
    same_ids (others before) (others after)
    && List.length (List.filter matches after) = expected_count
  ;;

  let check_edit change before after =
    match change with
    | Toggle_tag id ->
      toggled id before.draft_tags after.draft_tags
      && before.draft_statuses = after.draft_statuses && before.draft_time = after.draft_time
    | Toggle_status id ->
      toggled id before.draft_statuses after.draft_statuses
      && before.draft_tags = after.draft_tags && before.draft_time = after.draft_time
    | Set_time time ->
      time = after.draft_time && before.draft_tags = after.draft_tags
      && before.draft_statuses = after.draft_statuses
    | Reset -> draft_matches all after
  ;;

  let draft_error = function
    | None -> Some No_open_sheet
    | Some sheet ->
      (match validate_draft_time sheet with
       | Error error -> Some (Invalid_time error)
       | Ok _ when List.length sheet.draft_tags > 100 || List.length sheet.draft_statuses > 100 ->
         Some (Invalid_preferences Too_many_selections)
       | Ok _ -> None)
  ;;

  let command_error state = function
    | Clear -> None
    | Select name ->
      if List.mem_assoc name state.preferences.definitions then None else Some Unknown_name
    | Delete name ->
      if Option.is_none state.sheet then Some No_open_sheet
      else if List.mem_assoc name state.preferences.definitions then None else Some Unknown_name
    | Apply -> draft_error state.sheet
    | Save_as name ->
      (match draft_error state.sheet with
       | Some _ as error -> error
       | None ->
         (* Validate the name and capacity. Successful submissions check the
            actual saved criteria separately. *)
         match preferences ~definitions:(state.preferences.definitions @ [name, all])
                 ~selected_name:(Some (String.trim name)) with
         | Ok _ -> None
         | Error error -> Some (Invalid_preferences error))
  ;;

  let check_submission state command next =
    let before = state.preferences and after = next.preferences in
    match command with
    | Select name ->
      next.sheet = state.sheet && before.definitions = after.definitions
      && after.selected_name = Some name
      && List.assoc_opt name before.definitions = Some next.applied
    | Clear ->
      next.sheet = state.sheet && before.definitions = after.definitions
      && after.selected_name = None && next.applied = all
    | Delete name ->
      after.definitions = List.filter (fun (saved_name, _) -> saved_name <> name) before.definitions
      && (if before.selected_name = Some name then
            after.selected_name = None && next.applied = all
            && (match state.sheet, next.sheet with
                | Some sheet, Some next_sheet when draft_matches state.applied sheet ->
                  draft_matches all next_sheet
                | Some sheet, Some next_sheet -> next_sheet = sheet
                | _ -> false)
          else
            next.sheet = state.sheet && next.applied = state.applied
            && before.selected_name = after.selected_name)
    | Apply | Save_as _ ->
      next.sheet = None
      && Option.exists (fun sheet ->
        next.applied.tags = List.sort Uuid.compare sheet.draft_tags
        && next.applied.statuses = List.sort Uuid.compare sheet.draft_statuses
        && validate_draft_time sheet = Ok next.applied.time) state.sheet
      && (match command with
          | Apply -> after.selected_name = None && before.definitions = after.definitions
          | Save_as name ->
            let name = String.trim name in
            after.selected_name = Some name && after.definitions = before.definitions @ [name, next.applied]
          | _ -> false)
  ;;

  let postcond state event { next; effects } =
    match event with
    | Submit command ->
      (match command_error state command, effects with
       | Some expected, [Submitted (Error actual)] -> actual = expected && next = state
       | None, [Submitted (Ok replacement)] ->
         (match replacement with
          | None -> next.preferences = state.preferences
          | Some retained -> next.preferences = retained && retained <> state.preferences)
         && check_submission state command next
       | _ -> false)
    | Open_sheet | Cancel | Edit _ ->
      effects = [] && next.applied = state.applied && next.preferences = state.preferences
      && (match event, state.sheet, next.sheet with
          | Cancel, _, None | Edit _, None, None -> true
          | Open_sheet, Some before, Some after -> after = before
          | Open_sheet, None, Some after -> draft_matches state.applied after
          | Edit change, Some before, Some after -> check_edit change before after
          | _ -> false)
  ;;

  let sample_ids =
    List.init 3 (fun index ->
      Result.get_ok (Uuid.of_string (Printf.sprintf "00000000-0000-4000-8000-%012d" index)))
  ;;

  let arb_input_event state =
    let names = List.map fst state.preferences.definitions in
    let fresh_name =
      (* Six candidates suffice for at most five saved names. *)
      List.init 6 (fun index -> Printf.sprintf "Filter %d" index)
      |> List.find (fun name -> not (List.mem name names))
    in
    let events = [Open_sheet; Cancel; Submit Clear; Submit (Select fresh_name)]
      @ List.map (fun name -> Submit (Select name)) names in
    let events =
      match state.sheet with
      | None -> events
      | Some sheet ->
        events
        @ [ Edit Reset
          ; Edit (Set_time (Preset Past_14_days))
          ; Edit (Set_time (Custom { count_text = "02"; unit_ = Weeks }))
          ; Edit (Set_time (Custom { count_text = "0"; unit_ = Days }))
          ; Submit Apply
          ; Submit (Save_as (" " ^ fresh_name ^ " "))
          ; Submit (Save_as " ")
          ; Submit (Delete fresh_name)
          ]
        @ List.concat_map (fun name -> [Submit (Delete name); Submit (Save_as name)]) names
        @ List.map (fun id -> Edit (Toggle_tag id)) (List.sort_uniq Uuid.compare (sample_ids @ sheet.draft_tags))
        @ List.map (fun id -> Edit (Toggle_status id)) (List.sort_uniq Uuid.compare (sample_ids @ sheet.draft_statuses))
    in
    QCheck.oneof_list ~print:show_input_event events
  ;;
end
