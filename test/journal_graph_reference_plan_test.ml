module Contract = Journal_graph_reference_plan.Test

let check_sequence seed =
  let random = Random.State.make [| seed |] in
  let rec check remaining state =
    if remaining > 0
    then (
      let arbitrary = Contract.arb_input_event state in
      let event = QCheck.Gen.generate1 ~rand:random arbitrary.gen in
      let description () =
        Printf.sprintf "%s in %s at step %d"
          (Contract.show_input_event event) (Contract.show state) (64 - remaining)
      in
      if not (Contract.precond state event) then failwith ("inadmissible " ^ description ());
      let transition = Contract.step state event in
      if not (Contract.postcond state event transition) then failwith ("invalid transition for " ^ description ());
      check (remaining - 1) transition.next)
  in
  check 64 (Result.get_ok (Contract.initial ()));
  true
;;

let () =
  QCheck.Test.make ~name:"reference plan preserves ordered requests and source fences" ~count:128
    QCheck.(int_bound 1_000_000) check_sequence
  |> QCheck.Test.check_exn ~rand:(Random.State.make [| 2409 |])
;;
