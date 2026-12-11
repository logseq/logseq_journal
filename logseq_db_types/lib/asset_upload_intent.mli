(** Track durable upload checkpoints for explicit asset imports.

    {!initial} validates the upload configuration and creates a [Prepared]
    checkpoint at revision zero. Use {!step} with an advance or restore request
    to compute the next checkpoint. A successful step emits no instructions.
    A rejected step preserves the previous checkpoint and emits one rejection.
    The upload owner controls staging and upload I/O and persists the candidate
    checkpoint before installing it.
    The staged-file identifier refers to a staging basename. *)

type phase =
  | Prepared
  | Local_committed
  | Uploading
  | Remote_stored
  | Metadata_pending
  | Complete
  | Cancelled

type t = private
  { operation_id : Graph_types.Uuid.t
  ; origin : string
  ; account : string
  ; graph : Graph_types.Uuid.t
  ; asset : Graph_types.Uuid.t
  ; version : Asset_descriptor.version
  ; title : string
  ; size : int64
  ; staged_file : string
  ; replace_reference : Graph_types.Uuid.t option
  ; target : Graph_types.Uuid.t
  ; local_mutation : Graph_types.Uuid.t
  ; metadata_mutation : Graph_types.Uuid.t
  ; phase : phase
  ; revision : int
  }

type input_event =
  | Advance of phase
  | Restore of { phase : phase; revision : int }

type rejection = Invalid_phase_transition | Invalid_checkpoint
type output_instruction = Rejected of rejection

(** An upload identity and staged-file description. Initialization requires a
    nonempty origin and account, a valid nonblank UTF-8 title of at most 1024 bytes
    with no NUL, a size from 0 through 200 MiB, and a staging basename other than
    [.] or [..]. The mutation identifiers must differ, and any replacement
    reference must differ from the asset identifier. *)
module Config : sig
  type t =
    { operation_id : Graph_types.Uuid.t
    ; origin : string
    ; account : string
    ; graph : Graph_types.Uuid.t
    ; asset : Graph_types.Uuid.t
    ; version : Asset_descriptor.version
    ; title : string
    ; size : int64
    ; staged_file : string
    ; replace_reference : Graph_types.Uuid.t option
    ; target : Graph_types.Uuid.t
    ; local_mutation : Graph_types.Uuid.t
    ; metadata_mutation : Graph_types.Uuid.t
    }
end

include
  Stm_spec.S
    with type t := t
     and type input_event := input_event
     and type output_instruction := output_instruction
     and type config = Config.t
     and type init_error = string

(** Labeled constructor equivalent to {!initial}. *)
val prepare
  :  operation_id:Graph_types.Uuid.t
  -> origin:string
  -> account:string
  -> graph:Graph_types.Uuid.t
  -> asset:Graph_types.Uuid.t
  -> version:Asset_descriptor.version
  -> title:string
  -> size:int64
  -> staged_file:string
  -> replace_reference:Graph_types.Uuid.t option
  -> target:Graph_types.Uuid.t
  -> local_mutation:Graph_types.Uuid.t
  -> metadata_mutation:Graph_types.Uuid.t
  -> (t, string) result

(** Advance one phase and increment the revision. An incomplete checkpoint may
    also advance to [Cancelled]. [Complete] and [Cancelled] are terminal. *)
val advance : t -> phase -> (t, string) result

(** Restore the phase and revision on a [Prepared] checkpoint at revision zero.
    The persisted revision must be at least the number of steps to the phase
    along the normal upload path, or at least one for [Cancelled]. Recovery
    accepts revisions through six plus the maximum number of advances from
    [Prepared] to the restored phase. This allows older checkpoints to finish
    uploading while preserving their revision sequence. *)
val restore : t -> phase:phase -> revision:int -> (t, string) result

(** Canonical durable checkpoint bytes. Encoding omits runtime generations.
    Decoding validates a checkpoint and leaves runtime scope and staging
    authority with the upload owner. *)
module Pure_codec : sig
  val encode : t -> string
  val decode : string -> (t, string) result
end

(** Share the production machine with pure tests. Generated requests include
    legal advances, recovery inputs, and requests that should be rejected. *)
module Test :
  Stm_spec.TEST
    with type t = t
     and type input_event = input_event
     and type output_instruction = output_instruction
     and type transition = transition
     and type config = config
     and type init_error = init_error
