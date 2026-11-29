module Dispatch = Journal_action_dispatch.Make (struct
    type t = int

    let show = string_of_int
    let gen = QCheck.Gen.nat
  end)

module Test = Dispatch.Test

let check_transition state event =
  let description () = Test.show state ^ " + " ^ Test.show_input_event event in
  if not (Test.precond state event) then failwith ("inadmissible input: " ^ description ());
  let transition = Test.step state event in
  if not (Test.postcond state event transition) then
    failwith ("postcondition failed: " ^ description ());
  transition
;;

let () =
  let open Dispatch in
  let initial = match Test.initial () with Ok state -> state in
  let check_reentrant_delivery state (event, expected) =
    let { Test.next; effects } = check_transition state event in
    let delivered = List.map (fun (Deliver value) -> value) effects in
    if delivered <> expected then
      failwith ("unexpected delivery after " ^ Test.show_input_event event);
    next
  in
  let state =
    List.fold_left
      check_reentrant_delivery
      initial
      [ Submit 1, [ 1 ]
      ; Submit 2, []
      ; Submit 3, []
      ; Delivery_returned, [ 2 ]
      ; Submit 4, []
      ; Delivery_returned, [ 3 ]
      ; Delivery_returned, [ 4 ]
      ; Delivery_returned, []
      ; Submit 5, [ 5 ]
      ]
  in
  let random = Random.State.make [| 2026; 11; 29 |] in
  let rec check_generated count state =
    if count > 0 then (
      let event = QCheck.Gen.generate1 ~rand:random (Test.arb_input_event state).gen in
      check_generated (count - 1) (check_transition state event).next)
  in
  check_generated 1024 state
;;
