(** {1 TLDR}

    Coordinate bounded attachment scans, download demand and offline progress.
    Instantiate {!Make} with the read owner's opaque cursor type. The pure
    machine starts with [initial ()] and returns the next state and ordered
    instructions from [step]. The caller owns I/O and sends read results and
    demand notices back as events. Install the next state before executing
    the instructions. *)

(** {1 Minimal usage example}

    The caller supplies [Read_cursor] with its cursor type, [interpret] to
    execute instructions, and [settings] for the active graph:
    {[
      module Machine = Make (Read_cursor)

      let state =
        match Machine.initial () with
        | Ok initial -> ref initial
        | Error _ -> .

      let dispatch event =
        let transition = Machine.step !state event in
        state := transition.next;
        List.iter interpret transition.effects

      let () = dispatch (Refresh { graph_generation = 1; today = 20260301; settings })
    ]}
    Queue completions from [interpret] for subsequent serialized turns. *)

(** {1 Construction and validation} *)

module Asset = Logseq_db_types.Asset_descriptor
module Graph = Logseq_db_types.Graph_types
module Transfer = Logseq_db_worker_lui.Logseq_db_worker_lui_service.Asset
module Worker = Journal_worker_coordination.Worker_api

type reason =
  | Recent
  | Favorites

type settings

val settings : recent_days:int -> (settings, string) result
val default_settings : settings
val recent_interval : settings -> today:int -> (int * int) option

(** {1 Capability details} *)

(** Opaque equality-comparable cursor payloads stay with their data owner.
    Scanning never decodes a cursor or turns pagination into completeness. *)
type 'cursor query =
  | Recent_roots of
      { from_day : int
      ; through_day : int
      ; cursor : 'cursor option
      }
  | Favorite_roots of 'cursor option
  | Assets of
      { roots : Graph.Uuid.t list
      ; cursor : 'cursor option
      }

(** A [Read] owns its ticket while the scan awaits that exact response.
    Tickets are local to the running policy and fenced by replacement and
    shutdown. *)
type 'cursor ticket = private
  { id : int
  ; graph_generation : int
  ; revision : int
  ; reason : reason
  ; query : 'cursor query
  }

type 'cursor instruction =
  | Read of 'cursor ticket
  | Demand of
      { consumer : string
      ; priority : Worker.asset_priority
      ; assets : Asset.t list
      }
  | Release of string

type 'cursor event =
  | Refresh of
      { graph_generation : int
      ; today : int
      ; settings : settings
      } (** Repeating an identical configuration preserves current work. *)
  | Resync
  | Roots_changed of Graph.Uuid.t list
  | Index_changed of reason
  | Dependencies_unavailable
  | Roots_loaded of 'cursor ticket * Graph.Uuid.t list * 'cursor option
  | Assets_loaded of 'cursor ticket * Asset.t list * 'cursor option
  | Read_failed of 'cursor ticket
  | Demand_accepted of string
  | Backpressure of string
  | Capacity_available
  | Availability of
      { consumer : string
      ; asset : Graph.Uuid.t
      ; availability : Transfer.availability
      }
  | Visible of
      { consumer : string
      ; assets : Asset.t list
      }
  | Hidden of string
  | Shutdown

type 'cursor t

(** Pending causal read work, including pagination whose I/O is deferred until
    this exact demand is accepted. A final demand with no future read is absent. *)
type 'cursor read_dependency = private
  { ticket : 'cursor ticket
  ; after_demand : string option
  }

(** The cursor type is selected by the caller and supports structural
    equality. The policy never decodes a cursor. *)
module Make (Cursor : sig type t end) : sig
  type nonrec t = Cursor.t t
  type input_event = Cursor.t event
  type output_instruction = Cursor.t instruction
  type config = unit
  type init_error = |

  include Stm_spec.S
    with type t := t
     and type input_event := input_event
     and type output_instruction := output_instruction
     and type config := config
     and type init_error := init_error

  (** Generate external events for the current read, demand and graph scope.
      Postconditions check ticket identity, effect order and ownership. *)
  module Test : Stm_spec.TEST
    with type t = t
     and type input_event = input_event
     and type output_instruction = output_instruction
     and type transition = transition
     and type config = config
     and type init_error = init_error

  (** {2 Lifecycle and recovery}

      A read completion for a retired ticket leaves the state unchanged.
      Shut down to retire pending reads and release demands. A later refresh
      starts a new scan while preserving ticket fencing. *)

  (** Deferred read dependencies retired by this transition. *)
  val completed_deferred_reads : t -> transition -> Cursor.t read_dependency list

  (** Read dependencies to associate with this event. Pass its pre-state and
      the result of [step] for that same event. *)
  val planned_reads : t -> input_event -> transition -> Cursor.t read_dependency list
end

(** {1 Observation and helpers} *)

type progress =
  | Inactive
  | Enumerating
  | Paused
  | Complete
  | Failed

val progress : 'cursor t -> reason -> progress
val page_size : int
val roots : 'cursor t -> reason -> Graph.Uuid.t Seq.t
val read_dependencies : 'cursor t -> 'cursor read_dependency list

type offline =
  { enumeration : progress
  ; total : int
  ; ready : int
  ; failed : int
  }

val offline : 'cursor t -> reason -> offline
