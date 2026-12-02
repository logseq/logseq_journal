module Worker = Journal_worker_coordination.Worker_api
module Service = Logseq_db_worker_lui.Logseq_db_worker_lui_service
module Asset = Logseq_db_types.Asset_descriptor

type ticket =
  { id : int
  ; file : Worker.asset_file
  }

type presentation =
  | Hidden
  | Placeholder of string
  | Failed of string
  | Network_failed of string
  | File of string
  | External of string

type output_instruction =
  | Demand of
      { graph_generation : int
      ; consumer : string
      ; asset : Asset.t
      }
  | Release of
      { graph_generation : int
      ; consumer : string
      }
  | Acquire of ticket
  | Release_file of Worker.file_lease
  | Retry of
      { graph_generation : int
      ; asset : Logseq_db_types.Graph_types.Uuid.t
      }

type input_event =
  | Show of
      { graph_generation : int
      ; consumer : string
      ; asset : Asset.t
      }
  | Hide
  | Pin_preview of string
  | Unpin_preview of string
  | Availability of Worker.asset_notice
  | Acquired of ticket * Worker.file_lease option
  | Retry_requested
  | Demand_backpressured
  | Demand_accepted
  | Capacity_available

type selection =
  { graph_generation : int
  ; consumer : string
  ; asset : Asset.t
  }

type lease =
  { ticket : ticket
  ; lease : Worker.file_lease
  }

module Pins = Map.Make (String)

module Phase = struct
  type t =
    | Hidden
    | Waiting of string
    | Downloading
    | Acquiring of ticket
    | Held of lease
    | Failed of string
    | Network_failed of string
    | External of string
end

type t =
  { selection : selection option
  ; pins : lease Pins.t
  ; pressured : bool
  ; serial : int
  ; phase : Phase.t
  }

type config = unit
type init_error = |

let empty =
  { selection = None
  ; pins = Pins.empty
  ; pressured = false
  ; serial = 0
  ; phase = Hidden
  }
;;

let presentation t : presentation =
  match t.phase with
  | Hidden -> Hidden
  | Waiting message -> Placeholder message
  | Downloading -> Placeholder "Downloading"
  | Acquiring _ -> Placeholder "Loading"
  | Held { lease; _ } -> File (Worker.file_path lease)
  | Failed message -> Failed message
  | Network_failed message -> Network_failed message
  | External url -> External url
;;

let downloading t = t.phase = Phase.Downloading

let descriptor t = Option.map (fun selected -> selected.asset) t.selection

let renderer t =
  match t.phase with
  | Held item -> Some item
  | _ -> None
;;

let ticket_current t ticket =
  match t.phase with
  | Acquiring pending -> pending = ticket
  | _ -> false
;;

let release_lease (item : lease) = Release_file item.lease
let pinned t item = Pins.exists (fun _ held -> held = item) t.pins

let release_file t =
  match renderer t with
  | Some item when not (pinned t item) -> [ release_lease item ]
  | _ -> []
;;

let release_all_files t =
  Pins.fold (fun _ item held -> item :: held) t.pins (Option.to_list (renderer t))
  |> List.sort_uniq Stdlib.compare
  |> List.map release_lease
;;

let managed (a : Asset.t) =
  match a.source with
  | Managed _ -> true
  | External _ -> false
;;

let release t =
  match t.selection with
  | Some selected when managed selected.asset ->
    [ Release
        { graph_generation = selected.graph_generation; consumer = selected.consumer }
    ]
  | _ -> []
;;

let demand selected =
  Demand
    { graph_generation = selected.graph_generation
    ; consumer = selected.consumer
    ; asset = selected.asset
    }
;;

let external_http_url url =
  (* Uri.of_string intentionally parses only a prefix. Attachments must be
     complete HTTP(S) URLs before handing them to the native Link. *)
  let hex = function
    | '0' .. '9' | 'a' .. 'f' | 'A' .. 'F' -> true
    | _ -> false
  in
  let rec valid_characters index =
    if index = String.length url
    then true
    else (
      match url.[index] with
      | '%' ->
        index + 2 < String.length url
        && hex url.[index + 1]
        && hex url.[index + 2]
        && valid_characters (index + 3)
      | 'a' .. 'z'
      | 'A' .. 'Z'
      | '0' .. '9'
      | '-'
      | '.'
      | '_'
      | '~'
      | ':'
      | '/'
      | '?'
      | '#'
      | '['
      | ']'
      | '@'
      | '!'
      | '$'
      | '&'
      | '\''
      | '('
      | ')'
      | '*'
      | '+'
      | ','
      | ';'
      | '=' -> valid_characters (index + 1)
      | c when Char.code c >= 128 -> valid_characters (index + 1)
      | _ -> false)
  in
  if not (String.is_valid_utf_8 url && valid_characters 0)
  then false
  else (
    (* Parse Unicode URL components as UTF-8 percent escapes, while retaining
       the original string for the native host's Unicode/IDNA handling. *)
    let encoded = Buffer.create (String.length url) in
    String.iter
      (fun c ->
         if Char.code c >= 128
         then Buffer.add_string encoded (Printf.sprintf "%%%02X" (Char.code c))
         else Buffer.add_char encoded c)
      url;
    match
      Angstrom.parse_string
        ~consume:All
        Uri.Parser.uri_reference
        (Buffer.contents encoded)
    with
    | Error _ -> false
    | Ok uri ->
      let scheme = Option.map String.lowercase_ascii (Uri.scheme uri) in
      (scheme = Some "http" || scheme = Some "https")
      && (match Uri.host uri with
          | Some host ->
            host <> ""
            && not (String.exists (fun c -> Char.code c <= 32 || Char.code c = 127) host)
          | None -> false)
      && (let path = Uri.path uri in
          path = "" || String.starts_with ~prefix:"/" path)
      &&
        (match Uri.port uri with
        | None -> true
        | Some port -> port >= 0 && port <= 65535))
;;

let phase_for_selection asset : Phase.t =
  match asset.Asset.source with
  | External url ->
    if external_http_url url
    then External url
    else Waiting "External attachment is unavailable"
  | Managed None -> Waiting "Waiting for upload"
  | Managed (Some _) -> Waiting "Waiting for file"
;;

let phase_for_availability (availability : Service.Asset.availability) : Phase.t =
  match availability with
  | Queued -> Waiting "Waiting for file"
  | Downloading -> Downloading
  | Waiting_remote -> Waiting "Waiting for upload"
  | Waiting_network -> Waiting "Available when online"
  | Waiting_unlock -> Waiting "Unlock graph to view file"
  | Ready _ -> Waiting "Loading"
  | Failed { failure; _ } ->
    (match failure with
     | Network -> Network_failed "Unable to download file"
     | Not_found -> Failed "File is not available on the server"
     | Checksum_mismatch -> Failed "File verification failed"
     | Authentication -> Failed "Sign in to download file"
     | Locked -> Failed "Unlock graph to view file"
     | Storage_full -> Failed "Not enough cache space"
     | Invalid_content _ -> Failed "Unable to read file")
;;

let same_version (a : Asset.t) (b : Asset.t) =
  a.source = b.source && a.current_checksum = b.current_checksum
;;

module Machine = struct
  type nonrec t = t
  type nonrec input_event = input_event
  type nonrec output_instruction = output_instruction
  type nonrec config = config
  type nonrec init_error = init_error

  type transition =
    { next : t
    ; effects : output_instruction list
    }

  let initial () = Ok empty
  let transition ?(effects = []) next = { next; effects }

  let show_selection t selected =
    (match t.selection with
     | Some old
       when old.graph_generation = selected.graph_generation
            && old.consumer = selected.consumer
            && old.asset.uuid = selected.asset.uuid
            && same_version old.asset selected.asset ->
       transition { t with selection = Some selected }
     | _ ->
       let effects =
         release_file t
         @ release t
         @ (if managed selected.asset then [ demand selected ] else [])
       in
       transition ~effects
         { t with
           selection = Some selected
         ; pressured = false
         ; phase = phase_for_selection selected.asset
         })
  ;;

  let pin_preview t owner =
    match renderer t with
    | Some held when not (Pins.mem owner t.pins) ->
      transition { t with pins = Pins.add owner held t.pins }
    | _ -> transition t
  ;;

  let unpin_preview t owner =
    match Pins.find_opt owner t.pins with
    | None -> transition t
    | Some held ->
      let next = { t with pins = Pins.remove owner t.pins } in
      let effects =
        if renderer next = Some held || pinned next held then [] else [ release_lease held ]
      in
      transition ~effects next
  ;;

  let observe_availability t notice =
    match t.selection, Worker.asset_notice_data notice with
    | Some selected, Service.Asset_availability { consumer; asset; descriptor; availability }
      when selected.graph_generation = (Worker.asset_notice_scope notice).graph_generation
           && selected.consumer = consumer
           && selected.asset.uuid = asset
           && managed selected.asset
           && same_version selected.asset descriptor ->
      (match t.phase, availability, Worker.ready_asset_file notice with
       | Held _, _, _ -> transition t
       | Acquiring pending, Ready _, Some file when pending.file = file -> transition t
       | _, Ready _, Some file ->
         let ticket = { id = t.serial + 1; file } in
         transition ~effects:[ Acquire ticket ]
           { t with serial = ticket.id; phase = Acquiring ticket }
       | _, _, _ ->
         transition { t with pressured = false; phase = phase_for_availability availability })
    | _ -> transition t
  ;;

  let finish_acquisition t ticket result =
    if ticket_current t ticket
    then (
      match result with
      | Some lease -> transition { t with phase = Held { ticket; lease } }
      | None -> transition { t with phase = Failed "Unable to open file" })
    else transition ~effects:(List.map (fun lease -> Release_file lease) (Option.to_list result)) t
  ;;

  let retry t =
    match t.selection, t.phase with
    | Some selected, Network_failed _ ->
      transition
        ~effects:[ Retry { graph_generation = selected.graph_generation; asset = selected.asset.uuid } ]
        { t with phase = Waiting "Waiting for file" }
    | _ -> transition t
  ;;

  let demand_can_resume t =
    match t.phase with
    | Held _ | Failed _ | Network_failed _ -> false
    | _ -> true
  ;;

  let step t = function
    | Show { graph_generation; consumer; asset } ->
      show_selection t { graph_generation; consumer; asset }
    | Hide ->
      transition ~effects:(release_all_files t @ release t) { empty with serial = t.serial }
    | Pin_preview owner -> pin_preview t owner
    | Unpin_preview owner -> unpin_preview t owner
    | Availability notice -> observe_availability t notice
    | Acquired (ticket, result) -> finish_acquisition t ticket result
    | Retry_requested -> retry t
    | Demand_backpressured ->
      transition (if demand_can_resume t then { t with pressured = true } else t)
    | Demand_accepted -> transition { t with pressured = false }
    | Capacity_available ->
      (match t.selection with
       | Some selected when t.pressured && managed selected.asset && demand_can_resume t ->
         transition ~effects:[ demand selected ] { t with pressured = false }
       | _ -> transition t)
  ;;

  let show_input_event = function
    | Show _ -> "Show"
    | Hide -> "Hide"
    | Pin_preview _ -> "Pin_preview"
    | Unpin_preview _ -> "Unpin_preview"
    | Availability _ -> "Availability"
    | Acquired (ticket, result) ->
      Printf.sprintf "Acquired(ticket=%d, lease=%b)" ticket.id (Option.is_some result)
    | Retry_requested -> "Retry_requested"
    | Demand_backpressured -> "Demand_backpressured"
    | Demand_accepted -> "Demand_accepted"
    | Capacity_available -> "Capacity_available"
  ;;

  let show t =
    let phase =
      match t.phase with
      | Hidden -> "Hidden"
      | Waiting _ -> "Waiting"
      | Downloading -> "Downloading"
      | Acquiring _ -> "Acquiring"
      | Held _ -> "Held"
      | Failed _ -> "Failed"
      | Network_failed _ -> "Network_failed"
      | External _ -> "External"
    in
    Printf.sprintf "%s(serial=%d, pressured=%b, previews=%d)"
      phase t.serial t.pressured (Pins.cardinal t.pins)
  ;;
end

include
  (Machine : Stm_spec.S
    with type t := t
     and type input_event := input_event
     and type output_instruction := output_instruction
     and type config := config
     and type init_error := init_error
     and type transition = Machine.transition)

module Test :
  Stm_spec.TEST
    with type t = t
     and type input_event = input_event
     and type output_instruction = output_instruction
     and type config = config
     and type init_error = init_error
     and type transition = transition = struct
  include Machine

  let owned t =
    let previews = Pins.bindings t.pins |> List.map (fun (_, item) -> item.lease) in
    previews @ List.map (fun item -> item.lease) (Option.to_list (renderer t))
  ;;

  let offered = function
    | Acquired (_, Some lease) -> [ lease ]
    | _ -> []
  ;;

  let precond t = function
    | Acquired (ticket, result) ->
      ticket.id > 0
      && ticket.id <= t.serial
      && Option.fold ~none:true ~some:(fun lease -> not (List.mem lease (owned t))) result
    | _ -> true
  ;;

  let check_lease_accounting before event next file_releases =
    let distinct = List.sort_uniq Stdlib.compare in
    (* A lease may have multiple holders. On this turn it must remain owned or
       be released exactly once, including a late acquisition's incoming lease. *)
    distinct (owned before @ offered event)
    = List.sort Stdlib.compare (distinct (owned next) @ file_releases)
  ;;

  let check_preview_owners before event next =
    let expected =
      match event with
      | Hide -> Pins.empty
      | Unpin_preview owner -> Pins.remove owner before.pins
      | Pin_preview owner when not (Pins.mem owner before.pins) ->
        Option.fold ~none:before.pins
          ~some:(fun held -> Pins.add owner held before.pins) (renderer before)
      | _ -> before.pins
    in
    Pins.equal ( = ) next.pins expected
  ;;

  let managed_selection selection =
    match selection with
    | Some ({ asset = { source = Managed _; _ }; _ } as selected) -> Some selected
    | _ -> None
  ;;

  let check_show before selected next effects =
    let content_key (item : selection) =
      item.graph_generation, item.consumer, item.asset.uuid, item.asset.source,
      item.asset.current_checksum
    in
    if Option.map content_key before.selection = Some (content_key selected)
    then next.phase = before.phase && next.pressured = before.pressured && effects = []
    else (
      let expected_release =
        Option.to_list (managed_selection before.selection)
        |> List.map (fun old ->
          Release { graph_generation = old.graph_generation; consumer = old.consumer })
      in
      let expected_demand =
        Option.to_list (managed_selection (Some selected))
        |> List.map (fun item ->
          Demand { graph_generation = item.graph_generation; consumer = item.consumer; asset = item.asset })
      in
      let file_cleanup = List.filter (function Release_file _ -> true | _ -> false) effects in
      effects = file_cleanup @ expected_release @ expected_demand
      && not next.pressured
      && (match next.phase, selected.asset.source with
          | Waiting _, _ -> true
          | External actual, Asset.External expected -> actual = expected
          | _ -> false))
  ;;

  let check_availability before notice { next; effects } =
    let unchanged () = next = before && effects = [] in
    match managed_selection before.selection, Worker.asset_notice_data notice, presentation before with
    | Some selected, Service.Asset_availability fact, (Placeholder _ | Failed _ | Network_failed _)
      when fact.consumer = selected.consumer
           && fact.asset = selected.asset.uuid
           && fact.descriptor.source = selected.asset.source
           && fact.descriptor.current_checksum = selected.asset.current_checksum
           && (Worker.asset_notice_scope notice).graph_generation = selected.graph_generation ->
      (match fact.availability, Worker.ready_asset_file notice with
       | Service.Asset.Ready _, Some file ->
         (match before.phase with
          | Acquiring ticket when ticket.file = file -> unchanged ()
          | _ ->
            (match next.phase, effects with
             | Acquiring ticket, [ Acquire requested ] ->
               ticket = requested && ticket.file = file && next.pressured = before.pressured
             | _ -> false))
       | availability, _ ->
         effects = [] && not next.pressured
         && (match availability, next.phase with
             | Failed { failure = Network; _ }, Network_failed _ -> true
             | Failed { failure = Network; _ }, _ -> false
             | Failed _, Failed _ -> true
             | Downloading, Downloading -> true
             | (Queued | Waiting_remote | Waiting_network | Waiting_unlock | Ready _),
               Waiting _ -> true
             | _ -> false))
    | _ -> unchanged ()
  ;;

  let postcond before event ({ next; effects } as transition) =
    let selection =
      match event with
      | Show { graph_generation; consumer; asset } -> Some { graph_generation; consumer; asset }
      | Hide -> None
      | _ -> before.selection
    in
    let file_releases = List.filter_map (function Release_file lease -> Some lease | _ -> None) effects in
    let unchanged () = next = before && effects = [] in
    let can_resume =
      match presentation before with File _ | Failed _ | Network_failed _ -> false | _ -> true
    in
    let expected_serial =
      if List.exists (function Acquire _ -> true | _ -> false) effects
      then before.serial + 1
      else before.serial
    in
    next.selection = selection
    && next.serial = expected_serial
    && (match next.phase with Acquiring ticket -> ticket.id = next.serial | _ -> true)
    && check_lease_accounting before event next file_releases
    && check_preview_owners before event next
    &&
    (match event with
     | Show _ -> check_show before (Option.get selection) next effects
     | Hide ->
       let consumer_cleanup =
         Option.to_list (managed_selection before.selection)
         |> List.map (fun item ->
           Release { graph_generation = item.graph_generation; consumer = item.consumer })
       in
       next.phase = Hidden && not next.pressured
       && effects = List.map (fun lease -> Release_file lease) file_releases @ consumer_cleanup
     | Pin_preview _ -> next.phase = before.phase && next.pressured = before.pressured && effects = []
     | Unpin_preview _ ->
       next.phase = before.phase && next.pressured = before.pressured
       && effects = List.map (fun lease -> Release_file lease) file_releases
     | Availability notice -> check_availability before notice transition
     | Acquired (ticket, result) ->
       (match before.phase with
        | Acquiring pending when ticket = pending ->
          next.pressured = before.pressured && effects = []
          && (match result, next.phase with
              | None, Failed _ -> true
              | Some lease, Held held -> held.ticket = pending && held.lease = lease
              | _ -> false)
        | _ ->
          next = before && effects = List.map (fun lease -> Release_file lease) (Option.to_list result))
     | Retry_requested ->
       (match presentation before, managed_selection before.selection with
        | Network_failed _, Some item ->
          effects = [ Retry { graph_generation = item.graph_generation; asset = item.asset.uuid } ]
          && next.pressured = before.pressured
          && (match next.phase with Waiting _ -> true | _ -> false)
        | _ -> unchanged ())
     | Demand_backpressured ->
       next.phase = before.phase && effects = [] && next.pressured = (can_resume || before.pressured)
     | Demand_accepted -> next.phase = before.phase && effects = [] && not next.pressured
     | Capacity_available ->
       (match managed_selection before.selection with
        | Some item when can_resume && before.pressured ->
          next.phase = before.phase && not next.pressured
          && effects =
             [ Demand { graph_generation = item.graph_generation; consumer = item.consumer; asset = item.asset } ]
        | _ -> unchanged ()))
  ;;

  let synthetic_assets =
    let uuid =
      Logseq_db_types.Graph_types.Uuid.of_string "88000000-0000-4000-8000-000000000001"
      |> Result.get_ok
    in
    let managed checksum =
      let version = Asset.version ~checksum:(String.make 64 checksum) ~file_type:"png" |> Result.get_ok in
      Asset.Managed (Some version)
    in
    [ managed 'a'; managed 'b'; External "https://example.com/media.png" ]
    |> List.map (fun source ->
      Asset.create ~uuid ~source ~current_checksum:None ~size:None ~dimensions:None |> Result.get_ok)
  ;;

  let arb_input_event t =
    let show_other_assets graph_generation consumer =
      List.map (fun asset -> Show { graph_generation; consumer; asset }) synthetic_assets
    in
    let visibility =
      match t.selection with
      | None -> show_other_assets 1 "visible"
      | Some { graph_generation; consumer; asset } ->
        Hide
        :: Show { graph_generation; consumer; asset }
        :: show_other_assets graph_generation consumer
    in
    let previews =
      List.map (fun (owner, _) -> Unpin_preview owner) (Pins.bindings t.pins)
    in
    let actions =
      match t.phase with
      | Acquiring ticket -> [ Acquired (ticket, None); Demand_backpressured; Capacity_available ]
      | Held _ -> [ Pin_preview "preview-0"; Pin_preview "preview-1"; Retry_requested ]
      | Network_failed _ -> [ Retry_requested ]
      | (Waiting _ | Downloading) when Option.is_some (managed_selection t.selection) ->
        if t.pressured then [ Capacity_available; Demand_accepted ] else [ Demand_backpressured ]
      | _ -> []
    in
    QCheck.oneof_list ~print:show_input_event (visibility @ previews @ actions)
  ;;
end
