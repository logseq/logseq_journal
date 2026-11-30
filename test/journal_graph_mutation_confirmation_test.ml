module Confirmation = Journal_graph_mutation_confirmation
module Test = Confirmation.Test

let check state event =
  let context = Test.show_input_event event ^ " in " ^ Test.show state in
  if not (Test.precond state event) then failwith ("inadmissible input: " ^ context);
  let transition = Test.step state event in
  if not (Test.postcond state event transition) then failwith ("invalid transition: " ^ context);
  transition
;;

let scheduled state event =
  let { Test.next; effects } = check state event in
  match effects with
  | [Confirmation.Read_summary { read; _ }] -> next, read
  | _ -> failwith "confirmation did not schedule a read"
;;

let expect_superseded state read stamp =
  match (check state (Confirmation.Stale_cursor { read; stamp })).effects with
  | [Confirmation.Failed "The target confirmation was superseded."] -> ()
  | _ -> failwith "superseded read proceeded"
;;

let () =
  let initial = Test.initial () |> Result.get_ok in
  let target = "f1000000-0000-4000-8000-000000000001" in
  let separate_target = "f1000000-0000-4000-8000-000000000002" in
  let start block_id stamp = Confirmation.Start { purpose = Updated { block_id }; stamp } in
  let delete = Confirmation.Delete_conflict_refresh { block_id = separate_target } in
  let retry read stamp = Confirmation.Stale_cursor { read; stamp } in
  let state, first = scheduled initial (start target 1L) in
  let state, separate = scheduled state (Start { purpose = delete; stamp = 2L }) in
  let state, replaced = scheduled state (start target 3L) in
  expect_superseded state first 4L;
  let state, first_retry = scheduled state (retry replaced 4L) in
  expect_superseded state replaced 5L;
  let state, second_retry = scheduled state (retry first_retry 5L) in
  expect_superseded state first_retry 6L;
  (match (check state (retry second_retry 6L)).effects with
   | [Confirmation.Retry_exhausted] -> ()
   | _ -> failwith "confirmation exceeded its retry budget");
  let state, separate_retry = scheduled state (retry separate 6L) in
  let uuid = Confirmation.Graph.Uuid.of_string separate_target |> Result.get_ok in
  let missing =
    Worker_pure_read.For_worker.block_summary
      ~lookup:(V2_missing_block { uuid; revision = "missing" })
      ~page:None ~items:[] ~next:None ~scope_revision:"scope" ~generation:"generation"
      ~projection_revision:"projection"
  in
  let deliver read = check state (Confirmation.Summary { read; value = missing; stamp = 7L }) in
  (match (deliver separate).effects with
   | [Confirmation.Failed "The target confirmation was superseded."] -> ()
   | _ -> failwith "a superseded summary settled the deletion");
  let terminal = deliver separate_retry in
  (match terminal.effects with
   | [Confirmation.Absent { purpose; block_id }]
     when purpose = delete && block_id = separate_target -> ()
   | _ -> failwith "the current summary did not settle the deletion");
  if not (Confirmation.current terminal.next separate_retry) then
    failwith "finishing lost the stamp for publication";
  let repeated =
    check terminal.next (Confirmation.Summary { read = separate_retry; value = missing; stamp = 7L })
  in
  let late_retry = check terminal.next (retry separate_retry 7L) in
  if repeated.effects <> [] || late_retry.effects <> [] then
    failwith
      (Printf.sprintf "finished confirmation emitted instructions (repeated summary: %d, late stale cursor: %d)"
         (List.length repeated.effects) (List.length late_retry.effects));
  let message = "Worker could not read the target." in
  let failed = check state (Confirmation.Read_failed { read = separate_retry; message }) in
  (match failed.effects with
   | [Confirmation.Failed actual] when actual = message -> ()
   | _ -> failwith "ordinary read failure lost the original message");
  let late_summary =
    check failed.next (Confirmation.Summary { read = separate_retry; value = missing; stamp = 7L })
  in
  let late_cursor = check failed.next (retry separate_retry 7L) in
  if late_summary.effects <> [] || late_cursor.effects <> []
     || Confirmation.awaiting failed.next separate_retry
     || not (Confirmation.current failed.next separate_retry)
  then
    failwith
      (Printf.sprintf "failed read did not finish (late summary: %d, late stale cursor: %d)"
         (List.length late_summary.effects) (List.length late_cursor.effects));
  let state = (check terminal.next Reset).next in
  expect_superseded state separate_retry 7L;
  let random = Random.State.make [| 0x5a17 |] in
  ignore
    (List.fold_left
       (fun state _ ->
         let arb = Test.arb_input_event state in
         let event = QCheck.Gen.generate1 ~rand:random arb.gen in
         (check state event).next)
       initial
       (List.init 128 Fun.id))
;;
