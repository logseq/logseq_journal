module type Mirror = sig
  type generation
  type receipt
  type error

  val equal_generation : generation -> generation -> bool
  val stale : error
end

module Make (Mirror : Mirror) = struct
  open Mirror

  type lease =
    | Held
    | Released

  type config =
    | Canonical of generation
    | Legacy_cancelled of lease
    | Recovered of receipt

  type input_event =
    | Commit_requested of receipt option
    | Canonical_checked of generation option
    | Rename_finished of (receipt, error) result
    | Confirmation_finished of bool
    | Cancel_requested
    | Release_finished of (unit, string) result

  type output_instruction =
    | Check_canonical
    | Rename_canonical
    | Confirm of receipt * [ `After_rename | `Replay ]
    | Collect_retired
    | Warn_confirmation_pending
    | Release_lease of [ `Checked | `Best_effort ]
    | Commit_result of (receipt, error) result
    | Cancel_result of (unit, string) result

  type durability =
    | Unconfirmed
    | Durable

  type retirement =
    | Ready of generation
    | Cancelled
    | Retired of receipt * durability

  type phase =
    | Idle
    | Checking_canonical
    | Renaming
    | Confirming
    | Releasing

  type t =
    { retirement : retirement
    ; lease : lease
    ; phase : phase
    }

  type transition =
    { next : t
    ; effects : output_instruction list
    }

  type init_error = |

  let initial config =
    let retirement, lease =
      match config with
      | Canonical generation -> Ready generation, Held
      | Legacy_cancelled lease -> Cancelled, lease
      | Recovered receipt -> Retired (receipt, Durable), Released
    in
    Ok { retirement; lease; phase = Idle }
  ;;

  let is_durable state =
    match state.retirement with
    | Retired (_, Durable) -> true
    | Ready _ | Cancelled | Retired (_, Unconfirmed) -> false
  ;;

  let phase state = state.phase

  let step state event =
    let idle effects = { next = { state with phase = Idle }; effects } in
    let stale = Commit_result (Error stale) in
    match state.phase, state.retirement, event with
    | Idle, retirement, Commit_requested receipt ->
      (match retirement, receipt with
       | Retired (result, _), _ ->
         { next = { state with phase = Confirming }
         ; effects = [ Confirm (result, `Replay) ]
         }
       | _, Some result ->
         { next =
             { state with retirement = Retired (result, Unconfirmed); phase = Confirming }
         ; effects = [ Confirm (result, `Replay) ]
         }
       | Ready _, None when state.lease = Held ->
         { next = { state with phase = Checking_canonical }
         ; effects = [ Check_canonical ]
         }
       | _, None -> idle [ stale ])
    | Checking_canonical, Ready expected, Canonical_checked observed ->
      (match observed with
       | Some actual when equal_generation expected actual ->
         { next = { state with phase = Renaming }; effects = [ Rename_canonical ] }
       | _ -> idle [ stale ])
    | Renaming, Ready _, Rename_finished (Error error) ->
      idle [ Commit_result (Error error) ]
    | Renaming, Ready _, Rename_finished (Ok result) ->
      { next =
          { retirement = Retired (result, Unconfirmed)
          ; lease = Released
          ; phase = Confirming
          }
      ; effects = [ Release_lease `Best_effort; Confirm (result, `After_rename) ]
      }
    | Confirming, Retired (result, _), Confirmation_finished true ->
      { next = { state with retirement = Retired (result, Durable); phase = Idle }
      ; effects = [ Collect_retired; Commit_result (Ok result) ]
      }
    | Confirming, Retired (result, _), Confirmation_finished false ->
      idle [ Warn_confirmation_pending; Commit_result (Ok result) ]
    | Idle, _, Cancel_requested when state.lease = Held ->
      { next = { state with phase = Releasing }; effects = [ Release_lease `Checked ] }
    | Idle, (Cancelled | Retired (_, _)), Cancel_requested ->
      idle [ Cancel_result (Ok ()) ]
    | Releasing, _, Release_finished (Error error) -> idle [ Cancel_result (Error error) ]
    | Releasing, retirement, Release_finished (Ok ()) ->
      let retirement =
        match retirement with
        | Ready _ -> Cancelled
        | _ -> retirement
      in
      { next = { retirement; lease = Released; phase = Idle }
      ; effects = [ Cancel_result (Ok ()) ]
      }
    | _ -> { next = state; effects = [] }
  ;;

  let show_input_event = function
    | Commit_requested None -> "commit requested"
    | Commit_requested (Some _) -> "commit requested with receipt"
    | Canonical_checked None -> "canonical identity unavailable"
    | Canonical_checked (Some _) -> "canonical identity observed"
    | Rename_finished (Ok _) -> "rename succeeded"
    | Rename_finished (Error _) -> "rename failed"
    | Confirmation_finished true -> "confirmation succeeded"
    | Confirmation_finished false -> "confirmation pending"
    | Cancel_requested -> "cancel requested"
    | Release_finished (Ok ()) -> "lease released"
    | Release_finished (Error _) -> "release failed"
  ;;

  let show state =
    let retirement =
      match state.retirement with
      | Ready _ -> "ready"
      | Cancelled -> "cancelled"
      | Retired (_, Unconfirmed) -> "retired, confirmation pending"
      | Retired (_, Durable) -> "retired and durable"
    in
    let lease =
      match state.lease with
      | Held -> "lease held"
      | Released -> "lease released"
    in
    let phase =
      match state.phase with
      | Idle -> "idle"
      | Checking_canonical -> "checking canonical"
      | Renaming -> "renaming"
      | Confirming -> "confirming"
      | Releasing -> "releasing lease"
    in
    String.concat "; " [ retirement; lease; phase ]
  ;;
end
