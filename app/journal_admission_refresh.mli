(** A refresh during an admission inspection queues one follow-up. *)

type t

type observation =
  | Unavailable
  | Loading
  | Available of Worker_pure_data.admission_inspection

type result =
  | Inspected of Worker_pure_data.admission_inspection
  | Inspection_unavailable

type graph_status =
  { graph_generation : int
  ; graph_open : bool
  }

type input_event =
  | Opened of graph_status
  | Refresh_requested of graph_status
  | Inspection_completed of Journal_graph_request.admission_request * result
  | Closed

type output_instruction = Inspect_admission of Journal_graph_request.admission_request
type config = unit
type init_error = |

include
  Stm_spec.S
  with type t := t
   and type input_event := input_event
   and type output_instruction := output_instruction
   and type config := config
   and type init_error := init_error

(** Install [next] before issuing an inspection. Queue [Inspection_completed]
    for a later serialized turn with the original process-local ticket.
    Closing the panel or switching graphs invalidates the ticket and late
    completions are ignored. An unavailable graph waits for an explicit refresh
    once open. *)

val observation : t -> observation

module Test :
  Stm_spec.TEST
  with type t = t
   and type input_event = input_event
   and type output_instruction = output_instruction
   and type transition = transition
   and type config = config
   and type init_error = init_error
