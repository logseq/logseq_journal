module Ui = Journal_view

type event =
  | Days of Journal_asset_policy.settings
  | Dismissed

let decode payload =
  if payload = "dismissed"
  then Some Dismissed
  else if String.starts_with ~prefix:"days:" payload
  then (
    let value = String.sub payload 5 (String.length payload - 5) in
    Option.bind (int_of_string_opt value) (fun recent_days ->
      match Journal_asset_policy.settings ~recent_days with
      | Ok settings -> Some (Days settings)
      | Error _ -> None))
  else None
;;

let unwrap_startup payload =
  if String.length payload >= 6 && String.starts_with ~prefix:"JAS1" payload
  then (
    let recent_days = String.get_uint16_le payload 4 in
    ( Result.to_option (Journal_asset_policy.settings ~recent_days)
    , String.sub payload 6 (String.length payload - 6) ))
  else None, payload
;;

module Json = struct
  type props = { presented : bool } [@@deriving yojson]
end

let extension =
  Ui.Native_widget.Extension.create
    ~kind_id:(Journal_ids.Native_widget.Kind_id.of_int 2106)
    ~encode_props:(fun props -> Json.props_to_yojson props |> Yojson.Safe.to_string |> Bytes.of_string)
    ~decode_event:(fun ~event_id:_ bytes -> Ok (Bytes.to_string bytes))
    ()
;;

let view ~presented ~on_event child =
  Ui.Native_widget.widget
    extension
    ~key:(Ui.Key.string "asset-settings")
    ~props:Json.{ presented }
    ~on_event
    ~children:[ child ]
    ()
;;
