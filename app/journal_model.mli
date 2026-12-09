(**
    Represent a graph block for Journal presentation. The model holds local
    projections of the content, metadata and typed graph properties. *)

type task_state =
  | No_status
  | Status of string
  | Default_status
  | Invalid_status of string

type status_category =
  | Todo_category
  | Doing_category
  | Done_category
  | Later_category

val status_category : task_state -> status_category option
val status_name : ?lookup:(string -> string option) -> task_state -> string

type t

val create
  :  id:string
  -> page_id:string
  -> journal_day:int
  -> parent_id:string option
  -> sibling_order:string
  -> source:string
  -> task_state:task_state
  -> child_count:int
  -> creation_time:Journal_time.t
  -> revision:string
  -> last_mutation_id:string
  -> (t, string) result

val create_on_page
  :  id:string
  -> page_id:string
  -> journal_day:int option
  -> parent_id:string option
  -> sibling_order:string
  -> source:string
  -> task_state:task_state
  -> child_count:int
  -> creation_time:Journal_time.t
  -> revision:string
  -> last_mutation_id:string
  -> (t, string) result

val id : t -> string
val page_id : t -> string
val parent_id : t -> string option
val sibling_order : t -> string
val source : t -> string
val is_image_file_type : string -> bool
val asset_file_type : t -> string option
val with_asset_file_type : t -> asset_file_type:string option -> t
val has_tags : t -> bool
val has_attachments : t -> bool
val with_content_metadata : t -> tags_present:bool -> attachments_present:bool -> t
val task_state : t -> task_state
val child_count : t -> int
val creation_time : t -> Journal_time.t
val journal_day_opt : t -> int option
val journal_day : t -> int
val revision : t -> string
val last_mutation_id : t -> string
val with_child_count : t -> child_count:int -> (t, string) result
val tag_titles : t -> string list

(** Match a resolved graph tag title, ignoring ASCII case and surrounding whitespace. *)
val has_tag : t -> name:string -> bool

val with_tag_titles : t -> tag_titles:string list -> t

(** Format a graph UUID as an inline Logseq reference. *)
val reference : Logseq_db_types.Graph_types.Uuid.t -> string

val maximum_reference_depth : int
val reference_ids : string -> string list
val render_references : lookup:(string -> string option) -> string -> string

(** Visit UUIDs recognized as Markdown references by the copy formatter. *)
val fold_copy_reference_ids : string -> init:'a -> f:('a -> string -> 'a) -> 'a

(** Preserve literal source formatting. Report expansion exhaustion so the
    caller can fail the copy without writing partially resolved text. *)
val render_copy_references
  :  lookup:(string -> string option)
  -> maximum_bytes:int
  -> string
  -> (string, unit) result

(** Typed graph properties retained by the projection, including hidden ownership metadata. *)
val properties : t -> Logseq_db_types.Graph_types.property_summary list
(** Return the creator UUID when the ownership property contains one entity. *)
val creator_id
  :  Logseq_db_types.Graph_types.property_summary list
  -> Logseq_db_types.Graph_types.Uuid.t option

(** Property presentation projected with the active local-time context; semantic values remain in [properties]. *)
val display_properties : t -> Logseq_db_types.Graph_types.property_summary list
val with_properties : ?localtime:(float -> Unix.tm) -> t -> properties:Logseq_db_types.Graph_types.property_summary list -> t
val reactions : t -> Logseq_db_types.Graph_types.reaction_summary list
val bot_authored : t -> bool
val with_reactions_and_author
  :  t
  -> reactions:Logseq_db_types.Graph_types.reaction_summary list
  -> bot_authored:bool
  -> t

(** Visible named property values. UUID values use the existing bounded reference syntax. *)
val property_sources : ?localtime:(float -> Unix.tm) -> Logseq_db_types.Graph_types.property_summary list -> (string * string) list


(** mldoc owns syntax; native views consume these shared presentation runs. *)
module Title : sig
  type run =
    { text : string
    ; styles : string list
    ; url : string option
    ; reference : string option
    }

  type t = run list
  (** Bracketed retains the delimiters of inline references. Linked also
      carries the resolved outer UUID for detail navigation. *)
  type reference_style = Expanded | Bracketed | Linked

  val render : ?reference_style:reference_style -> ?lookup:(string -> string option) -> string -> t

  val plain : t -> string
  val to_yojson : t -> Yojson.Safe.t
end
