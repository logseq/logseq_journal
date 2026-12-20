module S = Logseq_db_storage.Mutation_effect_store
module U = Logseq_db_types.Graph_types.Uuid

let ok = function
  | Ok value -> value
  | Error _ -> failwith "intent store failed"
;;

let uuid n =
  U.of_string (Printf.sprintf "99000000-0000-4000-8000-%012d" n) |> Result.get_ok
;;

let namespace = String.make 64 'a'
let other = String.make 64 'b'

let fixture f =
  let path = Filename.temp_file "mutation-intent-synthetic-" ".sqlite" in
  Fun.protect ~finally:(fun () -> Sys.remove path) (fun () -> f path)
;;

let with_db path f =
  let db = Sqlite3.db_open path in
  Fun.protect
    ~finally:(fun () -> ignore (Sqlite3.db_close db))
    (fun () ->
       ok (S.initialize_database db);
       f db)
;;

let fresh_store_reads_are_empty_and_readonly () =
  fixture(fun path->
    let db=Sqlite3.db_open path in
    Fun.protect ~finally:(fun()->ignore(Sqlite3.db_close db))(fun()->
      Alcotest.(check bool) "fresh durable lookup is known absence" true
        (S.read db ~namespace ~mutation_id:(uuid 1)=Ok None);
      let page=ok(S.pending db ~namespace ~after:None ~limit:8) in
      Alcotest.(check bool) "fresh recovery is an empty complete page" true (page.items=[] && page.next=None);
      let stmt=Sqlite3.prepare db "SELECT count(*) FROM sqlite_master WHERE name='overlay_intents_v1'" in
      Fun.protect ~finally:(fun()->ignore(Sqlite3.finalize stmt))(fun()->
        Alcotest.(check bool) "schema query returns one row" true (Sqlite3.step stmt=Sqlite3.Rc.ROW);
        Alcotest.(check int) "read/recovery did not create a store" 0(Sqlite3.column_int stmt 0));
      Sqlite3.Rc.check(Sqlite3.exec db "CREATE TABLE overlay_intents_v1(unrelated INTEGER)");
      Alcotest.(check bool) "a malformed existing schema is not absence" true
        (Result.is_error(S.read db ~namespace ~mutation_id:(uuid 1)));
      Alcotest.(check bool) "a malformed recovery schema is not empty" true
        (Result.is_error(S.pending db ~namespace ~after:None ~limit:8))))
;;

let restart_and_identity () =
  fixture (fun path ->
    with_db path (fun db ->
      let stored =
        ok
          (S.prepare db ~namespace ~mutation_id:(uuid 1) ~payload:"complete intent bytes")
      in
      Alcotest.(check bool) "prepare has no invented commit" true (stored.evidence = None);
      let duplicate =
        ok
          (S.prepare db ~namespace ~mutation_id:(uuid 1) ~payload:"complete intent bytes")
      in
      Alcotest.(check int64)
        "same payload retains sequence"
        stored.sequence
        duplicate.sequence;
      Alcotest.(check bool)
        "same ID different payload conflicts"
        true
        (S.prepare db ~namespace ~mutation_id:(uuid 1) ~payload:"changed precondition"
         = Error S.Identity_conflict);
      ignore
        (ok
           (S.commit
              db
              ~namespace
              ~mutation_id:(uuid 1)
              ~payload:"complete intent bytes"
              ~evidence:"original generation/before/after/targets")));
    with_db path (fun db ->
      let stored = ok (S.read db ~namespace ~mutation_id:(uuid 1)) |> Option.get in
      Alcotest.(check (option string))
        "original evidence survives reopening"
        (Some "original generation/before/after/targets")
        stored.evidence;
      Alcotest.(check bool)
        "evidence cannot be replaced by current revision"
        true
        (S.commit
           db
           ~namespace
           ~mutation_id:(uuid 1)
           ~payload:stored.payload
           ~evidence:"later current revision"
         = Error S.Identity_conflict);
      ok
        (S.acknowledge
           db
           ~namespace
           ~mutation_id:(uuid 1)
           ~evidence:"original generation/before/after/targets");
      Alcotest.(check int)
        "acknowledged item leaves recovery"
        0
        (List.length (ok (S.pending db ~namespace ~after:None ~limit:8)).items);
      Alcotest.(check (option string))
        "ack retains durable commit evidence"
        stored.evidence
        (ok (S.read db ~namespace ~mutation_id:(uuid 1)) |> Option.get).evidence))
;;

let outbox_trigger_retains_safe_sqlite_cause () =
  let module Outbox = Logseq_db_storage.Sync_outbox_store in
  let module Diagnostic = Logseq_db_types.Failure_diagnostic in
  fixture (fun path ->
    let db = Sqlite3.db_open path in
    Fun.protect ~finally:(fun () -> ignore (Sqlite3.db_close db)) (fun () ->
      ok (Outbox.initialize_database db);
      Sqlite3.Rc.check (Sqlite3.exec db
        "CREATE TRIGGER synthetic_rejection BEFORE INSERT ON sync_outbox BEGIN SELECT RAISE(ABORT,'MAIN acceptance physical outbox rejection private-title secret-key'); END");
      let source = match Outbox.replace_database db ["synthetic record"] with
        | Error source -> source
        | Ok () -> Alcotest.fail "physical trigger did not reject outbox insert" in
      let detail = Diagnostic.of_source ~operation:"commitLocal" ~reason:"persistenceFailed" source in
      Alcotest.(check string) "SQLite extended trigger cause survives producer"
        "sqlite-constraint-trigger-1811" (Diagnostic.source_class detail);
      Alcotest.(check bool) "bounded safe carrier" true
        (String.length (Diagnostic.encode detail) <= 1024);
      Sqlite3.Rc.check (Sqlite3.exec db "DROP TRIGGER synthetic_rejection");
      ok (Outbox.replace_database db ["synthetic record"]);
      Alcotest.(check (list string)) "storage works after removing physical fault"
        ["synthetic record"] (ok (Outbox.read_database db))))
;;

let atomic_outbox_transaction () =
  fixture (fun path ->
    with_db path (fun db ->
      ignore
        (ok
           (S.prepare db ~namespace ~mutation_id:(uuid 2) ~payload:"persist before write"));
      Sqlite3.Rc.check
        (Sqlite3.exec db "CREATE TABLE synthetic_outbox(id INTEGER PRIMARY KEY)");
      Sqlite3.Rc.check (Sqlite3.exec db "BEGIN IMMEDIATE");
      Sqlite3.Rc.check (Sqlite3.exec db "INSERT INTO synthetic_outbox VALUES(1)");
      ignore
        (ok
           (S.commit
              db
              ~namespace
              ~mutation_id:(uuid 2)
              ~payload:"persist before write"
              ~evidence:"commit point"));
      Sqlite3.Rc.check (Sqlite3.exec db "ROLLBACK");
      Alcotest.(check (option string))
        "rollback retains prepared payload without commit"
        None
        (ok (S.read db ~namespace ~mutation_id:(uuid 2)) |> Option.get).evidence;
      Sqlite3.Rc.check (Sqlite3.exec db "BEGIN IMMEDIATE");
      Sqlite3.Rc.check (Sqlite3.exec db "INSERT INTO synthetic_outbox VALUES(1)");
      ignore
        (ok
           (S.commit
              db
              ~namespace
              ~mutation_id:(uuid 2)
              ~payload:"persist before write"
              ~evidence:"commit point"));
      Sqlite3.Rc.check (Sqlite3.exec db "COMMIT");
      Alcotest.(check (option string))
        "commit retains exact point"
        (Some "commit point")
        (ok (S.read db ~namespace ~mutation_id:(uuid 2)) |> Option.get).evidence))
;;

let paging_and_bounds () =
  fixture (fun path ->
    with_db path (fun db ->
      for i = 1 to 260 do
        ignore
          (ok (S.prepare db ~namespace ~mutation_id:(uuid i) ~payload:(string_of_int i)))
      done;
      ignore
        (ok (S.prepare db ~namespace:other ~mutation_id:(uuid 1) ~payload:"isolated"));
      let first = ok (S.pending db ~namespace ~after:None ~limit:256) in
      Alcotest.(check int) "bounded first page" 256 (List.length first.items);
      Alcotest.(check bool)
        "partial does not claim complete"
        true
        (Option.is_some first.next);
      let last = ok (S.pending db ~namespace ~after:first.next ~limit:256) in
      Alcotest.(check int)
        "continuation retains remaining items"
        4
        (List.length last.items);
      Alcotest.(check bool) "last page is complete" true (last.next = None);
      Alcotest.(check bool)
        "unbounded page refused"
        true
        (Result.is_error (S.pending db ~namespace ~after:None ~limit:1000));
      Alcotest.(check bool)
        "unknown commit cannot manufacture evidence"
        true
        (Result.is_error
           (S.commit
              db
              ~namespace
              ~mutation_id:(uuid 999)
              ~payload:"absent"
              ~evidence:"invented"));
      Alcotest.(check bool)
        "uncommitted acknowledgement refused"
        true
        (Result.is_error
           (S.acknowledge db ~namespace ~mutation_id:(uuid 1) ~evidence:"invented"))))
;;

let recovery_has_total_byte_budget () =
  fixture (fun path ->
    with_db path (fun db ->
      let payload = String.make 2097152 'p'
      and evidence = String.make 1048576 'e' in
      for n = 1 to 3 do
        ignore (ok (S.prepare db ~namespace ~mutation_id:(uuid n) ~payload));
        ignore (ok (S.commit db ~namespace ~mutation_id:(uuid n) ~payload ~evidence))
      done;
      let rec pages after expected =
        let page = ok (S.pending db ~namespace ~after ~limit:256) in
        Alcotest.(check int)
          "byte budget stops before second large item"
          1
          (List.length page.items);
        Alcotest.(check bool)
          "sequence continuation does not skip large rows"
          true
          ((List.hd page.items).mutation_id = uuid expected);
        if expected < 3
        then (
          Alcotest.(check bool)
            "byte-truncated page remains Partial"
            true
            (Option.is_some page.next);
          pages page.next (expected + 1))
        else
          Alcotest.(check bool)
            "last byte-bounded page is complete"
            true
            (page.next = None)
      in
      pages None 1))
;;


module Checkpoint = Logseq_db_types.Sync_checkpoint
let checkpoint_cursor n =
  Logseq_db_types.Server_cursor.of_int64 n |> Result.get_ok
;;
let checkpoint ~cursor ~checksum =
  Checkpoint.create
    ~graph_id:(Logseq_db_types.Graph_types.Uuid.of_string
      "a1000000-0000-4000-a000-000000000081" |> Result.get_ok)
    ~schema:Logseq_db_types.Graph_types.{ major = 1; minor = 0 }
    ~applied_server_t:(checkpoint_cursor cursor) ~checksum |> Result.get_ok
;;
let remove_if_exists path =
  if Sys.file_exists path then Sys.remove path
;;
let wal_checkpoint_reads_without_sidecars () =
  let module Store = Logseq_db_storage.Sync_checkpoint_store in
  let path = Filename.temp_file "sync-checkpoint-wal-" ".sqlite" in
  let wal = path ^ "-wal" and shm = path ^ "-shm" in
  let cleanup () = List.iter remove_if_exists [path; wal; shm] in
  Fun.protect ~finally:cleanup (fun () ->
    let expected = checkpoint ~cursor:1L ~checksum:"0123456789abcdef" in
    let db = Sqlite3.db_open path in
    Sqlite3.Rc.check (Sqlite3.exec db "PRAGMA journal_mode=WAL");
    ok (Store.initialize_database db expected);
    Sqlite3.Rc.check (Sqlite3.exec db "PRAGMA wal_checkpoint(TRUNCATE)");
    if not (Sqlite3.db_close db) then failwith "fixture close failed";
    remove_if_exists wal;
    remove_if_exists shm;
    let actual = match Store.read_path path with
      | Ok value -> value
      | Error message -> Alcotest.fail ("WAL read failed: " ^ message) in
    Alcotest.(check bool) "WAL checkpoint matches" true
      (Logseq_db_types.Sync_checkpoint.equal expected actual);
    let again = match Store.read_path path with
      | Ok value -> value
      | Error message -> Alcotest.fail ("repeat WAL read failed: " ^ message) in
    Alcotest.(check bool) "checkpoint remains readable and unchanged" true
      (Logseq_db_types.Sync_checkpoint.equal expected again);
    let missing = path ^ ".absent" in
    remove_if_exists missing;
    Alcotest.(check bool) "absent path stays an error without creation" true
      (Result.is_error (Store.read_path missing) && not (Sys.file_exists missing)))
;;
let wal_checkpoint_keeps_current_wal_content_and_user_data () =
  let module Store = Logseq_db_storage.Sync_checkpoint_store in
  let path = Filename.temp_file "sync-checkpoint-wal-live-" ".sqlite" in
  let wal = path ^ "-wal" and shm = path ^ "-shm" in
  let cleanup () = List.iter remove_if_exists [path; wal; shm] in
  Fun.protect ~finally:cleanup (fun () ->
    let base = checkpoint ~cursor:1L ~checksum:"0123456789abcdef" in
    let latest = checkpoint ~cursor:7L ~checksum:"fedcba9876543210" in
    let db = Sqlite3.db_open path in
    Fun.protect ~finally:(fun () -> ignore (Sqlite3.db_close db)) (fun () ->
      Sqlite3.Rc.check (Sqlite3.exec db "PRAGMA journal_mode=WAL");
      Sqlite3.Rc.check (Sqlite3.exec db "PRAGMA wal_autocheckpoint=0");
      ok (Store.initialize_database db base);
      Sqlite3.Rc.check (Sqlite3.exec db "CREATE TABLE user_data(value TEXT)");
      Sqlite3.Rc.check (Sqlite3.exec db "INSERT INTO user_data VALUES('kept')");
      Sqlite3.Rc.check (Sqlite3.exec db "PRAGMA wal_checkpoint(TRUNCATE)");
      ok (Store.update_database db latest);
      Alcotest.(check bool) "fixture update is in WAL" true (Sys.file_exists wal);
      let actual = match Store.read_path path with
        | Ok value -> value
        | Error message -> Alcotest.fail ("live WAL read failed: " ^ message) in
      Alcotest.(check bool) "current committed WAL content is visible" true
        (Logseq_db_types.Sync_checkpoint.equal latest actual);
      Alcotest.(check bool) "WAL frame remains while owner is active" true
        (Sys.file_exists wal);
      let reader = Sqlite3.db_open ~mode:`NO_CREATE path in
      Fun.protect ~finally:(fun () -> ignore (Sqlite3.db_close reader)) (fun () ->
        Sqlite3.Rc.check (Sqlite3.exec reader "PRAGMA query_only = ON");
        let reread = ok (Store.read_database reader) in
        Alcotest.(check bool) "logical checkpoint remains unchanged" true
          (Logseq_db_types.Sync_checkpoint.equal latest reread);
        let statement = Sqlite3.prepare reader "SELECT value FROM user_data" in
        Fun.protect ~finally:(fun () -> ignore (Sqlite3.finalize statement)) (fun () ->
          Alcotest.(check bool) "user row still present" true
            (Sqlite3.step statement = Sqlite3.Rc.ROW);
          Alcotest.(check string) "user data unchanged" "kept"
            (Sqlite3.column_text statement 0)))))
;;

let () =
  Alcotest.run
    "durable mutation intent bytes"
    [ ( "storage"
      , [ Alcotest.test_case "fresh reads are empty without schema writes" `Quick fresh_store_reads_are_empty_and_readonly
        ; Alcotest.test_case "restart and exact identity" `Quick restart_and_identity
        ; Alcotest.test_case "SQLite trigger safe extended cause" `Quick outbox_trigger_retains_safe_sqlite_cause
        ; Alcotest.test_case "atomic outbox transaction" `Quick atomic_outbox_transaction
        ; Alcotest.test_case "bounded scoped recovery" `Quick paging_and_bounds
        ; Alcotest.test_case
            "recovery total byte budget"
            `Quick
            recovery_has_total_byte_budget
        ; Alcotest.test_case "WAL checkpoint reads existing database without creation"
            `Quick wal_checkpoint_reads_without_sidecars
        ; Alcotest.test_case "WAL checkpoint keeps live WAL content and user data"
            `Quick wal_checkpoint_keeps_current_wal_content_and_user_data
        ] )
    ]
;;
