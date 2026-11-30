module Make (Action : sig
    type t

    val show : t -> string
    val gen : t QCheck.Gen.t
  end) =
struct
  module Machine = struct
    type t = Idle | Delivering of Action.t Rrbvec.t
    type input_event = Submit of Action.t | Delivery_returned
    type output_instruction = Deliver of Action.t
    type transition = { next : t; effects : output_instruction list }
    type config = unit
    type init_error = |

    let initial () = Ok Idle

    let step state event =
      match state, event with
      | Idle, Submit action -> { next = Delivering Rrbvec.empty; effects = [ Deliver action ] }
      | Delivering pending, Submit action ->
        { next = Delivering (Rrbvec.push_back pending action); effects = [] }
      | Delivering pending, Delivery_returned ->
        (match Rrbvec.pop_front pending with
         | None -> { next = Idle; effects = [] }
         | Some (action, pending) ->
           { next = Delivering pending; effects = [ Deliver action ] })
      | Idle, Delivery_returned -> { next = state; effects = [] }
    ;;

    let show_input_event = function
      | Submit action -> "Submit " ^ Action.show action
      | Delivery_returned -> "Delivery_returned"
    ;;

    let show = function
      | Idle -> "Idle"
      | Delivering pending -> Printf.sprintf "Delivering (%d waiting)" (Rrbvec.length pending)
    ;;
  end

  include Machine

  module Test = struct
    include Machine

    let precond state event =
      match state, event with
      | Idle, Delivery_returned -> false
      | _ -> true
    ;;

    let postcond state event { next; effects } =
      let pending_is expected =
        match next with
        | Idle -> false
        | Delivering pending -> List.equal ( == ) expected (Rrbvec.to_list pending)
      in
      let delivers expected =
        match effects with
        | [ Deliver actual ] -> actual == expected
        | _ -> false
      in
      match state, event with
      | Idle, Submit action -> pending_is [] && delivers action
      | Delivering pending, Submit action ->
        pending_is (Rrbvec.to_list pending @ [ action ]) && effects = []
      | Delivering pending, Delivery_returned ->
        (match Rrbvec.to_list pending with
         | [] -> next = Idle && effects = []
         | first :: rest -> pending_is rest && delivers first)
      | Idle, Delivery_returned -> next = Idle && effects = []
    ;;

    let arb_input_event state =
      let open QCheck.Gen in
      let submit = map (fun action -> Submit action) Action.gen in
      let gen =
        match state with
        | Idle -> submit
        | Delivering _ -> oneof [ submit; return Delivery_returned ]
      in
      QCheck.make ~print:show_input_event gen
    ;;
  end
end
