type work = Application | Coordination

type t =
  { mutex : Mutex.t
  ; mutable queue : (work * (unit -> unit)) list
  ; mutable wakeup : (unit -> unit) option
  ; mutable retired : bool
  }

let create () = { mutex = Mutex.create (); queue = []; wakeup = None; retired = false }

let enqueue_work work t thunk =
  Mutex.lock t.mutex;
  let wakeup =
    if t.retired && work = Application then None else (
      t.queue <- (work, thunk) :: t.queue;
      t.wakeup)
  in
  Mutex.unlock t.mutex;
  match wakeup with
  | Some wake -> wake ()
  | None -> ()
;;

let enqueue = enqueue_work Application
let enqueue_coordination = enqueue_work Coordination

let retire_application t =
  Mutex.lock t.mutex;
  t.retired <- true;
  t.wakeup <- None;
  t.queue <- List.filter (fun (work, _) -> work = Coordination) t.queue;
  Mutex.unlock t.mutex
;;

let set_wakeup t wakeup =
  Mutex.lock t.mutex;
  t.wakeup <- Some wakeup;
  let pending = t.queue <> [] in
  Mutex.unlock t.mutex;
  if pending then wakeup ()
;;

let drain t =
  let rec loop () =
    Mutex.lock t.mutex;
    match t.queue with
    | [] -> Mutex.unlock t.mutex
    | queue ->
      t.queue <- [];
      Mutex.unlock t.mutex;
      List.iter (fun (_, thunk) -> thunk ()) (List.rev queue);
      loop ()
  in
  loop ()
;;
