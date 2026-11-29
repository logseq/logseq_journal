module Planner = Journal_graph_favorites_plan
module Test = Planner.Test
module Worker = Planner.Worker
module Uuid = Planner.Graph.Uuid

let uuid suffix =
  Result.get_ok (Uuid.of_string ("b2000000-0000-4000-8000-00000000000" ^ suffix))
;;

let step state input =
  if not (Test.precond state input)
  then failwith ("Favorites precondition: " ^ Test.show_input_event input);
  let result = Test.step state input in
  if not (Test.postcond state input result)
  then failwith ("Favorites postcondition: " ^ Test.show_input_event input ^ " from " ^ Test.show state);
  result
;;

let test_pending_target_recheck () =
  let scope, target, membership_uuid = uuid "1", uuid "2", uuid "3" in
  let initial = Result.get_ok (Test.initial ()) in
  let request : Journal_graph_request.favorites_request =
    { graph_generation = 1; request_generation = 1L; limit = 50; cursor = None }
  in
  let list_read =
    match (step initial (Planner.Load request)).effects with
    | [ Planner.Read { operation; query = Worker.Favorites None; _ } ] -> operation
    | _ -> failwith "Expected the initial Favorites list read."
  in
  let value =
    Coordination_test_fixture.favorites ~favorites_page:(Some scope)
      [ { membership_uuid; membership_order = "a"; membership_revision = "synthetic"
        ; target = Worker_pure_data.V2_favorite_page
            { uuid = target; title = "Synthetic"; revision = "synthetic" }
        } ]
  in
  let loaded = step initial (List_completed (list_read, value)) in
  let held =
    match loaded.effects with
    | [ Planner.Read { operation; query = Worker.Page { uuid; _ }; _ }
      ; Planner.Read { query = Worker.Child_members { parent; after = None; _ }; _ }
      ; Planner.Respond (Favorites_loaded _) ]
      when Uuid.equal uuid target && Uuid.equal parent scope -> operation
    | _ -> failwith "Expected target and membership reads in order before the list notification."
  in
  let changed = step loaded.next (Changes { blocks = []; pages = [ target ]; structures = [] }) in
  if changed.effects <> [] then failwith "An in-flight target should retain its slot until completion.";
  let reply = Planner.Page_completed (held, V2_missing_page { uuid = target; revision = "synthetic" }) in
  let replacement = step changed.next reply in
  let retry =
    match replacement.effects with
    | [ Planner.Read { operation; demand = Background; query = Worker.Page { uuid; _ }; _ } ]
      when Uuid.equal uuid target -> operation
    | _ -> failwith "Expected a replacement read before considering the held snapshot."
  in
  (match (step loaded.next reply).effects with
   | [ Planner.Respond Favorites_invalidated
     ; Observe_reference (Page_snapshot (V2_missing_page _)) ] -> ()
   | _ -> failwith "The earlier state must still complete the original target read.");
  let retired = (step replacement.next Reset).next in
  let late = step retired (Page_completed (retry, V2_missing_page { uuid = target; revision = "synthetic" })) in
  if late.effects <> [] then failwith "A retired target read produced instructions.";
  let abandoned = step changed.next (Abandoned held) in
  let refreshed =
    step abandoned.next (Changes { blocks = []; pages = [ target ]; structures = [] })
  in
  let fresh_read =
    match refreshed.effects with
    | [ Planner.Read { operation; demand = Background; query = Worker.Page { uuid; _ }; _ } ]
      when Uuid.equal uuid target -> operation
    | _ -> failwith "A change after abandonment must issue a new target read."
  in
  let duplicate = step refreshed.next (Abandoned held) in
  let old_reply = step duplicate.next reply in
  if old_reply.effects <> [] then failwith "A cancelled target read produced instructions.";
  let fresh_reply =
    step old_reply.next
      (Page_completed (fresh_read, V2_missing_page { uuid = target; revision = "synthetic" }))
  in
  (match fresh_reply.effects with
   | [ Planner.Respond Favorites_invalidated
     ; Observe_reference (Page_snapshot (V2_missing_page _)) ] -> ()
   | _ -> failwith "An old cancellation must leave the replacement able to complete.");
  let random = Random.State.make [| 41; 8 |] in
  let rec generated state remaining =
    if remaining > 0 then (
      let input = (Test.arb_input_event state).gen random in
      generated (step state input).next (remaining - 1))
  in
  for _trial = 1 to 100 do
    generated loaded.next 12
  done
;;

let () = test_pending_target_recheck ()
