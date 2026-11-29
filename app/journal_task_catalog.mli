(** {1 TLDR}

    The Task Catalog reducer owns one graph's status definitions, default,
    paginated scan and point-read fences. It consumes graph events and Worker
    read results and emits ordered read and publication instructions without
    performing I/O or persisting state. *)

module Graph = Logseq_db_types.Graph_types
module Worker = Journal_worker_coordination.Worker_api

type page_read = { epoch : int64; index : int }
type definition_read = { epoch : int64; ids : Graph.Uuid.t list }
type read = Catalog_page of page_read | Definitions of definition_read

type page_result =
  { property_uuid : Graph.Uuid.t option
  ; default_status : Graph.Uuid.t option
  ; items : Graph.task_status_definition list
  ; next : Graph.task_status_definition Worker.continuation option
  }

type snapshot =
  { items : Graph.task_status_definition Rrbvec.t
  ; default_status : Graph.Uuid.t option
  ; complete : bool
  }

type failure =
  { read : read
  ; request_id : Graph.Uuid.t
  ; error : Logseq_db_worker.Error.t
  ; message : string
  }

type input_event =
  | Reset
  | Resync
  | Graph_ready of int64
  | Reload of int64
  | Changes of { first_epoch : int64; ids : Graph.Uuid.t list }
  | Page_received of page_read * page_result
  | Definitions_received of
      { epoch : int64
      ; slots : (Graph.Uuid.t * Graph.task_status_definition option) list
      ; next_epoch : int64
      }
  | Failed of failure
  | Abandoned of read

type output_instruction =
  | Read_page of page_read * Graph.task_status_definition Worker.continuation option
  | Read_definitions of definition_read list
  | Publish of snapshot
  | Publish_failure of snapshot * failure

type config
type init_error = Invalid_limits

include Stm_spec.S
  with type config := config
   and type init_error := init_error
   and type input_event := input_event
   and type output_instruction := output_instruction

(** {1 Minimal usage example}

    The host supplies [next_epoch] as the current position of its request
    sequence and [interpret] as the instruction runner.
    {[
      match initial (limits ~page_size ~max_deletions) with
      | Error Invalid_limits -> Error Invalid_limits
      | Ok initial_state ->
        let state = ref initial_state in
        let dispatch event =
          let { next; effects } = step !state event in
          state := next;
          List.iter interpret effects
        in
        dispatch (Graph_ready (next_epoch ()));
        Ok dispatch
    ]}
    The runner sends completions back through [dispatch] on a later serialized
    turn. *)

(** {1 Construction and validation} *)

(** Both limits must be positive. [page_size] bounds definition batches and
    the runner uses the same size for its catalog queries. [max_deletions]
    bounds the deletion fences retained during a scan. *)
val limits : page_size:int -> max_deletions:int -> config

(** {1 Capability details}

    The host supplies the next fresh position in a single, increasing request
    sequence when an event can start a scan or allocate definition reads.
    A definition instruction lists batches in UUID order. The runner reserves
    consecutive positions and registers the reads from the last batch to the
    first, then delivers the requests in the listed order.
    Continuations keep the first page's scan epoch across separate Worker reads.
    Definition slots must be paired with their requested identifiers after
    validating the Worker response's length and identifier correspondence.
    Publications sort definitions by order and then UUID. *)

(** {1 Lifecycle and recovery}

    [Graph_ready] starts a scan once per graph initialization or [Resync].
    A scan stays incomplete through pagination, failure and abandonment.
    A resync keeps the last definitions and default until refreshed; a reset
    clears them. A new scan supersedes the previous one. Recent point results
    fence older pages and are retained when the final page prunes old entries.
    A page may advertise a default before its definition arrives. A point
    deletion can clear it when the lookup still owns the UUID and its epoch is
    at least the epoch that advertised the default. Newer deletion fences
    suppress defaults advertised by older pages. A point deletion publishes
    a default change even when the definition list stays the same.
    If too many deletions arrive during a scan, the reducer restarts it before
    publishing the delta. *)

(** {1 Observation and helpers} *)

(** Before the scan is complete, absence is inconclusive. *)
val status_available : t -> string -> bool
val default_status : t -> Graph.Uuid.t option

module TEST :
  Stm_spec.TEST
    with type t = t
     and type config = config
     and type init_error = init_error
     and type input_event = input_event
     and type output_instruction = output_instruction
     and type transition = transition
