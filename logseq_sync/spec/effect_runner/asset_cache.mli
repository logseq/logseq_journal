(**
    Name the opaque cache resources owned by the Sync effect runner.
    There is no public cache constructor or execution API here: business requests
    enter [Logseq_sync_pure_reducer.Core.step], and the runner performs cache I/O.
    Cache handles and staged values are process-local resources, not durable proofs. *)

type t

type handle
type error
type staged

(** Access cached assets through Sync's runner effects. Queue completions for
    later serialized turns. The runner owns cache cleanup and its lifecycle
    owner shuts it down. *)
