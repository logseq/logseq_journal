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

  module Test (Fixtures : sig
      val different_generation : generation -> generation
      val renamed_receipt : receipt
      val observed_receipt : receipt
      val rename_error : error
      val equal_receipt : receipt -> receipt -> bool
      val equal_error : error -> error -> bool
    end) =
  struct
    type nonrec t = t
    type nonrec config = config
    type nonrec init_error = init_error
    type nonrec input_event = input_event
    type nonrec output_instruction = output_instruction

    type nonrec transition = transition =
      { next : t
      ; effects : output_instruction list
      }

    let initial = initial
    let step = step
    let show_input_event = show_input_event
    let show = show

    let precond state event =
      match state.phase, event with
      | Idle, (Commit_requested _ | Cancel_requested)
      | Checking_canonical, Canonical_checked _
      | Renaming, Rename_finished _
      | Confirming, Confirmation_finished _
      | Releasing, Release_finished _ -> true
      | _ -> false
    ;;

    let arb_input_event state =
      let candidates =
        match state.phase, state.retirement with
        | Idle, _ ->
          [ Commit_requested None
          ; Commit_requested (Some Fixtures.observed_receipt)
          ; Cancel_requested
          ]
        | Checking_canonical, Ready generation ->
          [ Canonical_checked None
          ; Canonical_checked (Some generation)
          ; Canonical_checked (Some (Fixtures.different_generation generation))
          ]
        | Checking_canonical, _ -> [ Canonical_checked None ]
        | Renaming, _ ->
          [ Rename_finished (Ok Fixtures.renamed_receipt)
          ; Rename_finished (Error Fixtures.rename_error)
          ]
        | Confirming, _ -> [ Confirmation_finished false; Confirmation_finished true ]
        | Releasing, _ ->
          [ Release_finished (Ok ()); Release_finished (Error "lease busy") ]
      in
      QCheck.oneof_list ~print:show_input_event candidates
    ;;

    let same_retirement before after =
      match before, after with
      | Ready a, Ready b -> equal_generation a b
      | Retired (a, a_durability), Retired (b, b_durability) ->
        Fixtures.equal_receipt a b && a_durability = b_durability
      | Cancelled, Cancelled -> true
      | _ -> false
    ;;

    let canonical_allowed state =
      match state.retirement with
      | Ready _ -> state.lease = Held
      | Cancelled | Retired _ -> false
    ;;

    let generation_matches state observed =
      match state.retirement, observed with
      | Ready expected, Some actual -> equal_generation expected actual
      | _ -> false
    ;;

    let evidence state observed =
      match state.retirement with
      | Retired (receipt, _) -> Some receipt
      | Ready _ | Cancelled -> observed
    ;;

    let postcond state event { next; effects } =
      let unchanged = same_retirement state.retirement next.retirement in
      let still_idle = next.phase = Idle && unchanged in
      let retired_as receipt =
        match next.retirement with
        | Retired (actual, _) -> Fixtures.equal_receipt receipt actual
        | Ready _ | Cancelled -> false
      in
      let matches_evidence receipt observed =
        Option.exists (Fixtures.equal_receipt receipt) (evidence state observed)
      in
      if not (precond state event)
      then
        unchanged && next.phase = state.phase && next.lease = state.lease && effects = []
      else (
        let lease =
          match event with
          | Rename_finished (Ok _) | Release_finished (Ok ()) -> Released
          | _ -> state.lease
        in
        next.lease = lease
        && is_durable next = (is_durable state || event = Confirmation_finished true)
        &&
        match effects, event with
        | [ Check_canonical ], Commit_requested None ->
          canonical_allowed state && next.phase = Checking_canonical && unchanged
        | [ Rename_canonical ], Canonical_checked observed ->
          canonical_allowed state
          && generation_matches state observed
          && next.phase = Renaming
          && unchanged
        | [ Confirm (receipt, `Replay) ], Commit_requested observed ->
          matches_evidence receipt observed
          && next.phase = Confirming
          && retired_as receipt
        | ( [ Release_lease `Best_effort; Confirm (receipt, `After_rename) ]
          , Rename_finished (Ok renamed) ) ->
          Fixtures.equal_receipt receipt renamed
          && next.phase = Confirming
          && retired_as receipt
        | [ Release_lease `Checked ], Cancel_requested ->
          state.lease = Held && next.phase = Releasing && unchanged
        | [ Cancel_result result ], Release_finished completed ->
          result = completed
          && next.phase = Idle
          &&
            (match state.retirement, completed with
            | Ready _, Ok () -> next.retirement = Cancelled
            | _ -> unchanged)
        | [ Cancel_result (Ok ()) ], Cancel_requested ->
          state.lease = Released && still_idle
        | [ Commit_result (Error error) ], Rename_finished (Error failure) ->
          Fixtures.equal_error error failure && still_idle
        | [ Commit_result (Error error) ], Canonical_checked observed ->
          Fixtures.equal_error error stale
          && (not (generation_matches state observed))
          && still_idle
        | [ Commit_result (Error error) ], Commit_requested None ->
          Fixtures.equal_error error stale
          && (not (canonical_allowed state))
          && Option.is_none (evidence state None)
          && still_idle
        | [ Collect_retired; Commit_result (Ok receipt) ], Confirmation_finished true
        | ( [ Warn_confirmation_pending; Commit_result (Ok receipt) ]
          , Confirmation_finished false ) ->
          matches_evidence receipt None && next.phase = Idle && retired_as receipt
        | _ -> false)
    ;;
  end
end
