module C = Logseq_sync_pure_reducer.Core

let finish_preparation (prepare : C.transition) =
  let wrapped = List.find_map (function
    | C.Run (C.Request (ticket, C.Fetch_e2ee_graph_key _)) -> Some (C.step prepare.next
        (C.Runner_completed (C.Completion (ticket, Ok "synthetic-wrapped"))))
    | _ -> None) prepare.effects |> Option.get in
  List.find_map (function
    | C.Run (C.Request (ticket, C.Fetch_e2ee_user_keys _)) -> Some (C.step wrapped.next
        (C.Runner_completed (C.Completion (ticket, Ok "synthetic-package"))))
    | _ -> None) wrapped.effects |> Option.get
;;

(* Build opaque unlock evidence through the production reducer, including its
   actual key-package and attachment owners. No boolean-to-receipt fixture. *)
let synthetic_unlock_prompt graph_id =
  let limits = C.limits ~maximum_response_bytes:Logseq_db_types.Limits.maximum_response_bytes
    ~maximum_artifact_bytes:1048576 ~submission_batch_size:32 |> Result.get_ok in
  let initial = C.config ~managed_sync_origin:(Uri.of_string "https://example.invalid") ~limits
    |> Result.get_ok |> C.initial |> Result.get_ok in
  let permitted = C.step initial (C.Sign_in_requested
    { account_generation = 0; presentation_generation = 0 }) in
  let auth = C.step permitted.next (C.Account_authenticated { user_id = Some "synthetic-user" }) in
  let graph : C.graph = { graph_id; name = "Private Journal"; encrypted = true
    ; schema = { major = 65; minor = 33; exact = true } } in
  let catalog = List.find_map (function
    | C.Run (C.Request (ticket, C.Fetch_catalog _)) -> Some (C.step auth.next
        (C.Runner_completed (C.Completion (ticket, Ok [graph]))))
    | _ -> None) auth.effects |> Option.get in
  let selected = C.step catalog.next (C.Graph_selected graph_id) in
  let mirror = List.find_map (function C.Delegate (C.Inspect_mirror request) -> Some request
    | _ -> None) selected.effects |> Option.get in
  let local = C.step selected.next (C.Mirror_inspected (C.Mirror_available mirror)) in
  let prepare = List.find_map (function
    | C.Run (C.Request (ticket, C.Load_and_unlock_graph_key _)) -> Some (C.step local.next
        (C.Runner_completed (C.Completion (ticket, Error (C.Effect_failed "synthetic missing key")))))
    | _ -> None) local.effects |> Option.get in
  finish_preparation prepare
;;

let replace_prompt_after_graph_key_failure (private_key : C.transition) =
  let failed = List.find_map (function
    | C.Run (C.Request (ticket, C.Fetch_and_unlock_graph_key _)) ->
      Some (C.step private_key.next
        (C.Runner_completed (C.Completion (ticket, Error (C.Effect_failed "synthetic graph key error")))))
    | _ -> None) private_key.effects |> Option.get in
  let snapshot = (C.state failed.next).snapshot in
  let startup : C.startup_scope =
    { account_generation = snapshot.startup.account_generation
    ; presentation_generation = snapshot.startup.presentation_generation
    } in
  let scope : C.timeline_scope =
    { startup
    ; graph_id = Option.get snapshot.selected_graph
    ; graph_generation = snapshot.startup.graph_generation
    } in
  let replacement = C.step failed.next (C.Online_recovery_requested scope)
    |> finish_preparation in
  C.unlock_challenge (C.state replacement.next).snapshot.unlock |> Option.get
;;
