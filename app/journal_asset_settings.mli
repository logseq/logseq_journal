module Ui = Journal_view

type event =
  | Days of Journal_asset_policy.settings
  | Dismissed

val decode : string -> event option
val unwrap_startup : string -> Journal_asset_policy.settings option * string

val view
  :  presented:bool
  -> on_event:(string -> unit)
  -> Ui.View.t
  -> Ui.View.t
