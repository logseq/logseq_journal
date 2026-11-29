(** {1 TLDR}

    Own the selection and file leases for one media controller. Start with
    [initial ()] and pass visibility, preview and worker events to [step].
    The machine returns the next state and requests for the caller to execute
    in order. It performs no I/O and persists no state. *)

module Worker = Journal_worker_coordination.Worker_api
module Asset = Logseq_db_types.Asset_descriptor

type ticket = private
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

type t
type config = unit
type init_error = |

include Stm_spec.S
  with type t := t
   and type input_event := input_event
   and type output_instruction := output_instruction
   and type config := config
   and type init_error := init_error

(** {1 Minimal usage example}

    Initialize a controller, apply its first [Show] event and install the
    returned state before interpreting the instructions. The caller supplies
    [graph_generation], [consumer], [asset] and [interpret].
    {[
      let state =
        match initial () with
        | Ok initial_state -> ref initial_state
        | Error _ -> .
      in
      let transition = step !state (Show { graph_generation; consumer; asset }) in
      state := transition.next;
      List.iter interpret transition.effects
    ]}
    Queue worker replies as events for a later serialized turn. *)

(** {1 Lifecycle and recovery}

    A managed selection requests a demand. A matching Ready notice requests
    a file acquisition with a ticket for this controller and content version.
    Selection changes and [Hide] invalidate the ticket. A late successful
    acquisition releases the returned lease. The runner delivers each
    acquisition result once and may skip an unstarted acquisition when
    [ticket_current] returns false.

    Preview owners keep the lease they originally pinned across selection
    changes. Unpinning the final owner releases a file the renderer no longer
    holds. [Hide] releases all held files and then releases any managed demand.
    An explicit retry applies only to a network failure. *)

(** {1 Observation and helpers} *)

val presentation : t -> presentation
val descriptor : t -> Asset.t option
val ticket_current : t -> ticket -> bool

(** The pure test contract shares the controller's state, events and effects.
    Its generator chooses visibility, demand, preview and failed acquisition
    inputs for the current state. Checked notices and successful worker leases
    can be supplied by the caller through the worker capability boundary. *)
module Test :
  Stm_spec.TEST
    with type t = t
     and type input_event = input_event
     and type output_instruction = output_instruction
     and type config = config
     and type init_error = init_error
     and type transition = transition
