module Uuid = struct
  type t = string [@@deriving yojson]

  let is_hex = function
    | '0' .. '9' | 'a' .. 'f' | 'A' .. 'F' -> true
    | _ -> false
  ;;

  let of_string value =
    let rec valid_characters index =
      if index = String.length value
      then true
      else (
        let valid =
          if List.mem index [ 8; 13; 18; 23 ] then true else is_hex value.[index]
        in
        valid && valid_characters (index + 1))
    in
    let valid =
      String.length value = 36
      && List.for_all (fun index -> Char.equal value.[index] '-') [ 8; 13; 18; 23 ]
      && valid_characters 0
    in
    if valid then Ok (String.lowercase_ascii value) else Error "invalid UUID"
  ;;

  let to_string value = value
  let equal = String.equal
  let compare = String.compare
  let of_yojson json = Result.bind (of_yojson json) of_string
end

module Retirement_id = struct
  type t = Retirement_id of Uuid.t
  let of_string value = Result.map (fun uuid -> Retirement_id uuid) (Uuid.of_string value)
  let to_string (Retirement_id uuid) = Uuid.to_string uuid
end

module Cursor = struct
  type t = string [@@deriving yojson]

  let of_string value =
    if String.length value = 0 || String.length value > 16_384
    then Error "invalid cursor"
    else Ok value
  ;;

  let to_string value = value
  let of_yojson json = Result.bind (of_yojson json) of_string
end

type block_uuid = Uuid.t [@@deriving yojson]
type page_uuid = Uuid.t [@@deriving yojson]

let prepend_page_reference page title =
  "[[" ^ Uuid.to_string page ^ "]] " ^ title
;;

let rec drop_retired_append_bot_tags : Yojson.Safe.t -> Yojson.Safe.t = function
  | `Assoc fields ->
    let fields =
      match List.assoc_opt "bot_tag" fields with
      | Some (`String value)
        when not (List.mem_assoc "bot_page" fields)
          && Uuid.of_string value = Ok value ->
        List.remove_assoc "bot_tag" fields
      | _ -> fields
    in
    `Assoc
      (List.map (function
         | "children", `List children ->
           "children", `List (List.map drop_retired_append_bot_tags children)
         | field -> field) fields)
  | json -> json
;;

type class_uuid = Uuid.t [@@deriving yojson]
type property_uuid = Uuid.t [@@deriving yojson]
type qualified_ident = string [@@deriving yojson]

type schema_version =
  { major : int
  ; minor : int
  }
[@@deriving yojson]

type admission_fact =
  | Compatible_schema of
      { minimum : schema_version
      ; actual : schema_version
      }
  | Local_graph of Uuid.t
  | Remote_flag_absent
  | Remote_flag_false
  | Remote_flag_true
  | No_rtc_identity
  | Synced_graph_identity of Uuid.t
  | Lossless_codec
  | Ownership_verified
[@@deriving yojson]

type page_kind =
  | Ordinary_page
  | Journal_page of { journal_day : int }
  | Class_page
  | Property_page
  | Hidden_page
  | Built_in_page
[@@deriving yojson]

type page_kind_filter =
  | Any_page
  | Only_ordinary_pages
  | Only_journals
  | Only_classes
  | Only_properties

type page_selector =
  | Page_by_uuid of page_uuid
  | Page_by_name of
      { name : string
      ; kind : page_kind_filter
      }

type property_selector =
  | Property_by_ident of qualified_ident
  | Property_by_uuid of property_uuid

type property_type =
  | Default
  | Number
  | Date
  | Datetime
  | Checkbox
  | Url
  | Node
  | Asset
  | Keyword
  | Map
  | Collection
  | Any
  | Entity
  | Class
  | Page
  | Property
  | String
  | Json
  | Raw_number
[@@deriving yojson]

type property_cardinality =
  | One
  | Many
[@@deriving yojson]

type internal_value =
  | Internal_null
  | Internal_bool of bool
  | Internal_number of string
  | Internal_string of string
  | Internal_keyword of string
  | Internal_uuid of Uuid.t
  | Internal_list of internal_value list
  | Internal_map of (internal_value * internal_value) list
[@@deriving yojson]

type property_value =
  | Default_value of string
  | Number_value of string
  | Date_value of { journal_day : int }
  | Datetime_value of { unix_ms : int64 }
  | Checkbox_value of bool
  | Url_value of string
  | Node_value of block_uuid
  | Asset_value of block_uuid
  | Keyword_value of string
  | Map_value of (internal_value * internal_value) list
  | Collection_value of internal_value list
  | Any_value of internal_value
  | Entity_value of Uuid.t
  | Class_value of class_uuid
  | Page_value of page_uuid
  | Property_value of qualified_ident
  | String_value of string
  | Json_value of string
  | Raw_number_value of string
[@@deriving yojson]

type property_schema =
  { property_type : property_type
  ; cardinality : property_cardinality
  ; hidden : bool
  ; public : bool
  }
[@@deriving yojson]

type property_summary =
  { ident : qualified_ident
  ; uuid : property_uuid
  ; title : string
  ; schema : property_schema
  ; values : property_value list
  ; values_truncated : bool
  }
[@@deriving yojson]

type reaction_summary = { emoji_id : string; count : int } [@@deriving yojson]

type block =
  { uuid : block_uuid
  ; title : string
  ; parent : Uuid.t
  ; page : page_uuid
  ; order : string
  ; created_at_ms : int64
  ; updated_at_ms : int64
  ; refs : Uuid.t list
  ; tags : class_uuid list
  ; properties : property_summary list
  ; reactions : reaction_summary list [@default []]
  ; bot_authored : bool [@default false]
  }
[@@deriving yojson]

type page =
  { uuid : page_uuid
  ; name : string
  ; title : string
  ; kind : page_kind
  ; created_at_ms : int64
  ; updated_at_ms : int64
  ; tags : class_uuid list
  ; properties : property_summary list
  ; recycled : bool
  }
[@@deriving yojson]

type page_summary =
  { uuid : page_uuid
  ; name : string
  ; title : string
  ; kind : page_kind
  ; recycled : bool
  }

type tag_summary =
  { uuid : class_uuid
  ; title : string
  ; ident : qualified_ident option
  }
[@@deriving yojson]

type bot_page =
  { uuid : page_uuid
  ; title : string
  }
[@@deriving yojson]

type property_definition =
  { uuid : property_uuid
  ; ident : qualified_ident
  ; title : string
  ; schema : property_schema
  ; closed_values : block_uuid list
  }

type task_status_definition =
  { uuid : Uuid.t
  ; title : string
  ; ident : qualified_ident option
  ; order : string
  ; checkbox_state : bool option
  }
[@@deriving yojson]

type task_state = Uuid.t

type task =
  { block : block
  ; state : task_state
  ; scheduled_day : int option
  ; deadline_day : int option
  }

type reference_kind =
  | Block_reference
  | Page_reference
  | Tag_reference
  | Property_reference
  | Scheduled_reference
  | Deadline_reference
  | Alias_reference

type reference =
  { source : Uuid.t
  ; target : Uuid.t
  ; kind : reference_kind
  }

type 'a page_result =
  { items : 'a list
  ; continuation : Cursor.t option
  }

type block_tree_item =
  { block : block
  ; depth : int
  }

type sibling_result =
  { siblings : block page_result
  ; current_index : int
  }

type property_scope =
  | All_properties
  | User_properties
  | Properties_for_block of block_uuid
  | Properties_for_class of class_uuid

type task_filter =
  { states : task_state list
  ; page : page_uuid option
  ; scheduled_from : int option
  ; scheduled_through : int option
  ; deadline_from : int option
  ; deadline_through : int option
  }

type reference_direction =
  | Referring_to
  | Referred_from

let uuid_list_to_strings = List.map Uuid.to_string
let block_uuid_of_yojson json = Json_codec.decode block_uuid_of_yojson json
let page_uuid_of_yojson json = Json_codec.decode page_uuid_of_yojson json
let schema_version_of_yojson json = Json_codec.decode schema_version_of_yojson json
let admission_fact_of_yojson json = Json_codec.decode admission_fact_of_yojson json
let page_kind_of_yojson json = Json_codec.decode page_kind_of_yojson json
let block_of_yojson json = Json_codec.decode block_of_yojson json
let page_of_yojson json = Json_codec.decode page_of_yojson json
