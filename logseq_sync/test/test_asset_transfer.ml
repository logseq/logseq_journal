module T = Logseq_sync_pure_reducer.Asset_transfer
module Contract = T.Test
module C = Logseq_sync_pure_reducer.Core
module A = Logseq_db_types.Asset_descriptor
module U = Logseq_db_types.Graph_types.Uuid

let get = function
  | Ok x -> x
  | Error e -> failwith e
;;

let uuid n = get (U.of_string (Printf.sprintf "00000000-0000-4000-8000-%012d" n))

let scope : C.graph_scope =
  { account =
      { managed_sync_origin = Uri.of_string "https://sync.example"
      ; user_id = "user"
      ; account_generation = 1
      ; presentation_generation = 1
      ; lifecycle_generation = 1L
      }
  ; graph_id = uuid 1
  ; graph_generation = 1
  }
;;

let asset ?(checksum = String.make 64 'a') ?(remote = true) ?current_checksum n =
  get
    (A.create
       ~uuid:(uuid n)
       ~source:
         (Managed
            (if remote then Some (get (A.version ~checksum ~file_type:"png")) else None))
       ~current_checksum
       ~size:None
       ~dimensions:None)
;;

let initial ?(scope = scope) ?(online = true) () =
  get
    (Contract.initial
       { active = 2; foreground_reserved = 1; pending = 3; retries = 2
       ; scope; online; unlocked = true })
;;

let step state event =
  let context () = Contract.show state ^ " + " ^ Contract.show_input_event event in
  if not (Contract.precond state event)
  then Alcotest.failf "inadmissible input: %s" (context ());
  let transition = Contract.step state event in
  if not (Contract.postcond state event transition)
  then Alcotest.failf "invalid transition: %s -> %s" (context ()) (Contract.show transition.next);
  transition.next, transition.effects
;;

let replace t consumer priority assets = step t (Replace { consumer; priority; assets })

let checks effects =
  List.filter_map
    (function
      | T.Check_cache x -> Some x
      | _ -> None)
    effects
;;

let fetches effects =
  List.filter_map
    (function
      | T.Fetch x -> Some x
      | _ -> None)
    effects
;;

let only = function
  | [ x ] -> x
  | xs -> failwith (Printf.sprintf "expected one item, got %d" (List.length xs))
;;

let check label expected actual = Alcotest.(check int) label expected actual

let ready t consumer =
  match T.availability t ~consumer with
  | [ (_, T.Ready _) ] -> true
  | _ -> false
;;

let release_present effects =
  List.exists
    (function
      | T.Release_handle "stale" -> true
      | _ -> false)
    effects
;;

let bootstrap () =
  let t, effects = step (initial ()) (Descriptor_changed (asset 2)) in
  check "metadata does not download" 0 (List.length effects);
  check "no unsolicited demand" 0 (T.pending_count t)
;;

let coalescing () =
  let t, e = replace (initial ()) "recent" Background [ asset 2 ] in
  let lookup = only (checks e) in
  let t, e = replace t "visible" Foreground [ asset 2 ] in
  check "share cache lookup" 0 (List.length (checks e));
  let t, e = step t (Cache_checked (lookup, Ok None)) in
  let job = only (fetches e) in
  let t, e = step t (Release "recent") in
  Alcotest.(check bool)
    "still wanted"
    false
    (List.exists
       (function
         | T.Cancel _ -> true
         | _ -> false)
       e);
  let t, _ = step t (Downloaded (job, Ok "local")) in
  Alcotest.(check bool) "visible ready" true (ready t "visible");
  check "released reason" 0 (List.length (T.availability t ~consumer:"recent"))
;;

let waiting_remote () =
  let t, e = replace (initial ()) "visible" Foreground [ asset ~remote:false 2 ] in
  check
    "no GET without remote metadata"
    0
    (List.length (checks e) + List.length (fetches e));
  Alcotest.(check bool)
    "pending remote"
    true
    (match T.availability t ~consumer:"visible" with
     | [ (_, T.Waiting_remote) ] -> true
     | _ -> false);
  let _, e = step t (Descriptor_changed (asset 2)) in
  check "published version becomes eligible" 1 (List.length (checks e))
;;

let external_asset () =
  let a =
    get
      (A.create
         ~uuid:(uuid 2)
         ~source:(External "https://example/image")
         ~current_checksum:None
         ~size:None
         ~dimensions:None)
  in
  let t, e = replace (initial ()) "visible" Foreground [ a ] in
  check "external excluded" 0 (T.pending_count t);
  check "external has no managed IO" 0 (List.length (checks e) + List.length (fetches e))
;;

let stale () =
  let t, e = replace (initial ()) "visible" Foreground [ asset 2 ] in
  let t, e = step t (Cache_checked (only (checks e), Ok None)) in
  let old = only (fetches e) in
  let t, _ = step t (Descriptor_changed (asset ~checksum:(String.make 64 'b') 2)) in
  let t, e = step t (Downloaded (old, Ok "stale")) in
  Alcotest.(check bool) "stale handle cleaned" true (release_present e);
  Alcotest.(check bool) "old version never ready" false (ready t "visible");
  let t, _ = step t Shutdown in
  let _, e = step t (Downloaded (old, Ok "stale")) in
  Alcotest.(check bool) "shutdown cleans completion" true (release_present e)
;;

let foreground () =
  let t, e = replace (initial ()) "bg1" Background [ asset 2 ] in
  let t, e = step t (Cache_checked (only (checks e), Ok None)) in
  check "first background fetch" 1 (List.length (fetches e));
  let t, e = replace t "bg2" Background [ asset 3 ] in
  check "reserve foreground slot" 0 (List.length (checks e));
  let _, e = replace t "visible" Foreground [ asset 4 ] in
  check "foreground runs" 1 (List.length (checks e))
;;

let backpressure () =
  let t, _ = replace (initial ()) "bg" Background [ asset 2; asset 3 ] in
  let t, e = replace t "next" Background [ asset 5 ] in
  Alcotest.(check bool)
    "explicit pressure"
    true
    (List.exists
       (function
         | T.Backpressure "next" -> true
         | _ -> false)
       e);
  check
    "unaccepted demand not retained"
    0
    (List.length (T.availability t ~consumer:"next"));
  let t, e = step t (Release "bg") in
  Alcotest.(check bool) "enumerator can resume" true (List.mem T.Capacity_available e);
  let t, _ = replace t "next" Background [ asset 5 ] in
  check "accepted after capacity available" 1 (T.pending_count t)
;;

let descriptor_change_at_capacity () =
  let t = get (Contract.initial
      { active = 1; foreground_reserved = 0; pending = 1; retries = 1
      ; scope; online = true; unlocked = true }) in
  let t, effects = replace t "first" Foreground [ asset 2 ] in
  let t, _ = step t (Cache_checked (only (checks effects), Ok (Some "cached"))) in
  let t, effects = replace t "second" Foreground [ asset 3 ] in
  let second = only (checks effects) in
  let updated = asset ~checksum:(String.make 64 'b') 2 in
  let t, effects = step t (Descriptor_changed updated) in
  check "descriptor invalidation respects the pending limit" 1 (T.pending_count t);
  Alcotest.(check bool) "waiting consumer receives backpressure" true
    (List.mem (T.Backpressure "first") effects);
  Alcotest.(check bool) "the old cache handle is released" true
    (List.mem (T.Release_handle "cached") effects);
  Alcotest.(check bool) "the old version is no longer ready" false (ready t "first");
  let checksum = String.make 64 'c' in
  let latest = asset ~checksum 2 in
  let t, _ = step t (Descriptor_changed latest) in
  let t, effects = step t (Cache_checked (second, Ok (Some "second-cached"))) in
  check "replacement is admitted when capacity frees" 1 (T.pending_count t);
  let lookup = only (checks effects) in
  Alcotest.(check bool) "admitted lookup uses the latest version" true
    (lookup.asset = uuid 2 && lookup.source = T.Remote_version (get (A.version ~checksum ~file_type:"png")))
;;

let offline () =
  let t, e = replace (initial ~online:false ()) "visible" Foreground [ asset 2 ] in
  let t, e = step t (Cache_checked (only (checks e), Ok (Some "cached"))) in
  Alcotest.(check bool) "offline cache usable" true (ready t "visible");
  check "offline no fetch" 0 (List.length (fetches e))
;;

let retry_limit () =
  let t, e = replace (initial ()) "visible" Foreground [ asset 2 ] in
  let t, e = step t (Cache_checked (only (checks e), Ok None)) in
  let rec loop t job attempt =
    let t, e = step t (Downloaded (job, Error T.Not_found)) in
    let timers =
      List.filter_map
        (function
          | T.Retry_after x -> Some x.id
          | _ -> None)
        e
    in
    if attempt = 3
    then check "bounded retry" 0 (List.length timers)
    else (
      let t, e = step t (Retry_elapsed (only timers)) in
      loop t (only (fetches e)) (attempt + 1))
  in
  loop t (only (fetches e)) 1
;;

let duplicate () =
  let t, e = replace (initial ()) "visible" Foreground [ asset 2 ] in
  let t, e = step t (Cache_checked (only (checks e), Ok None)) in
  let job = only (fetches e) in
  let t, _ = step t (Downloaded (job, Ok "local")) in
  let t, e = step t (Downloaded (job, Ok "local")) in
  Alcotest.(check bool) "duplicate keeps live handle" true (ready t "visible");
  Alcotest.(check bool)
    "does not release live handle"
    false
    (List.exists
       (function
         | T.Release_handle "local" -> true
         | _ -> false)
       e)
;;

let foreground_queue_capacity () =
  let t, _ = replace (initial ()) "bg" Background [ asset 2; asset 3 ] in
  let t, e = replace t "more-bg" Background [ asset 4 ] in
  Alcotest.(check bool)
    "reserve pending slot"
    true
    (List.exists
       (function
         | T.Backpressure "more-bg" -> true
         | _ -> false)
       e);
  let t, e = replace t "visible" Foreground [ asset 5 ] in
  check "foreground admitted despite background backlog" 1 (List.length (checks e));
  check "bounded admitted jobs" 3 (T.pending_count t)
;;

let lock_and_network () =
  let t, e = replace (initial ()) "visible" Foreground [ asset 2 ] in
  let t, e = step t (Cache_checked (only (checks e), Ok None)) in
  let old = only (fetches e) in
  let t, e = step t (Unlock_changed false) in
  Alcotest.(check bool) "lock cancels IO" true (List.mem (T.Cancel (T.Download old)) e);
  let t, e = step t (Downloaded (old, Ok "stale")) in
  Alcotest.(check bool) "lock fences bytes" true (release_present e);
  let t, _ = step t (Network_changed false) in
  let t, e = step t (Unlock_changed true) in
  check "unlock while offline has no GET" 0 (List.length (fetches e));
  let _, e = step t (Network_changed true) in
  check "online resumes demand" 1 (List.length (fetches e))
;;

let failed_transfer () =
  let t, effects = replace (initial ()) "visible" Foreground [ asset 2 ] in
  let t, effects = step t (Cache_checked (only (checks effects), Ok None)) in
  let download = only (fetches effects) in
  let t, effects = step t (Downloaded (download, Error Network)) in
  t, download, effects
;;

let manual_retry_cached_file () =
  let t, _, _ = failed_transfer () in
  let t, effects = step t (Retry (uuid 2)) in
  check "manual retry checks local before downloading" 1 (List.length (checks effects));
  check
    "manual retry does not fetch before cache answer"
    0
    (List.length (fetches effects));
  let t, effects =
    step t (Cache_checked (only (checks effects), Ok (Some "recovered")))
  in
  Alcotest.(check bool) "recovered local file becomes Ready" true (ready t "visible");
  check "local recovery needs no download" 0 (List.length (fetches effects))
;;

let manual_retry_missing_file () =
  let t, _, _ = failed_transfer () in
  let t, effects = step t (Retry (uuid 2)) in
  check "retry starts one local lookup" 1 (List.length (checks effects));
  let t, effects = step t (Cache_checked (only (checks effects), Ok None)) in
  check "missing local starts one download" 1 (List.length (fetches effects));
  let t, effects = step t (Downloaded (only (fetches effects), Ok "downloaded")) in
  Alcotest.(check bool) "download completes Ready" true (ready t "visible");
  check "completion does not start another download" 0 (List.length (fetches effects))
;;

let duplicate_retry_while_loading () =
  let t, _, _ = failed_transfer () in
  let t, effects = step t (Retry (uuid 2)) in
  check "retry starts local lookup" 1 (List.length (checks effects));
  let local = only (checks effects) in
  let t, effects = step t (Retry (uuid 2)) in
  check "retry while checking has no effects" 0 (List.length effects);
  Alcotest.(check bool) "local lookup stays current" true (T.ticket_current t (T.Lookup local));
  let t, effects = step t (Cache_checked (local, Ok None)) in
  let download = only (fetches effects) in
  let t, effects = step t (Retry (uuid 2)) in
  check "retry while fetching has no effects" 0 (List.length effects);
  Alcotest.(check bool) "download stays current" true (T.ticket_current t (T.Download download))
;;

let ready_version_changes () =
  let original=asset 2 in
  let t,effects=replace(initial()) "visible" Foreground [original] in
  let t,_=step t(Cache_checked(only(checks effects),Ok(Some "displayed"))) in
  let t,effects=step t(Retry(uuid 2)) in
  check "Ready ignores manual retry" 0(List.length effects);
  let t,effects=step t(Descriptor_changed original) in
  check "same version retains Ready without IO" 0(List.length effects);
  Alcotest.(check bool) "same version remains ready" true(ready t "visible");
  let changed=asset ~checksum:(String.make 64 'b') 2 in
  let t,effects=step t(Descriptor_changed changed) in
  Alcotest.(check bool) "new content cannot reuse old Ready" false(ready t "visible");
  check "new version checks its own cache" 1(List.length(checks effects));
  Alcotest.(check bool) "old transfer retain is released" true
    (List.exists(function T.Release_handle "displayed"->true|_->false)effects);
  let t,_=step t(Cache_checked(only(checks effects),Ok(Some "new-content"))) in
  Alcotest.(check bool) "new content becomes Ready" true
    (T.availability t ~consumer:"visible"=[uuid 2,T.Ready "new-content"])
;;

let manual_retry_fences_old_work () =
  let t, old, effects = failed_transfer () in
  let timer =
    List.find_map
      (function
        | T.Retry_after { id; _ } -> Some id
        | _ -> None)
      effects
    |> Option.get
  in
  let t, effects = step t (Retry (uuid 2)) in
  check "retry starts fresh local lookup" 1 (List.length (checks effects));
  let local = only (checks effects) in
  let t, effects = step t (Retry_elapsed timer) in
  check "old automatic timer cannot duplicate manual retry" 0 (List.length effects);
  let t, effects = step t (Downloaded (old, Ok "stale")) in
  Alcotest.(check bool)
    "late old download releases its handle"
    true
    (release_present effects);
  Alcotest.(check bool)
    "fresh local ticket survives stale completion"
    true
    (T.ticket_current t (T.Lookup local));
  let t, effects = step t (Release "visible") in
  Alcotest.(check bool)
    "release cancels local lookup"
    true
    (List.mem (T.Cancel (T.Lookup local)) effects);
  let t, effects = step t (Cache_checked (local, Ok (Some "stale"))) in
  Alcotest.(check bool)
    "released completion cleans resource"
    true
    (release_present effects);
  check
    "released consumer is not resurrected"
    0
    (List.length (T.availability t ~consumer:"visible"));
  let scope = { scope with graph_generation = scope.graph_generation + 1 } in
  let fresh = initial ~scope () in
  let fresh, effects = step fresh (Downloaded (old, Ok "stale")) in
  Alcotest.(check bool)
    "old scope completion cleans resource"
    true
    (release_present effects);
  check "old scope cannot create demand" 0 (T.pending_count fresh)
;;

let local_before_remote () =
  let a = asset ~remote:false ~current_checksum:(String.make 64 'a') 2 in
  let t, effects = replace (initial ~online:false ()) "visible" Foreground [ a ] in
  check "pending local original is checked offline" 1 (List.length (checks effects));
  let t, effects = step t (Cache_checked (only (checks effects), Ok (Some "original"))) in
  Alcotest.(check bool) "local original is Ready before upload" true (ready t "visible");
  check "local original never downloads" 0 (List.length (fetches effects))
;;

let local_miss_waits_for_publication () =
  let a = asset ~remote:false ~current_checksum:(String.make 64 'a') 2 in
  let t, effects = replace (initial ()) "visible" Foreground [ a ] in
  check "pending original gets one lookup" 1 (List.length (checks effects));
  let t, effects = step t (Cache_checked (only (checks effects), Ok None)) in
  check "missing local original does not GET" 0 (List.length (fetches effects));
  Alcotest.(check bool) "missing local waits for remote version" true
    (T.availability t ~consumer:"visible" = [ uuid 2, T.Waiting_remote ]);
  let t, effects = step t (Network_changed true) in
  check "network cannot manufacture remote version" 0 (List.length (checks effects) + List.length (fetches effects));
  let _, effects = step t (Descriptor_changed (asset 2)) in
  check "publication starts fresh lookup" 1 (List.length (checks effects))
;;

let local_checksum_fences_lookup () =
  let local c = asset ~remote:false ~current_checksum:(String.make 64 c) 2 in
  let t, effects = replace (initial ()) "visible" Foreground [ local 'a' ] in
  check "local checksum starts lookup" 1 (List.length (checks effects));
  let old = only (checks effects) in
  let t, effects = step t (Descriptor_changed (local 'b')) in
  check "new local checksum starts fresh lookup" 1 (List.length (checks effects));
  let t, effects = step t (Cache_checked (old, Ok (Some "stale"))) in
  Alcotest.(check bool) "old local completion releases lease" true (release_present effects);
  Alcotest.(check bool) "old local completion cannot become Ready" false (ready t "visible")
;;

let generated_traces () =
  let property =
    QCheck.Test.make ~name:"asset transfer transition contract" ~count:250 QCheck.int
      (fun seed ->
         let random = Random.State.make [| seed |] in
         let rec trace state last_completion remaining =
           if remaining = 0
           then true
           else (
             let event =
               match last_completion with
               | Some event when Random.State.int random 7 = 0 -> event
               | _ -> QCheck.Gen.generate1 ~rand:random (Contract.arb_input_event state).gen
             in
             let next, _ = step state event in
             let last_completion =
               match event with
               | T.Cache_checked _ | T.Downloaded _ | T.Retry_elapsed _ -> Some event
               | _ -> last_completion
             in
             trace next last_completion (remaining - 1))
         in
         trace (initial ()) None 80)
  in
  QCheck.Test.check_exn ~rand:(Random.State.make [| 546565 |]) property
;;

let () =
  Alcotest.run
    "asset transfer"
    [ ( "public reducer"
      , List.map
          (fun (name, f) -> Alcotest.test_case name `Quick f)
          [ "metadata is not demand", bootstrap
          ; "coalescing and reasons", coalescing
          ; "waiting remote", waiting_remote
          ; "external excluded", external_asset
          ; "version and scope fence", stale
          ; "foreground reserve", foreground
          ; "backpressure", backpressure
          ; "descriptor change at capacity", descriptor_change_at_capacity
          ; "offline cache", offline
          ; "local before upload offline", local_before_remote
          ; "local miss waits for publication", local_miss_waits_for_publication
          ; "local checksum fences lookup", local_checksum_fences_lookup
          ; "bounded 404 retry", retry_limit
          ; "duplicate completion", duplicate
          ; "pending foreground capacity", foreground_queue_capacity
          ; "lock and network", lock_and_network
          ; "manual retry finds local file", manual_retry_cached_file
          ; "manual retry downloads only after local miss", manual_retry_missing_file
          ; "manual retry is inert while loading", duplicate_retry_while_loading
          ; "Ready tracks current content version", ready_version_changes
          ; "manual retry fences old work", manual_retry_fences_old_work
          ; "generated transition traces", generated_traces
          ] )
    ]
;;
