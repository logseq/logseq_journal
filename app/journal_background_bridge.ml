module Background = Logseq_db_worker_lui.Journal_background
module Cognito = Logseq_db_worker_lui.Journal_cognito_session
module Service = Logseq_db_worker_lui.Logseq_db_worker_lui_service

external wakeup : unit -> unit = "journal_ml_background_wakeup"

let controller = ref None

let start payload =
  let _, payload = Journal_asset_settings.unwrap_startup payload in
  let _, payload = Timeline_filter_preferences.unwrap_startup payload in
  let _, payload = Journal_platform.Share_inbox.unwrap_startup payload in
  match Journal_startup.decode (Bytes.of_string payload) with
  | Error _ -> -1
  | Ok config ->
    match !controller with
    | Some (previous, _) -> if previous = config then 1 else -2
    | None ->
      match Background.start ~service:Service.service ~config ~cognito:Cognito.production
          ~load_binding:Cognito.load_background_binding ~wakeup () with
      | Ok background -> controller := Some (config, background); 1
      | Error "worker.session.incompatibleConfiguration" -> -2
      | Error _ -> -3
;;

let deliver task_id =
  Option.exists (fun (_, t) -> Background.deliver t ~task_id) !controller
;;

let wake_delay = function
  | Background.No_wake -> -1
  | After_seconds seconds -> seconds
;;

let expire task_id =
  match Option.bind !controller (fun (_, t) -> Background.expire t ~task_id) with
  | Some wake -> wake_delay wake
  | None -> -2
;;

let recommended_wake_delay () =
  Option.fold ~none:(-1) ~some:(fun (_, t) -> wake_delay (Background.recommended_next_wake t))
    !controller
;;

(* Keep the fixed protocol in journal_background_bridge.h in sync. *)
let reason_code : Background.reason -> int = function
  | Completed -> 1
  | Foreground_active -> 2
  | Authentication_required -> 3
  | Unlock_required -> 4
  | Storage_unavailable -> 5
  | Ineligible -> 6
  | System_expired -> 7
  | Deadline_elapsed -> 8
  | Revoked -> 9
  | Busy -> 10
  | Worker_unavailable -> 11
  | Local_restore_failed -> 12
;;

let pump () =
  Option.bind !controller (fun (_, t) ->
    Background.pump t;
    Option.map (fun (outcome : Background.outcome) ->
      outcome.task_id, outcome.success, reason_code outcome.reason, wake_delay outcome.next_wake)
      (Background.take_outcome t))
;;

let register () =
  Callback.register "journal_ocaml_background_start" start;
  Callback.register "journal_ocaml_background_deliver" deliver;
  Callback.register "journal_ocaml_background_expire" expire;
  Callback.register "journal_ocaml_background_wake_delay" recommended_wake_delay;
  Callback.register "journal_ocaml_background_pump" pump
;;
