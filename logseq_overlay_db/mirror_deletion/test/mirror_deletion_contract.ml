type generation =
  | Original
  | Replacement

type receipt =
  | Original_receipt
  | Observed_receipt

type error =
  | Stale
  | Rename_failed

module Machine = Logseq_overlay_db_mirror_deletion.Mirror_deletion.Make (struct
    type nonrec generation = generation
    type nonrec receipt = receipt
    type nonrec error = error

    let equal_generation = ( = )
    let stale = Stale
  end)

include Machine

let precond state event =
  match phase state, event with
  | Idle, (Commit_requested _ | Cancel_requested)
  | Checking_canonical, Canonical_checked _
  | Renaming, Rename_finished _
  | Confirming, Confirmation_finished _
  | Releasing, Release_finished _ -> true
  | _ -> false
;;

let arb_input_event state =
  let candidates =
    match phase state with
    | Idle ->
      [ Commit_requested None
      ; Commit_requested (Some Observed_receipt)
      ; Cancel_requested
      ]
    | Checking_canonical ->
      [ Canonical_checked None
      ; Canonical_checked (Some Original)
      ; Canonical_checked (Some Replacement)
      ]
    | Renaming ->
      [ Rename_finished (Ok Original_receipt); Rename_finished (Error Rename_failed) ]
    | Confirming -> [ Confirmation_finished false; Confirmation_finished true ]
    | Releasing -> [ Release_finished (Ok ()); Release_finished (Error "lease busy") ]
  in
  QCheck.oneof_list ~print:show_input_event candidates
;;

let postcond state event { next; effects } =
  if not (precond state event)
  then next = state && effects = []
  else (
    let durable_before = is_durable state in
    let durable_after = is_durable next in
    durable_after = (durable_before || event = Confirmation_finished true)
    && List.mem Collect_retired effects = (event = Confirmation_finished true)
    &&
    match effects, event with
    | [ Rename_canonical ], Canonical_checked (Some _) -> phase next = Renaming
    | [ Rename_canonical ], _ -> false
    | [ Check_canonical ], Commit_requested None -> phase next = Checking_canonical
    | [ Confirm (_, `Replay) ], Commit_requested _ -> phase next = Confirming
    | ( [ Release_lease `Best_effort; Confirm (confirmed, `After_rename) ]
      , Rename_finished (Ok renamed) ) -> confirmed = renamed && phase next = Confirming
    | [ Release_lease `Checked ], Cancel_requested -> phase next = Releasing
    | [ Cancel_result result ], Release_finished completed ->
      result = completed && phase next = Idle
    | [ Cancel_result (Ok ()) ], Cancel_requested -> next = state
    | [ Commit_result (Error error) ], Rename_finished (Error failure) ->
      error = failure && phase next = Idle
    | [ Commit_result (Error Stale) ], (Canonical_checked _ | Commit_requested None) ->
      phase next = Idle
    | [ Collect_retired; Commit_result (Ok _) ], Confirmation_finished true
    | [ Warn_confirmation_pending; Commit_result (Ok _) ], Confirmation_finished false ->
      phase next = Idle
    | _ -> false)
;;
