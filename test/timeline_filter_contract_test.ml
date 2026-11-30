module Filter = Journal_timeline_filter.Timeline_filter
module Test = Filter.Test

let uuid suffix =
  match Filter.Uuid.of_string ("00000000-0000-4000-8000-00000000000" ^ suffix) with
  | Ok uuid -> uuid
  | Error message -> failwith message
;;

let get = function Ok value -> value | Error _ -> failwith "expected valid filter"
let draft state = Option.get (Filter.sheet state)

let step state event =
  let transition = Test.step state event in
  assert (Test.postcond state event transition);
  transition
;;

let restore preferences = get (Test.initial preferences)
let open_sheet state = (step state Open_sheet).next
let edit state change = (step state (Edit change)).next
let cancel state = (step state Cancel).next

let submit_result state command =
  match step state (Submit command) with
  | { next; effects = [Submitted (Ok replacement)] } -> Ok (next, replacement)
  | { effects = [Submitted (Error error)]; _ } -> Error error
  | _ -> failwith "expected one Timeline filter submission reply"
;;

let () =
  let tag = uuid "1" and status = uuid "2" in
  let saved = Filter.criteria ~tags:[ tag; tag ] ~statuses:[ status ] ~time:(Filter.preset Past_3_months) in
  assert (Filter.tags saved = [ tag ]);
  assert (Filter.active_count saved = 2);
  let prefs = get (Filter.preferences ~definitions:["Work", saved] ~selected_name:(Some "Work")) in
  let restored = restore prefs in
  let submit state command = fst (get (submit_result state command)) in
  let assert_default state =
    let criteria = Filter.applied state in
    assert (Filter.time criteria = Filter.preset Past_3_months);
    assert (Filter.active_count criteria = 0)
  in
  assert_default (restore Filter.empty_preferences);
  assert_default (submit restored Clear);
  assert (Filter.sheet restored = None);
  let reset = edit (open_sheet restored) Reset in
  assert (Filter.draft_tags (draft reset) = []);
  assert (Filter.draft_time (draft reset) = Preset Past_3_months);
  assert_default (submit reset Apply);
  assert (Filter.active_count (Filter.applied reset) = 2);
  assert (Filter.applied (cancel reset) = saved);
  assert (Filter.applied (submit reset Apply) = Filter.all);
  let draft_state = open_sheet restored in
  let invalid = edit draft_state (Set_time (Custom { count_text = "0"; unit_ = Weeks })) in
  assert (submit_result invalid Apply = Error (Invalid_time Invalid_count));
  assert (Filter.custom ~count:max_int ~unit_:Weeks = Error Invalid_count);
  let custom = edit invalid (Set_time (Custom { count_text = "2"; unit_ = Weeks })) in
  let applied = submit (open_sheet custom) Apply in
  assert (Filter.sheet applied = None);
  assert (Filter.active_count (Filter.applied applied) = 3);
  assert (Filter.time (Filter.applied applied) = get (Filter.custom ~count:2 ~unit_:Weeks));
  let toggled = edit (open_sheet applied) (Toggle_status status) in
  assert (Filter.draft_statuses (draft toggled) = []);
  assert (Filter.applied (cancel toggled) = Filter.applied applied);
  let empty_entry = Filter.entry (restore Filter.empty_preferences) in
  assert (empty_entry.names = [] && empty_entry.active_name = None);
  let entry = Filter.entry restored in
  assert (entry.names = ["Work"] && entry.active_name = Some "Work");
  assert (submit_result draft_state (Save_as " ") = Error (Invalid_preferences Empty_name));
  assert (submit_result draft_state (Save_as " Work ") = Error (Invalid_preferences Duplicate_name));
  let saved, replacement = get (submit_result custom (Save_as " Custom ")) in
  let prefs = Option.get replacement in
  assert (Filter.selected_name prefs = Some "Custom");
  assert (Filter.applied (restore prefs) = Filter.applied saved);
  let _, replacement = get (submit_result (open_sheet saved) Apply) in
  assert (Filter.selected_name (Option.get replacement) = None);
  assert (Filter.definitions (Option.get replacement) = Filter.definitions prefs);
  let full = get (Filter.preferences ~definitions:(List.init 5 (fun index -> string_of_int index, Filter.all)) ~selected_name:None) in
  let draft = open_sheet (restore full) in
  assert (submit_result draft (Save_as "sixth") = Error (Invalid_preferences Too_many_filters));
  assert (snd (get (submit_result draft Apply)) = None);
  let delete state name = get (submit_result state (Delete name)) in
  let active = open_sheet saved in
  assert (submit_result saved (Delete "Custom") = Error No_open_sheet);
  assert (submit_result active (Delete " Custom ") = Error Unknown_name);
  let deleted, replacement = delete active "Custom" in
  let persisted = Option.get replacement in
  assert (List.map fst (Filter.definitions persisted) = ["Work"]);
  assert (Filter.selected_name persisted = None);
  assert (Filter.applied (restore persisted) = Filter.all);
  assert (Filter.applied deleted = Filter.all);
  assert (Filter.applied (submit deleted Apply) = Filter.all);
  let edited = edit active (Set_time (Custom { count_text = "0"; unit_ = Weeks })) in
  assert (Filter.sheet (fst (delete edited "Custom")) = Filter.sheet edited);
  let inactive, replacement = delete active "Work" in
  assert (Filter.sheet inactive = Filter.sheet active);
  assert (Filter.applied inactive = Filter.applied active);
  let persisted = Option.get replacement in
  assert (Filter.selected_name persisted = Some "Custom");
  assert (Filter.applied (restore persisted) = Filter.applied active);
  let anonymous = open_sheet (submit active Apply) in
  let deleted, replacement = delete anonymous "Work" in
  assert (Filter.applied deleted = Filter.applied anonymous);
  assert (Filter.sheet deleted = Filter.sheet anonymous);
  assert (Filter.selected_name (Option.get replacement) = None);
  let freed, _ = delete draft "2" in
  let _, replacement = get (submit_result freed (Save_as "sixth")) in
  assert (List.map fst (Filter.definitions (Option.get replacement)) = ["0"; "1"; "3"; "4"; "sixth"]);
  List.iter (fun (toggle, selected) ->
    let ids = List.init 101 (fun index ->
      get (Filter.Uuid.of_string (Printf.sprintf "00000000-0000-4000-8000-%012d" index))) in
    let over = List.fold_left (fun state id -> edit state (toggle id)) draft ids in
    assert (submit_result over Apply = Error (Invalid_preferences Too_many_selections));
    assert (submit_result over (Save_as "Another") = Error (Invalid_preferences Too_many_selections));
    let reduced = edit over (toggle (List.hd ids)) in
    assert (List.length (selected (Filter.applied (submit reduced Apply))) = 100))
    [(fun id -> Filter.Toggle_tag id), Filter.tags; (fun id -> Filter.Toggle_status id), Filter.statuses]
;;

let () =
  let event_count = 40 in
  let sequences =
    QCheck.Test.make ~name:"Timeline filter reducer contract" ~count:400 QCheck.int
      (fun seed ->
        let rand = Random.State.make [| seed |] in
        let rec check remaining state =
          if remaining = 0 then true else
          let arbitrary = Test.arb_input_event state in
          let event = QCheck.Gen.generate1 ~rand arbitrary.gen in
          let report reason =
            QCheck.Test.fail_reportf "%s at step %d: %s in %s"
              reason (event_count - remaining + 1) (Test.show_input_event event) (Test.show state) in
          if not (Test.precond state event) then report "Generator violated precondition";
          let transition = Test.step state event in
          if not (Test.postcond state event transition) then report "Transition violated postcondition";
          check (remaining - 1) transition.next
        in
        check event_count (restore Filter.empty_preferences))
  in
  QCheck.Test.check_exn ~rand:(Random.State.make [| 20261129 |]) sequences
;;
