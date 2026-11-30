(**
    The Sync runner owns cache I/O and cleanup. Use reducer effects to access
    these process-local resources. Handles and staged values carry no durable proof. *)

type t

type handle
type error
type staged
