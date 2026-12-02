type direction = Upload | Download

type t =
  { asset : Graph_types.Uuid.t
  ; version : Asset_descriptor.version
  ; direction : direction
  ; transferred_bytes : int
  ; total_bytes : int option
  }

let fraction t =
  match t.total_bytes with
  | Some total when total > 0 ->
    Some (Float.of_int (min total (max 0 t.transferred_bytes)) /. Float.of_int total)
  | _ -> None
;;
