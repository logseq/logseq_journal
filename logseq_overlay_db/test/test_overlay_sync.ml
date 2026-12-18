module Database = Logseq_overlay_db.Database
module T = Test_support
module Types = Logseq_overlay_db.Types
open Types

let server_cursor value =
  Server_cursor.of_int64 (Int64.of_int value)
  |> Result.map_error (fun `Negative_cursor -> "negative cursor")
  |> T.require_ok ~behavior:"construct server cursor"
;;

let checksum value =
  Checksum.of_string ("checksum:v1:" ^ value)
  |> T.require_ok ~behavior:"construct checksum"
;;

let encoded ?(maximum_bytes = 1_024) value =
  encoded_transaction_of_string ~maximum_bytes value
  |> T.require_ok ~behavior:"bounded encoded transaction"
;;

let commit_plain_authoritative database ~cursor wire behavior =
  let batch =
    authoritative_batch
      ~maximum_count:16
      ~maximum_bytes:4_096
      ~transactions:[ authoritative_transaction ~cursor ~transaction:(encoded wire) ]
      ~through:cursor
      ~checksum:None
    |> T.require_ok ~behavior
  in
  let sync = Database.inspect_sync database |> T.require_ok ~behavior in
  let prepared, crypto =
    Database.begin_authoritative database ~expected:(sync_view_token sync) batch
    |> T.require_ok ~behavior
  in
  T.require (Option.is_none crypto) "plaintext authoritative batch requested crypto";
  match
    Database.apply_authoritative database prepared ~decrypted:None
    |> T.require_ok ~behavior
  with
  | Authoritative_applied commit -> commit
  | Authoritative_deferred _ -> Alcotest.fail "ordinary authoritative batch was deferred"
;;

let empty_authoritative_batch wires =
  let transactions =
    List.mapi
      (fun index wire ->
         authoritative_transaction
           ~cursor:(server_cursor (index + 1))
           ~transaction:(encoded wire))
      wires
  in
  authoritative_batch
    ~maximum_count:16
    ~maximum_bytes:4096
    ~transactions
    ~through:(server_cursor (List.length wires))
    ~checksum:None
  |> T.require_ok ~behavior:"construct empty-compatible authoritative batch"
;;

let apply_empty_compatible_batch database batch =
  let behavior = "apply empty-compatible authoritative batch" in
  let sync = Database.inspect_sync database |> T.require_ok ~behavior in
  let prepared, crypto =
    Database.begin_authoritative database ~expected:(sync_view_token sync) batch
    |> T.require_ok ~behavior
  in
  T.require (Option.is_none crypto) "empty/plain batch requested crypto";
  match
    Database.apply_authoritative database prepared ~decrypted:None
    |> T.require_ok ~behavior
  with
  | Authoritative_applied commit -> commit
  | Authoritative_deferred _ -> Alcotest.fail "empty/plain batch unexpectedly deferred"
;;

let empty_batch_state database =
  let behavior = "inspect empty authoritative regression" in
  let sync = Database.inspect_sync database |> T.require_ok ~behavior in
  let snapshot = Database.current_snapshot database |> T.require_ok ~behavior in
  Fun.protect
    ~finally:(fun () -> Database.release_snapshot snapshot)
    (fun () ->
       let version = Database.snapshot_version snapshot in
       let updated =
         match
           Database.get_outline_blocks snapshot [ T.authoritative_block_uuid ]
           |> T.require_ok ~behavior
         with
         | [ Present_block { value; _ } ] -> value.block.updated_at_ms
         | _ -> Alcotest.fail "authoritative fixture block missing"
       in
       sync, version.projection_revision, updated)
;;

let empty_batch_update_wire =
  "[[\"~:db/add\",[\"~:block/uuid\",\"~u22222222-2222-4222-8222-222222222224\"],\"~:block/updated-at\",1704067200123]]"
;;

let empty_authoritative_preserves_logical_state wire database =
  let before, projection, updated = empty_batch_state database in
  let commit =
    apply_empty_compatible_batch database (empty_authoritative_batch [ wire ])
  in
  let after, after_projection, after_updated = empty_batch_state database in
  T.require
    (Server_cursor.equal (sync_view_checkpoint after) (server_cursor 1))
    "empty tx did not advance checkpoint";
  T.require
    (not (sync_token_equal (sync_view_token before) (sync_view_token after)))
    "empty tx did not advance sync revision";
  T.require
    (Projection_revision.equal projection after_projection && updated = after_updated)
    "empty tx changed logical data/revision";
  T.require
    (commit.logical_change_summary = No_logical_change)
    "empty tx emitted logical change";
  T.require (sync_view_submissions after = []) "empty tx fabricated outbox submissions";
  match
    Database.begin_authoritative
      database
      ~expected:(sync_view_token before)
      (empty_authoritative_batch [ wire ])
  with
  | Error Authoritative_sync_token_conflict -> ()
  | _ -> Alcotest.fail "successful empty transaction left its old token usable"
;;

let empty_authoritative_mixed_batch database =
  let _before, projection, _updated = empty_batch_state database in
  let commit =
    apply_empty_compatible_batch
      database
      (empty_authoritative_batch [ "[]"; empty_batch_update_wire; "[]" ])
  in
  let after, after_projection, updated = empty_batch_state database in
  T.require
    (Server_cursor.equal commit.checkpoint (server_cursor 3)
     && Server_cursor.equal (sync_view_checkpoint after) (server_cursor 3))
    "mixed batch dropped empty cursor slots";
  T.require
    (updated = 1_704_067_200_123L
     && not (Projection_revision.equal projection after_projection))
    "mixed batch failed to apply real operation"
;;

let with_reopenable_mirror ~behavior run =
  T.with_temp_directory "overlay-reopen-" (fun support ->
    let path = T.seed_mirror support in
    let dependencies = T.dependencies ~behavior in
    Eio_main.run (fun _ ->
      Eio.Switch.run (fun sw ->
        let handles = ref [] in
        let open_database () =
          let inspection =
            Database.inspect_mirror
              ~application_support_directory:support
              ~graph_id:T.graph_uuid
            |> T.require_ok ~behavior
          in
          let database =
            Database.open_
              ~sw
              dependencies
              inspection
              ~graph_name:"overlay-reopen-fixture"
            |> T.require_ok ~behavior
          in
          handles := database :: !handles;
          database
        in
        Fun.protect
          ~finally:(fun () ->
            List.iter
              (fun db ->
                 try ignore (Database.close db) with
                 | _ -> ())
              !handles)
          (fun () -> run path open_database (open_database ())))))
;;

let with_empty_authoritative_storage =
  with_reopenable_mirror ~behavior:"empty authoritative durability"
;;

let empty_authoritative_survives_reopen () =
  with_empty_authoritative_storage (fun _path open_database database ->
    let before, projection, updated = empty_batch_state database in
    ignore (apply_empty_compatible_batch database (empty_authoritative_batch [ "[]" ]));
    let committed, _, _ = empty_batch_state database in
    Database.close database |> T.require_ok ~behavior:"close empty authoritative";
    let reopened = open_database () in
    let restored, restored_projection, restored_updated = empty_batch_state reopened in
    T.require
      (Server_cursor.equal (sync_view_checkpoint restored) (server_cursor 1))
      "reopen lost empty server cursor";
    T.require
      (sync_token_equal (sync_view_token committed) (sync_view_token restored)
       && not (sync_token_equal (sync_view_token before) (sync_view_token restored)))
      "reopen lost sync revision";
    T.require
      (Projection_revision.equal projection restored_projection
       && updated = restored_updated)
      "reopen changed empty logical state";
    ignore
      (commit_plain_authoritative
         reopened
         ~cursor:(server_cursor 2)
         empty_batch_update_wire
         "next cursor after empty reopen"))
;;

let empty_authoritative_failure_is_atomic ~storage () =
  with_empty_authoritative_storage (fun path open_database database ->
    let before, projection, updated = empty_batch_state database in
    let invalid = "[[\"~:db/add\",null,\"~:block/foo\",1]]" in
    let wires =
      if storage
      then [ "[]"; empty_batch_update_wire; "[]" ]
      else [ "[]"; empty_batch_update_wire; invalid ]
    in
    let batch = empty_authoritative_batch wires in
    let prepared, _ =
      Database.begin_authoritative database ~expected:(sync_view_token before) batch
      |> T.require_ok ~behavior:"prepare empty-containing rollback"
    in
    let sql command =
      let db = Sqlite3.db_open ~mode:`NO_CREATE path in
      Fun.protect
        ~finally:(fun () -> ignore (Sqlite3.db_close db))
        (fun () -> Sqlite3.Rc.check (Sqlite3.exec db command))
    in
    if storage
    then
      sql
        "CREATE TRIGGER fail_empty_checkpoint BEFORE UPDATE ON sync_meta BEGIN SELECT \
         RAISE(ABORT, 'synthetic empty metadata failure'); END";
    (match Database.apply_authoritative database prepared ~decrypted:None with
     | Error (Authoritative_commit_persistence_failed _) when storage -> ()
     | Error (Authoritative_decode_failed source) when not storage ->
       let module D = Logseq_db_types.Authoritative_diagnostic in
       let detail =
         match D.decode source with
         | Some detail -> D.message detail
         | None -> Alcotest.fail "late failure lost safe diagnostic"
       in
       let contains needle =
         let rec loop i =
           i + String.length needle <= String.length detail
           && (String.sub detail i (String.length needle) = needle || loop (i + 1))
         in
         loop 0
       in
       T.require
         (contains "stage=decode" && contains "transaction=3")
         "empty slots shifted the late failure transaction ordinal"
     | _ -> Alcotest.fail "empty-containing failure returned wrong outcome");
    if storage then sql "DROP TRIGGER fail_empty_checkpoint";
    let assert_unchanged database =
      let after, after_projection, after_updated = empty_batch_state database in
      T.require
        (Server_cursor.equal (sync_view_checkpoint before) (sync_view_checkpoint after)
         && sync_token_equal (sync_view_token before) (sync_view_token after))
        "failed batch advanced checkpoint/revision";
      T.require
        (Projection_revision.equal projection after_projection && updated = after_updated)
        "failed mixed batch exposed partial data";
      T.require (sync_view_submissions after = []) "failed batch changed outbox"
    in
    assert_unchanged database;
    Database.close database |> T.require_ok ~behavior:"close failed empty batch";
    assert_unchanged (open_database ()))
;;

let empty_authoritative_keeps_token_guards database =
  let before =
    Database.inspect_sync database |> T.require_ok ~behavior:"before empty guards"
  in
  let empty = empty_authoritative_batch [ "[]" ] in
  let stale, _ =
    Database.begin_authoritative database ~expected:(sync_view_token before) empty
    |> T.require_ok ~behavior:"prepare empty token conflict"
  in
  ignore
    (commit_plain_authoritative
       database
       ~cursor:(server_cursor 1)
       empty_batch_update_wire
       "advance competing commit");
  (match
     Database.begin_authoritative database ~expected:(sync_view_token before) empty
   with
   | Error Authoritative_sync_token_conflict -> ()
   | _ -> Alcotest.fail "empty payload bypassed begin token guard");
  (match Database.apply_authoritative database stale ~decrypted:None with
   | Error Authoritative_commit_token_conflict -> ()
   | _ -> Alcotest.fail "empty payload bypassed commit token guard");
  let after, _, updated = empty_batch_state database in
  T.require
    (Server_cursor.equal (sync_view_checkpoint after) (server_cursor 1)
     && updated = 1_704_067_200_123L)
    "stale empty preparation changed winning transaction"
;;

let empty_authoritative_keeps_invalid_input_rejection database =
  let before =
    Database.inspect_sync database
    |> T.require_ok ~behavior:"before invalid empty neighbours"
  in
  List.iter
    (fun wire ->
       match
         Database.begin_authoritative
           database
           ~expected:(sync_view_token before)
           (empty_authoritative_batch [ wire ])
       with
       | Error (Authoritative_decode_failed _) -> ()
       | _ -> Alcotest.fail "empty support accepted malformed transaction")
    [ "["; "null"; "{}"; "[42]" ];
  (match
     authoritative_batch
       ~maximum_count:16
       ~maximum_bytes:4096
       ~transactions:[]
       ~through:(server_cursor 0)
       ~checksum:None
   with
   | Error Authoritative_batch_empty -> ()
   | _ -> Alcotest.fail "empty outer batch accepted");
  let after =
    Database.inspect_sync database
    |> T.require_ok ~behavior:"after invalid empty neighbours"
  in
  T.require
    (sync_token_equal (sync_view_token before) (sync_view_token after))
    "invalid input changed revision"
;;

let revision_codecs_reject_unknown_versions () =
  T.require
    (Result.is_error (Generation.of_string "generation:v0:1")
     && Result.is_error (Projection_revision.of_string "projection:v0:1")
     && Result.is_error (Block_state_revision.of_string "block-state:v0:1")
     && Result.is_error (Page_state_revision.of_string "page-state:v0:1")
     && Result.is_error (Scope_revision.of_string "scope:v0:1"))
    "a cross-process revision accepted an unknown codec version"
;;

let encoded_transaction_enforces_byte_bound () =
  match encoded_transaction_of_string ~maximum_bytes:3 "four" with
  | Error Authoritative_transaction_too_large -> ()
  | Error _ -> Alcotest.fail "oversized transaction returned the wrong input error"
  | Ok _ -> Alcotest.fail "oversized encoded transaction was accepted"
;;

let opaque_sync_values_have_validated_constructors () =
  (match sync_token_of_string "sync-token:v0:1" with
   | Error _ -> ()
   | Ok _ -> Alcotest.fail "sync token accepted an unknown version");
  let token =
    sync_token_of_string "sync-token:v1:1"
    |> T.require_ok ~behavior:"construct sync token"
  in
  T.require
    (String.equal (sync_token_to_string token) "sync-token:v1:1")
    "sync token changed during round trip";
  let fingerprint =
    Mutation_fingerprint.of_string
      "mutation-fingerprint:v1:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
    |> T.require_ok ~behavior:"construct mutation fingerprint"
  in
  (match
     submission_wire
       ~maximum_bytes:3
       ~mutation_id:T.block_uuid
       ~operation:Save_block_operation
       ~protected_transaction:"four"
   with
   | Error _ -> ()
   | Ok _ -> Alcotest.fail "oversized protected transaction was accepted");
  match
    remote_won_proof
      ~reason:Proven_unexecuted
      ~batch_id:None
      ~t_before:None
      ~rejection_through:None
      ~earliest_conflict_cursor:None
      ~operation:Delete_blocks_operation
      ~digest:fingerprint
  with
  | Error _ -> ()
  | Ok _ -> Alcotest.fail "unexecuted proof omitted its server-order evidence"
;;

let authoritative_batch_requires_strict_cursor_order () =
  let transaction = encoded "tx" in
  let repeated = server_cursor 1 in
  let transactions =
    [ authoritative_transaction ~cursor:repeated ~transaction
    ; authoritative_transaction ~cursor:repeated ~transaction
    ]
  in
  match
    authoritative_batch
      ~maximum_count:16
      ~maximum_bytes:1_024
      ~transactions
      ~through:repeated
      ~checksum:(Some (checksum "0000000000000000"))
  with
  | Error Authoritative_cursor_not_strictly_ordered -> ()
  | Error _ -> Alcotest.fail "unordered batch returned the wrong input error"
  | Ok _ -> Alcotest.fail "authoritative batch accepted repeated cursors"
;;

let authoritative_batch_requires_through_match () =
  let transaction = encoded "tx" in
  let transactions =
    [ authoritative_transaction ~cursor:(server_cursor 1) ~transaction ]
  in
  match
    authoritative_batch
      ~maximum_count:16
      ~maximum_bytes:1_024
      ~transactions
      ~through:(server_cursor 2)
      ~checksum:None
  with
  | Error Authoritative_through_mismatch -> ()
  | Error _ -> Alcotest.fail "through mismatch returned the wrong input error"
  | Ok _ -> Alcotest.fail "authoritative batch accepted mismatched through cursor"
;;

let empty_sync_view_has_checkpoint_and_no_submissions database =
  let behavior = "empty sync view" in
  let view = Database.inspect_sync database |> T.require_ok ~behavior in
  T.require
    (sync_view_submissions view = [])
    "empty durable outbox exposed submission descriptors";
  ignore (sync_view_checkpoint view);
  ignore (sync_view_token view)
;;

let empty_submission_group_fails_before_durability database =
  let behavior = "empty submission group fails before durability" in
  let before = Database.inspect_sync database |> T.require_ok ~behavior in
  match
    Database.begin_outbox_transition
      database
      ~expected:(sync_view_token before)
      (Submit_group [])
  with
  | Error (Outbox_transition_invalid _) ->
    let after = Database.inspect_sync database |> T.require_ok ~behavior in
    T.require
      (sync_token_equal (sync_view_token before) (sync_view_token after))
      "failed empty submission changed the sync token"
  | Error _ -> Alcotest.fail "empty submission returned the wrong typed error"
  | Ok _ -> Alcotest.fail "empty submission group was prepared"
;;

let outbox_crypto_results_are_validated_before_application database =
  let behavior = "outbox crypto results are validated before application" in
  let first_id = T.mutation_uuid 200 in
  let second_id = T.mutation_uuid 201 in
  let commit mutation =
    match
      T.commit_mutation
        database
        ~expected:(T.insert_precondition database ~parent:T.page_uuid ~behavior)
        mutation
        ~behavior
    with
    | Local_committed _ -> ()
    | Local_existing _ -> Alcotest.fail "fresh crypto fixture mutation already existed"
  in
  commit (T.insert_blocks ~ordinal:200 ());
  commit (T.insert_blocks ~ordinal:201 ~uuid:T.child_uuid ());
  let view = Database.inspect_sync database |> T.require_ok ~behavior in
  match
    Database.begin_outbox_transition
      database
      ~expected:(sync_view_token view)
      (Submit_group [ first_id; second_id ])
  with
  | Error _ -> Alcotest.fail "eligible two-member group was not prepared"
  | Ok (_prepared, None) ->
    Alcotest.fail "submission preparation omitted protection request"
  | Ok (prepared, Some request) ->
    let plaintexts = Database.protection_plaintexts request in
    List.iter
      (fun (name, expected_error, malformed) ->
         match
           Database.apply_outbox_transition
             database
             prepared
             ~encrypted:(Some (request, malformed))
         with
         | Error (Outbox_crypto_error actual_error)
           when T.crypto_result_error_equal expected_error actual_error -> ()
         | Error _ -> Alcotest.failf "%s crypto response returned the wrong error" name
         | Ok _ -> Alcotest.failf "%s crypto response was accepted" name)
      (T.malformed_crypto_results ~maximum_value_bytes:(4 * 1_024 * 1_024) plaintexts);
    let foreign_request =
      match
        Database.begin_outbox_transition
          database
          ~expected:(sync_view_token view)
          (Submit_group [ first_id; second_id ])
        |> T.require_ok ~behavior
      with
      | _, Some request -> request
      | _, None -> Alcotest.fail "foreign preparation omitted protection request"
    in
    (match
       Database.apply_outbox_transition
         database
         prepared
         ~encrypted:
           (Some (foreign_request, Database.protection_plaintexts foreign_request))
     with
     | Error Outbox_crypto_unexpected -> ()
     | Error _ -> Alcotest.fail "foreign crypto request returned the wrong error"
     | Ok _ -> Alcotest.fail "foreign crypto request was accepted");
    ignore
      (T.commit_mutation
         database
         ~expected:(T.insert_precondition database ~parent:T.page_uuid ~behavior)
         (T.insert_blocks ~ordinal:202 ~uuid:T.missing_block_uuid ())
         ~behavior);
    (match
       Database.apply_outbox_transition
         database
         prepared
         ~encrypted:(Some (request, plaintexts))
     with
     | Error (Outbox_crypto_error Crypto_result_stale) -> ()
     | Error _ -> Alcotest.fail "stale crypto response returned the wrong error"
     | Ok _ -> Alcotest.fail "stale crypto response was accepted")
;;

let commit_insert database ~ordinal ~uuid behavior =
  match
    T.commit_mutation
      database
      ~expected:(T.insert_precondition database ~parent:T.page_uuid ~behavior)
      (T.insert_blocks ~ordinal ~uuid ())
      ~behavior
  with
  | Local_committed commit -> commit
  | Local_existing _ -> Alcotest.fail "fresh outbox mutation already existed"
;;

let server_compatible_fractional_index key =
  let digits = "0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz" in
  let integer_length = function
    | 'a' .. 'z' as head -> Char.code head - Char.code 'a' + 2
    | 'A' .. 'Z' as head -> Char.code 'Z' - Char.code head + 2
    | _ -> 0
  in
  let length = String.length key in
  if length = 0
  then false
  else (
    let integer_length = integer_length key.[0] in
    integer_length > 0
    && integer_length <= length
    && (not (String.equal key ("A" ^ String.make 26 digits.[0])))
    && (length = integer_length || not (Char.equal key.[length - 1] digits.[0]))
    && String.for_all
         (fun character -> Option.is_some (String.index_opt digits character))
         (String.sub key 1 (length - 1)))
;;

let block_precondition database block behavior =
  let snapshot = Database.current_snapshot database |> T.require_ok ~behavior in
  Fun.protect
    ~finally:(fun () -> Database.release_snapshot snapshot)
    (fun () ->
       let revision =
         match Database.get_outline_blocks snapshot [ block ] |> T.require_ok ~behavior with
         | [ Present_block { revision; _ } ] | [ Missing_block { revision; _ } ] ->
           revision
         | _ -> Alcotest.fail "block precondition returned the wrong cardinality"
       in
       Database.write_precondition ~blocks:[ block, revision ] ~pages:[] ~scopes:[]
       |> T.require_ok ~behavior)
;;

let queued_local_commit_is_queryable database =
  let behavior = "queued local mutation is queryable" in
  let commit = commit_insert database ~ordinal:210 ~uuid:T.block_uuid behavior in
  let view = Database.inspect_sync database |> T.require_ok ~behavior in
  match sync_view_submissions view with
  | [ descriptor ] ->
    T.require
      (Logseq_db_types.Graph_types.Uuid.equal descriptor.mutation_id commit.mutation_id)
      "sync view returned the wrong mutation";
    T.require (descriptor.state = Queued) "fresh local mutation is not Queued";
    T.require (descriptor.attempt_count = 0) "fresh mutation has a transport attempt";
    T.require (descriptor.plaintext_bytes > 0) "fresh mutation has no canonical plaintext"
  | _ -> Alcotest.fail "sync view did not expose exactly one queued mutation"
;;

let authoritative_writer_recovery scenario () =
  with_empty_authoritative_storage (fun path _open_database database ->
    let behavior = "recover authoritative writer on the attached mirror" in
    let sql command =
      let db = Sqlite3.db_open ~mode:`NO_CREATE path in
      Fun.protect
        ~finally:(fun () -> ignore (Sqlite3.db_close db))
        (fun () -> Sqlite3.Rc.check (Sqlite3.exec db command))
    in
    if scenario = `Outbox_record_changed then
      ignore (commit_insert database ~ordinal:299 ~uuid:T.block_uuid behavior);
    let before = Database.current_snapshot database |> T.require_ok ~behavior in
    Fun.protect ~finally:(fun () -> Database.release_snapshot before) (fun () ->
      let original_version = Database.snapshot_version before in
      let batch = empty_authoritative_batch [ empty_batch_update_wire ] in
      let apply () =
        let sync = Database.inspect_sync database |> T.require_ok ~behavior in
        let prepared, _ =
          Database.begin_authoritative database ~expected:(sync_view_token sync) batch
          |> T.require_ok ~behavior
        in
        Database.apply_authoritative database prepared ~decrypted:None
      in
      (* RAISE(ROLLBACK) ends the transaction before the storage adapter can
         confirm rollback by issuing ROLLBACK itself. *)
      let action = if scenario = `Unconfirmed_rollback then "ROLLBACK" else "ABORT" in
      sql ("CREATE TRIGGER fail_checkpoint BEFORE UPDATE ON sync_meta BEGIN \
            SELECT RAISE(" ^ action ^ ", 'synthetic checkpoint failure'); END");
      let expect_persistence_failure = function
        | Error (Authoritative_commit_persistence_failed source) -> source
        | _ -> Alcotest.fail "expected authoritative persistence failure"
      in
      let first_failure = apply () |> expect_persistence_failure in
      sql "DROP TRIGGER fail_checkpoint";
      (match scenario with
       | `Checkpoint_changed -> sql "UPDATE sync_meta SET checksum = '0000000000000001'"
       | `Outbox_revision_changed -> sql "UPDATE sync_outbox_metadata SET revision = revision + 1"
       | `Outbox_record_changed -> sql "UPDATE sync_outbox SET record = record || ' '"
       | `Clean_rollback | `Unconfirmed_rollback -> ());
      (match scenario with
       | `Clean_rollback ->
         ignore (commit_insert database ~ordinal:300 ~uuid:T.block_uuid behavior);
         let commit =
           match apply () |> T.require_ok ~behavior with
           | Authoritative_applied commit -> commit
           | Authoritative_deferred _ -> Alcotest.fail "recovery deferred the write"
         in
         T.require (Generation.equal commit.generation original_version.generation)
           "writer replacement changed the graph generation";
         let _, _, updated = empty_batch_state database in
         T.require (updated = 1_704_067_200_123L) "recovered write did not apply"
       | `Unconfirmed_rollback ->
         T.require (apply () |> expect_persistence_failure = first_failure)
           "writer recovered without confirming rollback"
       | `Checkpoint_changed | `Outbox_revision_changed | `Outbox_record_changed ->
         let module D = Logseq_db_types.Failure_diagnostic in
         let reason =
           apply () |> expect_persistence_failure |> D.decode |> Option.map D.reason
         in
         T.require (reason = Some "storageRecoveryStateMismatch")
           "writer did not report a changed durable sync state");
      match Database.get_outline_blocks before [ T.authoritative_block_uuid ] |> T.require_ok ~behavior with
      | [ Present_block { value; _ } ] ->
        T.require (value.block.updated_at_ms <> 1_704_067_200_123L)
          "snapshot did not retain the original block"
      | _ -> Alcotest.fail "snapshot lost the original block"))
;;

let local_submission_uses_normalized_transaction database =
  let behavior = "local submission uses a normalized transaction" in
  let commit = commit_insert database ~ordinal:211 ~uuid:T.block_uuid behavior in
  let view = Database.inspect_sync database |> T.require_ok ~behavior in
  let prepared, request =
    match
      Database.begin_outbox_transition
        database
        ~expected:(sync_view_token view)
        (Submit_group [ commit.mutation_id ])
      |> T.require_ok ~behavior
    with
    | prepared, Some request -> prepared, request
    | _ -> Alcotest.fail "submission preparation omitted its protection request"
  in
  let module Transit = Transit_core.Json in
  let module Codec = Transit_native.Transit.Json in
  let plaintexts = Database.protection_plaintexts request in
  match plaintexts with
  | [ (item, plaintext) ] ->
    T.require
      (Codec.of_string plaintext = Transit.String "Inserted")
      "submission encryption input was not the inserted block title";
    let envelope =
      Codec.to_string (Transit.Array [ Transit.Binary "iv"; Transit.Binary "ciphertext" ])
    in
    let committed =
      Database.apply_outbox_transition
        database
        prepared
        ~encrypted:(Some (request, [ item, envelope ]))
      |> T.require_ok ~behavior
    in
    let wire =
      committed.submission_batch
      |> Option.get
      |> submission_batch_wires
      |> List.hd
      |> submission_wire_protected_transaction
      |> Codec.of_string
    in
    (match wire with
     | Transit.Array operations ->
       T.require (List.length operations >= 5) "normalized insert wire omitted facts";
       T.require
         (List.exists
            (function
              | Transit.Array [ Keyword "db/add"; _; Keyword "block/uuid"; Uuid value ] ->
                String.equal value (Graph.Uuid.to_string T.block_uuid)
              | _ -> false)
            operations)
         "normalized insert wire omitted block/uuid";
       T.require
         (List.exists
            (function
              | Transit.Array [ Keyword "db/add"; _; Keyword "block/title"; String value ]
                -> String.equal value envelope
              | _ -> false)
            operations)
         "normalized insert wire did not embed the protected title envelope";
       T.require
         (not
            (List.exists
               (function
                 | Transit.Array
                     [ Keyword ("db/add" | "db/retract"); _; Keyword "block/tx-id"; _ ] ->
                   true
                 | _ -> false)
               operations))
         "normalized insert wire leaked the local block/tx-id";
       let has_current_tx_metadata =
         List.exists
           (function
             | Transit.Array [ Keyword "db/add"; Keyword "db/current-tx"; Keyword _; _ ]
               -> true
             | _ -> false)
           operations
       in
       T.require
         (not has_current_tx_metadata)
         "normalized insert wire embedded unsupported db/current-tx metadata"
     | _ -> Alcotest.fail "submission wire was not a normalized transaction array")
  | _ -> Alcotest.fail "insert submission did not expose exactly one protected title"
;;

let prepare_submit database ids behavior =
  let view = Database.inspect_sync database |> T.require_ok ~behavior in
  match
    Database.begin_outbox_transition
      database
      ~expected:(sync_view_token view)
      (Submit_group ids)
    |> T.require_ok ~behavior
  with
  | prepared, Some request -> prepared, request, view
  | _ -> Alcotest.fail "submission preparation omitted its protection request"
;;

let protect request behavior =
  let encrypted =
    Database.protection_plaintexts request
    |> List.map (fun (item, plaintext) -> item, "encrypted:" ^ plaintext)
  in
  ignore behavior;
  request, encrypted
;;

let with_unavailable_outbox path run =
  let hidden_path = path ^ ".unavailable" in
  Unix.rename path hidden_path;
  Fun.protect ~finally:(fun () -> Unix.rename hidden_path path) run
;;

let outbox_open_failure_is_atomic () =
  let behavior = "outbox SQLite open failure" in
  with_empty_authoritative_storage (fun path _open_database database ->
    let local = commit_insert database ~ordinal:210 ~uuid:T.block_uuid behavior in
    let prepared, request, before = prepare_submit database [ local.mutation_id ] behavior in
    let encrypted = Some (protect request behavior) in
    let failed =
      with_unavailable_outbox path (fun () ->
        Database.apply_outbox_transition database prepared ~encrypted)
    in
    (match failed with
     | Error (Outbox_commit_persistence_failed _) -> ()
     | _ -> Alcotest.fail "expected an outbox persistence failure");
    let after = Database.inspect_sync database |> T.require_ok ~behavior in
    T.require
      (sync_token_equal (sync_view_token before) (sync_view_token after)
       && sync_view_submissions before = sync_view_submissions after)
      "failed SQLite open changed the outbox or its sync token";
    (match Database.apply_outbox_transition database prepared ~encrypted with
     | Error Outbox_preparation_consumed -> ()
     | _ -> Alcotest.fail "failed write left its original preparation usable");
    let retry, request, _ = prepare_submit database [ local.mutation_id ] behavior in
    let committed =
      Database.apply_outbox_transition
        database
        retry
        ~encrypted:(Some (protect request behavior))
      |> T.require_ok ~behavior
    in
    T.require (Option.is_some committed.submission_batch) "fresh preparation could not submit")
;;

let local_submission_uses_server_compatible_fractional_indices database =
  let behavior = "local submission uses server-compatible fractional indices" in
  let simple =
    List.init 9 (fun index ->
      commit_insert
        database
        ~ordinal:(500 + index)
        ~uuid:(T.uuid (Printf.sprintf "51000000-0000-4000-8000-%012d" index))
        behavior)
  in
  let tree : block_tree =
    { uuid = T.uuid "51000000-0000-4000-8000-000000000010"
    ; title = "Root with children"
    ; children =
        [ { uuid = T.uuid "51000000-0000-4000-8000-000000000011"
          ; title = "First child"
          ; children = []
          }
        ; { uuid = T.uuid "51000000-0000-4000-8000-000000000012"
          ; title = "Second child"
          ; children = []
          }
        ]
    }
  in
  let final =
    match
      T.commit_mutation
        database
        ~expected:(T.insert_precondition database ~parent:T.page_uuid ~behavior)
        (Insert_blocks
           { mutation_id = T.mutation_uuid 509; parent = T.page_uuid; tree; initial_task_status = None ; asset = None })
        ~behavior
    with
    | Local_committed commit -> commit
    | Local_existing _ -> Alcotest.fail "fresh tree insert already existed"
  in
  let commits = simple @ [ final ] in
  let prepared, request, _ =
    prepare_submit
      database
      (List.map (fun (commit : local_commit) -> commit.mutation_id) commits)
      behavior
  in
  let protected_values = protect request behavior in
  let batch =
    Database.apply_outbox_transition database prepared ~encrypted:(Some protected_values)
    |> T.require_ok ~behavior
    |> fun commit -> Option.get commit.submission_batch
  in
  let module Transit = Transit_core.Json in
  let module Codec = Transit_native.Transit.Json in
  let orders =
    submission_batch_wires batch
    |> List.concat_map (fun wire ->
      match Codec.of_string (submission_wire_protected_transaction wire) with
      | Transit.Array operations ->
        List.filter_map
          (function
            | Transit.Array
                [ Transit.Keyword "db/add"
                ; _
                ; Transit.Keyword "block/order"
                ; Transit.String order
                ] -> Some order
            | _ -> None)
          operations
      | _ -> Alcotest.fail "submitted insertion was not a Transit array")
  in
  T.require (List.length orders = 12) "submitted tree omitted generated order values";
  T.require
    (List.for_all server_compatible_fractional_index orders)
    "submitted insertion emitted an invalid fractional index"
;;

let fake_decrypted_plaintext ~message ciphertext =
  let prefix = "encrypted:" in
  let module Transit = Transit_core.Json in
  let module Codec = Transit_native.Transit.Json in
  T.require (String.starts_with ~prefix ciphertext) message;
  let encoded =
    String.sub
      ciphertext
      (String.length prefix)
      (String.length ciphertext - String.length prefix)
  in
  match Codec.of_string encoded with
  | Transit.String plaintext -> plaintext
  | _ -> Alcotest.fail "fake decrypted value was not a Transit string"
;;

let atomic_submit_and_retry_are_byte_identical ?(advance = false) database =
  let behavior = "atomic submission and byte-identical retry" in
  let first = commit_insert database ~ordinal:220 ~uuid:T.block_uuid behavior in
  let second = commit_insert database ~ordinal:221 ~uuid:T.child_uuid behavior in
  let prepared, request, _view =
    prepare_submit database [ first.mutation_id; second.mutation_id ] behavior
  in
  let protected_values = protect request behavior in
  let committed =
    Database.apply_outbox_transition database prepared ~encrypted:(Some protected_values)
    |> T.require_ok ~behavior
  in
  T.require
    (Projection_revision.equal
       committed.before_projection_revision
       committed.after_projection_revision)
    "transport-only submit advanced the projection";
  let batch = Option.get committed.submission_batch in
  let original_wires = submission_batch_wires batch in
  if advance
  then
    ignore
      (commit_plain_authoritative
         database
         ~cursor:(server_cursor 1)
         (let module Json = Transit_core.Json in
          Json.Array
            [ Json.Array
                [ Json.Keyword "db/add"
                ; Json.Array
                    [ Json.Keyword "block/uuid"
                    ; Json.Uuid
                        (Logseq_db_types.Graph_types.Uuid.to_string
                           T.authoritative_block_uuid)
                    ]
                ; Json.Keyword "block/updated-at"
                ; Json.Int 1_704_067_200_456
                ]
            ]
          |> Transit_native.Transit.Json.to_string
               ~mode:Transit_native.Transit.Json.Verbose)
         behavior);
  let before_snapshot = Database.current_snapshot database |> T.require_ok ~behavior in
  let before_version = Database.snapshot_version before_snapshot in
  Database.release_snapshot before_snapshot;
  let view = Database.inspect_sync database |> T.require_ok ~behavior in
  let retry, crypto =
    Database.begin_outbox_transition
      database
      ~expected:(sync_view_token view)
      (Retry_group (submission_batch_id batch))
    |> T.require_ok ~behavior
  in
  T.require (Option.is_none crypto) "retry unexpectedly requested protection";
  let retry_commit =
    Database.apply_outbox_transition database retry ~encrypted:None
    |> T.require_ok ~behavior
  in
  let retried_wires =
    retry_commit.submission_batch |> Option.get |> submission_batch_wires
  in
  let retried = Option.get retry_commit.submission_batch in
  T.require
    (Server_cursor.equal
       (submission_batch_t_before batch)
       (submission_batch_t_before retried))
    "retry changed the frozen conditional submission baseline";
  T.require
    (Submission_batch_id.equal (submission_batch_id batch) (submission_batch_id retried)
     && List.map submission_wire_mutation_id original_wires
        = List.map submission_wire_mutation_id retried_wires)
    "retry changed the batch identity or member order";
  T.require
    (List.map submission_wire_protected_transaction original_wires
     = List.map submission_wire_protected_transaction retried_wires)
    "retry changed protected bytes";
  let after_snapshot = Database.current_snapshot database |> T.require_ok ~behavior in
  let after_version = Database.snapshot_version after_snapshot in
  Database.release_snapshot after_snapshot;
  T.require
    (Projection_revision.equal
       before_version.projection_revision
       after_version.projection_revision)
    "transport-only submit/retry changed public snapshot revision"
;;

let submission_rejects_unfrozen_queued_dependency database =
  let behavior = "submission rejects an unfrozen queued dependency" in
  ignore (commit_insert database ~ordinal:222 ~uuid:T.block_uuid behavior);
  let dependent =
    match
      T.commit_mutation
        database
        ~expected:(block_precondition database T.block_uuid behavior)
        (Types.Save_block
           { mutation_id = T.mutation_uuid 223
           ; block = T.block_uuid
           ; title = "Depends on queued insert"
           })
        ~behavior
    with
    | Local_committed commit -> commit
    | Local_existing _ -> Alcotest.fail "fresh dependent mutation already existed"
  in
  let view = Database.inspect_sync database |> T.require_ok ~behavior in
  match
    Database.begin_outbox_transition
      database
      ~expected:(sync_view_token view)
      (Submit_group [ dependent.mutation_id ])
  with
  | Error (Outbox_dependency_ineligible mutation_id)
    when Graph.Uuid.equal mutation_id dependent.mutation_id -> ()
  | Error _ -> Alcotest.fail "unfrozen dependency returned the wrong error"
  | Ok _ -> Alcotest.fail "dependent mutation submitted ahead of its queued owner"
;;

let submission_rejects_reordered_members database =
  let behavior = "submission rejects reordered members" in
  let first = commit_insert database ~ordinal:224 ~uuid:T.block_uuid behavior in
  let second = commit_insert database ~ordinal:225 ~uuid:T.child_uuid behavior in
  let view = Database.inspect_sync database |> T.require_ok ~behavior in
  match
    Database.begin_outbox_transition
      database
      ~expected:(sync_view_token view)
      (Submit_group [ second.mutation_id; first.mutation_id ])
  with
  | Error (Outbox_transition_invalid _) -> ()
  | Error _ -> Alcotest.fail "reordered submission returned the wrong error"
  | Ok _ -> Alcotest.fail "reordered submission members were accepted"
;;

let stale_sync_token_fails_without_state_change database =
  let behavior = "stale sync token fails atomically" in
  let initial = Database.inspect_sync database |> T.require_ok ~behavior in
  let commit = commit_insert database ~ordinal:230 ~uuid:T.block_uuid behavior in
  match
    Database.begin_outbox_transition
      database
      ~expected:(sync_view_token initial)
      (Submit_group [ commit.mutation_id ])
  with
  | Error Outbox_sync_token_conflict ->
    let current = Database.inspect_sync database |> T.require_ok ~behavior in
    (match sync_view_submissions current with
     | [ descriptor ] when descriptor.state = Queued -> ()
     | _ -> Alcotest.fail "token conflict changed queued state")
  | Error _ -> Alcotest.fail "stale token returned the wrong error"
  | Ok _ -> Alcotest.fail "stale token prepared a transition"
;;

let delete_submission_requires_singleton database =
  let behavior = "delete submission requires singleton" in
  ignore (commit_insert database ~ordinal:240 ~uuid:T.block_uuid behavior);
  let expected = T.delete_precondition database ~block:T.block_uuid ~behavior in
  let delete =
    match
      T.commit_mutation database ~expected (T.delete_blocks ~ordinal:241 ()) ~behavior
    with
    | Local_committed commit -> commit
    | Local_existing _ -> Alcotest.fail "fresh delete already existed"
  in
  let view = Database.inspect_sync database |> T.require_ok ~behavior in
  let ids =
    sync_view_submissions view |> List.map (fun descriptor -> descriptor.mutation_id)
  in
  T.require
    (List.exists (Logseq_db_types.Graph_types.Uuid.equal delete.mutation_id) ids)
    "delete is absent from outbox";
  match
    Database.begin_outbox_transition
      database
      ~expected:(sync_view_token view)
      (Submit_group ids)
  with
  | Error Outbox_delete_requires_singleton -> ()
  | Error _ -> Alcotest.fail "multi-member delete returned the wrong error"
  | Ok _ -> Alcotest.fail "delete was accepted in a multi-member group"
;;

let delete_submission_freezes_complete_wire_footprint database =
  let behavior = "delete submission freezes its complete wire footprint" in
  let expected =
    T.delete_precondition database ~block:T.authoritative_block_uuid ~behavior
  in
  let mutation =
    Types.Delete_blocks
      { mutation_id = T.mutation_uuid 242; root = T.authoritative_block_uuid }
  in
  let commit =
    match T.commit_mutation database ~expected mutation ~behavior with
    | Local_committed commit -> commit
    | Local_existing _ -> Alcotest.fail "fresh delete already existed"
  in
  let prepared, request, _ = prepare_submit database [ commit.mutation_id ] behavior in
  let protected_values = protect request behavior in
  let batch =
    Database.apply_outbox_transition database prepared ~encrypted:(Some protected_values)
    |> T.require_ok ~behavior
    |> fun committed -> Option.get committed.submission_batch
  in
  let module Transit = Transit_core.Json in
  let module Codec = Transit_native.Transit.Json in
  let operations =
    batch
    |> submission_batch_wires
    |> List.hd
    |> submission_wire_protected_transaction
    |> Codec.of_string
    |> function
    | Transit.Array operations -> operations
    | _ -> Alcotest.fail "delete wire is not a transaction array"
  in
  let lookup uuid =
    Transit.Array
      [ Transit.Keyword "block/uuid"; Transit.Uuid (Graph.Uuid.to_string uuid) ]
  in
  T.require
    (List.exists
       (function
         | Transit.Array [ Keyword "db/retractEntity"; entity ] ->
           entity = lookup T.authoritative_block_uuid
         | _ -> false)
       operations)
    "delete wire omitted its frozen subtree frontier";
  T.require
    (List.exists
       (function
         | Transit.Array
             [ Keyword "db.fn/retractAttribute"; entity; Keyword "block/refs" ] ->
           entity = lookup T.reference_source_uuid
         | _ -> false)
       operations)
    "delete wire omitted its frozen incoming-reference rewrite"
;;

let admission_charges_plaintext_and_protected_bytes database =
  let behavior = "admission charges materialized outbox bytes" in
  let commit = commit_insert database ~ordinal:250 ~uuid:T.block_uuid behavior in
  let queued = Database.inspect_admission database |> T.require_ok ~behavior in
  T.require (queued.active_records = 1) "queued mutation was not charged as one record";
  T.require (queued.active_bytes > 0) "queued plaintext bytes were not charged";
  T.require (queued.protected_wire_bytes = 0) "queued mutation charged protected bytes";
  let prepared, request, _view =
    prepare_submit database [ commit.mutation_id ] behavior
  in
  let protected_values = protect request behavior in
  Database.apply_outbox_transition database prepared ~encrypted:(Some protected_values)
  |> T.require_ok ~behavior
  |> ignore;
  let submitted = Database.inspect_admission database |> T.require_ok ~behavior in
  T.require
    (submitted.protected_wire_bytes > 0)
    "submitted protected bytes were not charged"
;;

let dependency_shadow_is_admitted_at_first_submission () =
  let behavior = "dependency shadow is admitted at first submission" in
  let limits =
    { Types.response_budget_bytes = 4 * 1_024 * 1_024
    ; outbox_max_records = 4_096
    ; outbox_max_bytes = 16 * 1_024
    ; change_max_items = 4_096
    ; change_max_bytes = 4 * 1_024 * 1_024
    ; dispatcher_capacity = 32
    ; wire_batch_max_bytes = 16 * 1_024
    }
  in
  T.with_database_using_limits ~behavior limits (fun database ->
    let module Transit = Transit_core.Json in
    let module Codec = Transit_native.Transit.Json in
    let remote_order = String.make 16_200 'r' in
    let wire =
      Codec.to_string
        ~mode:Codec.Verbose
        (Transit.Array
           [ Transit.Array
               [ Transit.Keyword "db/add"
               ; Transit.Array
                   [ Transit.Keyword "block/uuid"
                   ; Transit.Uuid (Graph.Uuid.to_string T.authoritative_block_uuid)
                   ]
               ; Transit.Keyword "block/order"
               ; Transit.String remote_order
               ]
           ])
    in
    let transaction = encoded ~maximum_bytes:(16 * 1_024) wire in
    let cursor = server_cursor 1 in
    let batch =
      authoritative_batch
        ~maximum_count:16
        ~maximum_bytes:(16 * 1_024)
        ~transactions:[ authoritative_transaction ~cursor ~transaction ]
        ~through:cursor
        ~checksum:None
      |> T.require_ok ~behavior
    in
    let sync = Database.inspect_sync database |> T.require_ok ~behavior in
    let prepared, crypto =
      Database.begin_authoritative database ~expected:(sync_view_token sync) batch
      |> T.require_ok ~behavior
    in
    T.require (Option.is_none crypto) "plaintext order update requested crypto";
    let application =
      match Database.apply_authoritative database prepared ~decrypted:None with
      | Ok application -> application
      | Error (Authoritative_decode_failed message) ->
        Alcotest.failf "large order decode failed: %s" message
      | Error (Authoritative_integrity_failure message) ->
        Alcotest.failf "large order integrity failed: %s" message
      | Error _ -> Alcotest.fail "large order update returned an unexpected error"
    in
    (match application with
     | Authoritative_applied _ -> ()
     | Authoritative_deferred _ -> Alcotest.fail "ordinary order update was deferred");
    let mutation =
      Types.Save_block
        { mutation_id = T.mutation_uuid 251
        ; block = T.authoritative_block_uuid
        ; title = "Small local title"
        }
    in
    let local =
      match
        T.commit_mutation
          database
          ~expected:
            (T.delete_precondition database ~block:T.authoritative_block_uuid ~behavior)
          mutation
          ~behavior
      with
      | Local_committed commit -> commit
      | Local_existing _ -> Alcotest.fail "fresh save already existed"
    in
    let view = Database.inspect_sync database |> T.require_ok ~behavior in
    let preparation, request =
      Database.begin_outbox_transition
        database
        ~expected:(sync_view_token view)
        (Submit_group [ local.mutation_id ])
      |> T.require_ok ~behavior
    in
    let request = Option.get request in
    let protected_values = protect request behavior in
    match
      Database.apply_outbox_transition
        database
        preparation
        ~encrypted:(Some protected_values)
    with
    | Error Outbox_limit_exceeded -> ()
    | Error _ -> Alcotest.fail "dependency-shadow admission returned the wrong error"
    | Ok _ -> Alcotest.fail "oversized dependency shadow was durably submitted")
;;

let submit_one database (commit : local_commit) behavior =
  let prepared, request, _view =
    prepare_submit database [ commit.mutation_id ] behavior
  in
  let protected_values = protect request behavior in
  let committed =
    Database.apply_outbox_transition database prepared ~encrypted:(Some protected_values)
    |> T.require_ok ~behavior
  in
  Option.get committed.submission_batch
;;

let submitted_transaction batch =
  batch |> submission_batch_wires |> List.hd |> submission_wire_protected_transaction
;;

let server_normalized_transaction ~mutation_id ~operation transaction =
  ignore mutation_id;
  ignore operation;
  let module Transit = Transit_core.Json in
  let module Codec = Transit_native.Transit.Json in
  let canonical_temp = function
    | Transit.String value
      when String.starts_with ~prefix:"overlay-insert:" value
           || String.starts_with ~prefix:"overlay-page:" value ->
      Transit.String
        (String.sub
           value
           (String.index value ':' + 1)
           (String.length value - String.index value ':' - 1))
    | value -> value
  in
  let normalize = function
    | Transit.Array
        [ (Transit.Keyword ("db/add" | "db/retract") as operation)
        ; entity
        ; (Transit.Keyword attribute as encoded_attribute)
        ; value
        ] ->
      let value =
        if String.equal attribute "block/parent" || String.equal attribute "block/page"
        then canonical_temp value
        else value
      in
      Transit.Array
        [ operation; canonical_temp entity; encoded_attribute; value; Transit.Int 1 ]
    | operation -> operation
  in
  match Codec.of_string transaction with
  | Transit.Array operations ->
    Codec.to_string ~mode:Codec.Verbose (Transit.Array (List.map normalize operations))
  | _ -> Alcotest.fail "submitted transaction was not a Transit array"
;;

let server_transaction ~mutation_id ~operation batch =
  server_normalized_transaction ~mutation_id ~operation (submitted_transaction batch)
;;

let decrypt_submitted_request request behavior =
  let plaintexts =
    Database.unprotection_ciphertexts request
    |> List.map (fun (id, ciphertext) ->
      ( id
      , fake_decrypted_plaintext
          ~message:"submitted protected envelope changed"
          ciphertext ))
  in
  ignore behavior;
  request, plaintexts
;;

let reverse_transit_operations transaction =
  let module Transit = Transit_core.Json in
  let module Codec = Transit_native.Transit.Json in
  match Codec.of_string transaction with
  | Transit.Array operations ->
    Codec.to_string ~mode:Codec.Verbose (Transit.Array (List.rev operations))
  | _ -> Alcotest.fail "server transaction was not a Transit array"
;;

let atomic_append_submits_and_replays_complete_tree
      ?(reorder_wire = Fun.id) ~remote_day ~clear_follow_up ~reopen database =
  let behavior="atomic append submission and authoritative echo" in
  T.seed_task_statuses database;
  let module Uuid = Logseq_db_types.Graph_types.Uuid in
  let creator = T.mutation_uuid 7789 in
  let bot = T.mutation_uuid 7787 in
  let profile_title = "Existing creator" in
  if remote_day then (
    let module J = Transit_core.Json in
    let add = T.status_add (J.String "creator") in
    T.apply_test_transaction database ~cursor:2
      [ add "block/uuid" (J.Uuid (Uuid.to_string creator))
      ; add "block/title" (J.String profile_title)
      ; add "block/name" (J.String "existing creator")
      ]);
  if not remote_day then (
    let module J = Transit_core.Json in
    let page entity title uuid class_ident =
      let add = T.status_add (J.String entity) in
      [ add "block/uuid" (J.Uuid (Uuid.to_string uuid))
      ; add "block/title" (J.String title)
      ; add "block/name" (J.String (String.lowercase_ascii title))
      ; add "block/tags" (J.Keyword class_ident)
      ]
    in
    T.apply_test_transaction database ~cursor:2
      (page "bot-tag" "Bot" (T.mutation_uuid 7788) "logseq.class/Tag"
       @ page "bot-page" "Review" bot "logseq.class/Page"
       @ [ T.status_add (J.String "bot-page") "block/tags" (J.String "bot-tag") ]));
  let owner =
    `Assoc
      [ "graph", `String (Uuid.to_string T.graph_uuid)
      ; "origin", `String "https://sync.example.test"
      ; "user", `String (Uuid.to_string creator)
      ]
  in
  let namespace =
    Digestif.SHA256.digest_string (Yojson.Safe.to_string owner) |> Digestif.SHA256.to_hex
  in
  let page=T.mutation_uuid 7790 and root_uuid=T.mutation_uuid 7791 and child_uuid=T.mutation_uuid 7792 in
  let task = T.uuid "00000002-1282-1814-5700-000000000000" in
  let plain_uuid = T.mutation_uuid 7796 in
  let root_status = if remote_day then None else Some (T.status_uuid 2) in
  let child_status = if remote_day then None else Some (T.status_uuid 3) in
  let root:Types.append_node={uuid=root_uuid;title="Atomic wire root";task_status=root_status;
    bot_page=(if remote_day then None else Some bot);
    children=Rrbvec.of_list
      [{uuid=child_uuid;title="Atomic wire child";task_status=child_status;bot_page=None;children=Rrbvec.empty};
       {uuid=plain_uuid;title="Plain child";task_status=None;bot_page=None;children=Rrbvec.empty}]} in
  let check_bot_reference database ~cleared stage =
    let snapshot = Database.current_snapshot database |> T.require_ok ~behavior in
    Fun.protect ~finally:(fun () -> Database.release_snapshot snapshot) (fun () ->
      match Database.get_outline_blocks snapshot [root_uuid; child_uuid; plain_uuid]
            |> T.require_ok ~behavior with
      | [Present_block {value=root;_}; Present_block {value=child;_}; Present_block {value=plain;_}] ->
        let collapsed (value : Types.block_record) =
          match List.find_opt (fun (property : Logseq_db_types.Graph_types.property_summary) ->
            property.ident = "block/collapsed?") value.block.properties with
          | Some property -> property.values
          | None -> []
        in
        T.require (root.block.title = "[[" ^ Uuid.to_string bot ^ "]] Atomic wire root"
          && root.block.refs = [bot] && root.block.tags = [task]
          && collapsed root = [Logseq_db_types.Graph_types.Checkbox_value true]
          && child.block.refs = [] && plain.block.refs = []
          && collapsed child = [] && collapsed plain = []
          && child.block.tags = [task]
          && (if cleared then plain.block.tags = [] && plain.task_status = None
              else plain.block.tags = [task]
                && plain.task_status = Some (Types.Status_uuid T.builtin_todo_uuid)))
          "%s: Bot capture must retain its collapsed root, page reference, and task metadata" stage
      | _ -> Alcotest.fail (stage ^ ": capture nodes missing"))
  in
  let check_creators database stage =
    let snapshot = Database.current_snapshot database |> T.require_ok ~behavior in
    Fun.protect ~finally:(fun () -> Database.release_snapshot snapshot) (fun () ->
      let blocks = Database.get_outline_blocks snapshot [root_uuid; child_uuid; plain_uuid]
        |> T.require_ok ~behavior in
      T.require
        (List.for_all (function
          | Present_block { value; _ } ->
            let property =
              List.find_opt (fun (property : Logseq_db_types.Graph_types.property_summary) ->
                property.ident = "logseq.property/created-by-ref") value.block.properties
            in
            (match property with
             | Some property -> remote_day && property.values = [Entity_value creator]
             | None -> not remote_day)
          | Missing_block _ -> false) blocks)
        "%s: Capture must attribute blocks only when the account profile exists" stage;
      match Database.get_pages snapshot [creator] |> T.require_ok ~behavior with
      | [Present_page {value; _}] ->
        T.require (remote_day && value.page.title = profile_title)
          "%s: Capture created or changed a creator page" stage
      | [Missing_page _] -> T.require (not remote_day) "%s: creator page missing" stage
      | _ -> Alcotest.fail (stage ^ ": unexpected page lookup result"))
  in
  let mutation=Types.Append_journal{mutation_id=T.mutation_uuid 7793;page;title="2026-11-02";journal_day=20261102;root} in
  let expected=Database.write_precondition ~blocks:[] ~pages:[] ~scopes:[] |> T.require_ok ~behavior in
  let payload = Yojson.Safe.to_string (`Assoc ["owner", owner; "version", `Int 1]) in
  let intent=Database.persist_local_intent database ~namespace ~payload
    ~expected mutation |> T.require_ok ~behavior in
  let proof=Database.commit_local_intent database intent |> T.require_ok ~behavior in
  let local = Database.intent_commit_outcome proof in
  if not remote_day then check_bot_reference database ~cleared:false "local commit";
  check_creators database "local commit";
  let database = reopen database in
  if not remote_day then check_bot_reference database ~cleared:false "reopened queue";
  check_creators database "reopened queue";
  let mutation_ids =
    if clear_follow_up then (
      let mutation_id = T.mutation_uuid 7798 in
      let expected = T.delete_precondition database ~block:plain_uuid ~behavior in
      (match T.commit_mutation database ~expected ~behavior
               (Clear_task_status { mutation_id; block = plain_uuid }) with
       | Local_committed _ -> ()
       | _ -> Alcotest.fail "clearing the default TODO did not commit");
      [local.mutation_id; mutation_id])
    else [local.mutation_id]
  in
  let earlier_root_uuid = T.mutation_uuid 7797 and tail_root_uuid = T.mutation_uuid 7795 in
  let resolved_page=if not remote_day then page else (
    let module J=Transit_core.Json in
    let web=T.mutation_uuid 7794 in
    let page_entity=J.String "remote-web-day" in
    let add_page attribute value=T.status_add page_entity attribute value in
    let remote_root uuid title order =
      let add = T.status_add (J.String title) in
      [add "block/uuid" (J.Uuid (Logseq_db_types.Graph_types.Uuid.to_string uuid));
       add "block/title" (J.String title); add "block/parent" page_entity;
       add "block/page" page_entity; add "block/order" (J.String order);
       add "logseq.property/status" (T.status_lookup (T.status_uuid 2))] in
    T.apply_test_transaction database ~cursor:3
      ([add_page "block/uuid" (J.Uuid(Logseq_db_types.Graph_types.Uuid.to_string web));
        add_page "block/title" (J.String "Web day");add_page "block/name" (J.String "web-remote-day");
        add_page "block/journal-day" (J.Int 20261102)]
       @ remote_root earlier_root_uuid "Remote first entry" "a8"
       @ remote_root tail_root_uuid "Remote tail entry" "a9");
    let snapshot=Database.current_snapshot database |> T.require_ok ~behavior in
    Fun.protect ~finally:(fun()->Database.release_snapshot snapshot)(fun()->
      T.require(match Database.get_outline_blocks snapshot [root_uuid] |> T.require_ok ~behavior with
        |[Present_block{value;_}]->value.block.parent=web && String.compare value.block.order "a9">0
        |_->false) "queued append did not follow the Web day's existing tail");
    web) in
  let echo_cursor = if remote_day then 4 else 3 in
  let page_value ()=
    let snapshot=Database.current_snapshot database |> T.require_ok ~behavior in
    Fun.protect ~finally:(fun()->Database.release_snapshot snapshot)(fun()->
      match Database.get_pages snapshot [resolved_page] |> T.require_ok ~behavior with
      |[Present_page{value;_}]->value|_->Alcotest.fail "atomic page disappeared") in
  let before_submit=page_value() in
  let prepared, request, _ = prepare_submit database mutation_ids behavior in
  let submission =
    Database.apply_outbox_transition database prepared ~encrypted:(Some (protect request behavior))
    |> T.require_ok ~behavior
  in
  let submitted = Option.get submission.submission_batch in
  T.require(page_value()=before_submit) "transport submission changed complete append page DTO";
  let wires = submission_batch_wires submitted in
  T.require(List.length wires = List.length mutation_ids) "append split one atomic action into separate outbox transactions";
  let transactions = List.mapi (fun offset wire ->
    let transaction =
      server_normalized_transaction
        ~mutation_id:(submission_wire_mutation_id wire) ~operation:""
        (submission_wire_protected_transaction wire)
      |> reorder_wire
    in
    authoritative_transaction ~cursor:(server_cursor (echo_cursor + offset))
      ~transaction:(encoded ~maximum_bytes:65536 transaction)) wires in
  let through = server_cursor (echo_cursor + List.length wires - 1) in
  let barrier={through;checksum=checksum "1111111111111111"} in
  let sync=Database.inspect_sync database |> T.require_ok ~behavior in
  let prepared,crypto=Database.begin_outbox_transition database ~expected:(sync_view_token sync)
    (Accept_group{batch_id=submission_batch_id submitted;barrier}) |> T.require_ok ~behavior in
  T.require(crypto=None) "append acceptance requested extra crypto";
  ignore(Database.apply_outbox_transition database prepared ~encrypted:None |> T.require_ok ~behavior);
  let batch=authoritative_batch ~maximum_count:16 ~maximum_bytes:65536
    ~transactions ~through ~checksum:(Some barrier.checksum) |> T.require_ok ~behavior in
  let sync=Database.inspect_sync database |> T.require_ok ~behavior in
  let prepared,crypto=Database.begin_authoritative database ~expected:(sync_view_token sync)batch |> T.require_ok ~behavior in
  let decrypted=Option.map(fun request->decrypt_submitted_request request behavior)crypto in
  let settle () =
    match Database.apply_authoritative database prepared ~decrypted |> T.require_ok ~behavior with
    | Authoritative_applied _ -> ()
    | Authoritative_deferred _ -> Alcotest.fail "atomic append echo was deferred" in
  let with_snapshot use =
    let snapshot = Database.current_snapshot database |> T.require_ok ~behavior in
    Fun.protect ~finally:(fun () -> Database.release_snapshot snapshot) (fun () -> use snapshot) in
  if not remote_day then settle () else
    with_snapshot (fun before ->
      let read ?(limit=1) snapshot after = Database.get_timeline_roots_through_grandchildren snapshot
        ~page:resolved_page ~tags:[] ~statuses:[T.status_uuid 2] ~limit ~after in
      let first, next = read before None |> T.require_ok ~behavior in
      let ids = List.map (fun (item : Types.tree_member) -> item.block.block.uuid) in
      T.require (ids first = [earlier_root_uuid] && Option.is_some next)
        "accepted overlay must yield a real filtered continuation";
      let suffix = read ~limit:2 before next |> T.require_ok ~behavior in
      T.require (ids (fst suffix) = [tail_root_uuid] && snd suffix = None) "wrong overlay suffix";
      let version snapshot scope = Database.timeline_scope_version snapshot scope |> T.require_ok ~behavior in
      let roots snapshot = Database.get_timeline_roots snapshot ~page:resolved_page ~limit:3 ~after:None
        |> T.require_ok ~behavior in
      settle ();
      T.require (read ~limit:2 before next = Ok suffix) "settlement changed a retained snapshot";
      with_snapshot (fun after ->
        T.require (roots before = roots after) "settlement changed ordinary root DTOs";
        List.iter (fun scope ->
          T.require (Database.equal_timeline_scope_version (version before scope) (version after scope))
            "settlement changed an unrelated Timeline proof")
          [Database.Journal_index; Journal_root_membership; Page_roots resolved_page; Parent_children root_uuid];
        (match read after next with
         | Error Stale_read_cursor -> ()
         | _ -> Alcotest.fail "authoritative settlement accepted the overlay continuation");
        let fresh, next = read after None |> T.require_ok ~behavior in
        T.require (fresh = first && Option.is_some next && read ~limit:2 after next = Ok suffix)
          "fresh authoritative prefix and continuation changed logical results"));
  if not remote_day then check_bot_reference database ~cleared:clear_follow_up "authoritative echo";
  check_creators database "authoritative echo";
  let snapshot=Database.current_snapshot database |> T.require_ok ~behavior in
  Fun.protect ~finally:(fun()->Database.release_snapshot snapshot)(fun()->
    (match Database.get_pages snapshot [resolved_page] |> T.require_ok ~behavior with
     | [Present_page{value;_}]->T.require(value.page.kind=Logseq_db_types.Graph_types.Journal_page{journal_day=20261102}) "echo lost day"
     | _->Alcotest.fail "echo lost append page");
    match Database.get_outline_blocks snapshot [root_uuid;child_uuid] |> T.require_ok ~behavior with
    | [Present_block{value=root;_};Present_block{value=child;_}]->
      T.require(root.block.parent=resolved_page && child.block.parent=root_uuid && child.block.page=resolved_page)
        "echo changed atomic tree ownership";
      T.require(root.task_status=Option.map (fun uuid -> Types.Status_uuid uuid) root_status
        && child.task_status=Option.map (fun uuid -> Types.Status_uuid uuid) child_status)
        "echo lost atomic statuses"
    | _->Alcotest.fail "echo lost atomic blocks");
  let sync=Database.inspect_sync database |> T.require_ok ~behavior in
  T.require(sync_view_submissions sync=[]) "authoritative append did not retire its accepted outbox record";
  T.require(Database.intent_commit_outcome(Database.commit_local_intent database intent |> T.require_ok ~behavior)=local)
    "authoritative echo replaced original append proof"
;;

let with_reopened_overlay name run =
  Alcotest.test_case name `Quick (fun () ->
    T.with_temp_directory "overlay-append-reopen-" (fun support ->
      ignore (T.seed_mirror support);
      let dependencies = T.dependencies ~behavior:name in
      Eio_main.run (fun _ ->
        Eio.Switch.run (fun sw ->
          let open_database () =
            let inspection =
              Database.inspect_mirror ~application_support_directory:support ~graph_id:T.graph_uuid
              |> T.require_ok ~behavior:name
            in
            Database.open_ ~sw dependencies inspection ~graph_name:"oracle-graph"
            |> T.require_ok ~behavior:name
          in
          let current = ref (open_database ()) in
          let reopen database =
            Database.close database |> T.require_ok ~behavior:name;
            current := open_database ();
            !current
          in
          Fun.protect ~finally:(fun () -> ignore (Database.close !current)) (fun () ->
            run ~reopen !current)))))
;;

let atomic_append_with_reopen ?(clear_follow_up = false) ?reorder_wire name ~remote_day =
  with_reopened_overlay name
    (atomic_append_submits_and_replays_complete_tree ?reorder_wire ~remote_day ~clear_follow_up)
;;

let insert_bot_follow_up_with_status ~reopen database =
  let behavior = "Bot follow-up inserts with its initial status" in
  let module J = Transit_core.Json in
  let bot = T.mutation_uuid 7800 and bot_tag = T.mutation_uuid 7801 in
  let page = T.mutation_uuid 7802 and root = T.mutation_uuid 7803 in
  T.seed_task_statuses database;
  let page_fields entity uuid name =
    let add = T.status_add (J.String entity) in
    [ add "block/uuid" (J.Uuid (Graph.Uuid.to_string uuid))
    ; add "block/title" (J.String name)
    ; add "block/name" (J.String (String.lowercase_ascii name))
    ] in
  let task = T.mutation_uuid 7808 in
  let placeholder_task = T.mutation_uuid 7815 in
  let placeholder_result = T.mutation_uuid 7816 in
  let result uuid author link_id =
    let add = T.status_add (T.status_lookup uuid) in
    let link = T.status_add (J.String ("link-" ^ author)) in
    [ add "block/title" (J.String "Review complete")
    ; add "logseq.property/created-by-ref" (J.String author)
    ; link "block/uuid" (J.Uuid (Graph.Uuid.to_string (T.mutation_uuid link_id)))
    ; link "block/parent" (T.status_lookup uuid)
    ; link "block/page" (T.status_lookup T.page_uuid)
    ; link "block/order" (J.String "a0")
    ; link "block/title" (J.String ("Scheduled task: [[" ^ Graph.Uuid.to_string task ^ "]]"))
    ; link "block/refs" (J.String "task")
    ; link "logseq.property/created-by-ref" (J.String author)
    ] in
  T.apply_test_transaction database ~cursor:2
    (page_fields "bot-tag" bot_tag "Bot" @ page_fields "bot" bot "Review"
     @ page_fields "other" (T.mutation_uuid 7809) "Other"
     @ page_fields "schedule" (T.mutation_uuid 7810) "schedule"
     @ [ T.status_add (J.String "bot-tag") "block/tags" (J.Keyword "logseq.class/Tag")
       ; T.status_add (J.String "bot") "block/tags" (J.String "bot-tag")
       ; T.status_add (J.String "other") "block/tags" (J.String "bot-tag")
       ; T.status_add (J.String "schedule") "block/parent" (J.String "bot")
       ; T.status_add (J.String "schedule") "block/tags" (J.Keyword "logseq.class/Page")
       ; T.status_add (J.String "task") "block/uuid" (J.Uuid (Graph.Uuid.to_string task))
       ; T.status_add (J.String "task") "block/title" (J.String "Review changes")
       ; T.status_add (J.String "task") "block/order" (J.String "a0")
       ; T.status_add (J.String "task") "block/parent" (J.String "schedule")
       ; T.status_add (J.String "task") "block/page" (J.String "schedule")
       ; T.status_add (J.String "task") "block/tags" (J.Keyword "logseq.class/Task")
       ; T.status_add (J.String "task") "logseq.property/scheduled" (J.Int 1793552400000)
       ; T.status_add (J.String "placeholder-task") "block/uuid" (J.Uuid (Graph.Uuid.to_string placeholder_task))
       ; T.status_add (J.String "placeholder-task") "block/title" (J.String "Placeholder schedule")
       ; T.status_add (J.String "placeholder-task") "block/order" (J.String "a1")
       ; T.status_add (J.String "placeholder-task") "block/parent" (J.String "schedule")
       ; T.status_add (J.String "placeholder-task") "block/page" (J.String "schedule")
       ; T.status_add (J.String "placeholder-task") "block/tags" (J.Keyword "logseq.class/Task")
       ; T.status_add (J.String "placeholder-task") "logseq.property/scheduled" (J.Keyword "logseq.property/empty-placeholder")
       ; T.status_add (T.status_lookup T.page_uuid) "block/journal-day" (J.Int 20261101)
       ]
     @ result T.authoritative_block_uuid "bot" 7813
     @ result T.reference_source_uuid "other" 7814
     @ [ T.status_add (J.String "placeholder-result") "block/uuid" (J.Uuid (Graph.Uuid.to_string placeholder_result))
       ; T.status_add (J.String "placeholder-result") "block/title" (J.String "Placeholder review complete")
       ; T.status_add (J.String "placeholder-result") "block/parent" (T.status_lookup T.page_uuid)
       ; T.status_add (J.String "placeholder-result") "block/page" (T.status_lookup T.page_uuid)
       ; T.status_add (J.String "placeholder-result") "block/order" (J.String "a1")
       ; T.status_add (J.String "placeholder-result") "logseq.property/created-by-ref" (J.String "bot")
       ; T.status_add (J.String "link-placeholder") "block/uuid" (J.Uuid (Graph.Uuid.to_string (T.mutation_uuid 7817)))
       ; T.status_add (J.String "link-placeholder") "block/parent" (J.String "placeholder-result")
       ; T.status_add (J.String "link-placeholder") "block/page" (T.status_lookup T.page_uuid)
       ; T.status_add (J.String "link-placeholder") "block/order" (J.String "a0")
       ; T.status_add (J.String "link-placeholder") "block/title" (J.String ("Scheduled task: [[" ^ Graph.Uuid.to_string placeholder_task ^ "]]"))
       ; T.status_add (J.String "link-placeholder") "block/refs" (J.String "placeholder-task")
       ; T.status_add (J.String "link-placeholder") "logseq.property/created-by-ref" (J.String "bot")
       ]);
  ignore (T.commit_mutation database ~expected:(T.empty_precondition ~behavior) ~behavior
    (Append_journal {mutation_id=T.mutation_uuid 7804;page;title="2026-11-02";journal_day=20261102;
      root={uuid=root;title="Review request";task_status=None;bot_page=Some bot;children=Rrbvec.empty}}));
  let cases =
    [ root, T.mutation_uuid 7805, None, Some T.builtin_todo_uuid
    ; root, T.mutation_uuid 7806, Some T.builtin_todo_uuid, Some T.builtin_todo_uuid
    ; root, T.mutation_uuid 7807, Some (T.status_uuid 3), Some (T.status_uuid 3)
    ; T.authoritative_block_uuid, T.mutation_uuid 7811, None, Some T.builtin_todo_uuid
    ; T.reference_source_uuid, T.mutation_uuid 7812, None, None
    ; placeholder_result, T.mutation_uuid 7818, None, None
    ] in
  List.iter (fun (root, child, initial_task_status, _) ->
    let snapshot = Database.current_snapshot database |> T.require_ok ~behavior in
    let expected =
      Fun.protect ~finally:(fun () -> Database.release_snapshot snapshot) (fun () ->
        match Database.get_outline_blocks snapshot [root] |> T.require_ok ~behavior,
              Database.get_structure snapshot (Children {parent=root;limit=10;cursor=None})
              |> T.require_ok ~behavior with
        | [Present_block {revision;_}], Children_result {revision_scope;scope_revision;_} ->
          Database.write_precondition ~blocks:[root,revision] ~pages:[]
            ~scopes:[revision_scope,scope_revision] |> T.require_ok ~behavior
        | _ -> Alcotest.fail "Bot parent is missing") in
    ignore (T.commit_mutation database ~expected ~behavior
      (Insert_blocks {mutation_id=child;tree={uuid=child;title="Follow-up";children=[]};
        parent=root;asset=None;initial_task_status})))
    cases;
  let check database =
    let snapshot = Database.current_snapshot database |> T.require_ok ~behavior in
    Fun.protect ~finally:(fun () -> Database.release_snapshot snapshot) (fun () ->
      let ids = List.map (fun (_, child, _, _) -> child) cases in
      let blocks = Database.get_outline_blocks snapshot ids |> T.require_ok ~behavior in
      List.iter2 (fun (_, child, _, status) -> function
        | Present_block { value; _ } ->
          T.require
            (Graph.Uuid.equal child value.block.uuid
             && value.task_status = Option.map (fun uuid -> Types.Status_uuid uuid) status
             && List.mem (T.uuid "00000002-1282-1814-5700-000000000000") value.block.tags = Option.is_some status)
            "Bot follow-up %s has the wrong initial Task metadata" (Graph.Uuid.to_string child)
        | Missing_block _ -> Alcotest.fail "Bot follow-up is missing")
        cases blocks) in
  check database;
  check (reopen database)
;;

let atomic_append_queue_replans_actual_owners database =
  let behavior="queued append prefix preserves day owners and per-day tail" in
  let expected=Database.write_precondition ~blocks:[] ~pages:[] ~scopes:[] |> T.require_ok ~behavior in
  let roots=Rrbvec.init 128(fun index->T.mutation_uuid(80000+index)) in
  Rrbvec.iteri(fun index uuid->
    let slot=index mod 3 in
    let root:Types.append_node={uuid;title=Printf.sprintf "Queued root %d" index;task_status=None;bot_page=None;children=Rrbvec.empty} in
    let mutation=Types.Append_journal{mutation_id=T.mutation_uuid(90000+index);page=T.mutation_uuid(79000+slot);
      title=Printf.sprintf "Day %d" slot;journal_day=20261101+slot;root} in
    ignore(T.commit_mutation database ~expected mutation ~behavior)) roots;
  let web=T.mutation_uuid 78000 in
  let module J=Transit_core.Json in
  let owner=J.String "prefix-web-day" and first=J.String "prefix-web-first" in
  let add entity attribute value=T.status_add entity attribute value in
  T.apply_test_transaction database ~cursor:1
    [add owner "block/uuid" (J.Uuid(Logseq_db_types.Graph_types.Uuid.to_string web));
     add owner "block/title" (J.String "Web middle day");add owner "block/name" (J.String "prefix-web-day");
     add owner "block/journal-day" (J.Int 20261102);
     add first "block/uuid" (J.Uuid(Logseq_db_types.Graph_types.Uuid.to_string(T.mutation_uuid 78001)));
     add first "block/title" (J.String "Remote first");add first "block/parent" owner;
     add first "block/page" owner;add first "block/order" (J.String "a9")];
  let snapshot=Database.current_snapshot database |> T.require_ok ~behavior in
  Fun.protect ~finally:(fun()->Database.release_snapshot snapshot)(fun()->
    let previous=Array.make 3 None in previous.(1)<-Some "a9";
    let blocks=Database.get_outline_blocks snapshot(Rrbvec.to_list roots) |> T.require_ok ~behavior in
    List.iteri(fun index->function
      | Present_block{value;_}->
        let slot=index mod 3 in
        let page=if slot=1 then web else T.mutation_uuid(79000+slot) in
        T.require(value.block.page=page && value.block.parent=page
          && value.block.title=Printf.sprintf "Queued root %d" index) "prefix changed a root owner/source";
        Option.iter(fun previous->T.require(String.compare previous value.block.order<0)
          "prefix order did not advance within the resolved day")previous.(slot);
        previous.(slot)<-Some value.block.order
      | _->Alcotest.fail "prefix lost a pending root")blocks;
    T.require(match Database.get_pages snapshot [T.mutation_uuid 79001] |> T.require_ok ~behavior with
      |[Missing_page _]->true|_->false) "replan retained the unused candidate day");
  let view=Database.inspect_sync database |> T.require_ok ~behavior in
  T.require(List.length(sync_view_submissions view)=128) "prefix replan dropped an unsubmitted intent"
;;

let atomic_append_tail_includes_later_submitted_shadow database =
  let behavior="append tail includes a later submitted dependency shadow" in
  let module J=Transit_core.Json in let module Codec=Transit_native.Transit.Json in
  let low=T.mutation_uuid 92000 in
  let entity=J.String "shadow-low-sibling" in
  T.apply_test_transaction database ~cursor:1
    [T.status_add(T.status_lookup T.page_uuid) "block/journal-day" (J.Int 20261102);
     T.status_add(T.status_lookup T.authoritative_block_uuid) "block/order" (J.String "a9");
     T.status_add entity "block/uuid" (J.Uuid(Logseq_db_types.Graph_types.Uuid.to_string low));
     T.status_add entity "block/title" (J.String "Low sibling");
     T.status_add entity "block/parent" (T.status_lookup T.page_uuid);
     T.status_add entity "block/page" (T.status_lookup T.page_uuid);T.status_add entity "block/order" (J.String "a0")];
  let append index =
    let expected=Database.write_precondition ~blocks:[] ~pages:[] ~scopes:[] |> T.require_ok ~behavior in
    ignore(T.commit_mutation database ~expected ~behavior
      (Types.Append_journal{mutation_id=T.mutation_uuid(92100+index);page=T.mutation_uuid 92004;
        title="Unused candidate";journal_day=20261102;
        root={uuid=T.mutation_uuid(92001+index);title="Queued append";task_status=None;bot_page=None;children=Rrbvec.empty}})) in
  append 0;
  let saved=match T.commit_mutation database ~expected:(T.delete_precondition database
    ~block:T.authoritative_block_uuid ~behavior) ~behavior
      (Types.Save_block{mutation_id=T.mutation_uuid 92003;block=T.authoritative_block_uuid;title="Submitted save"}) with
    | Local_committed value->value|_->Alcotest.fail "save already existed" in
  let submitted=submit_one database saved behavior in
  append 1;
  let own=server_transaction ~mutation_id:saved.mutation_id ~operation:"save-block" submitted in
  let deletion=Codec.to_string ~mode:Codec.Verbose(J.Array[
    J.Array[J.Keyword "db/retractEntity";T.status_lookup T.authoritative_block_uuid]]) in
  let batch=authoritative_batch ~maximum_count:16 ~maximum_bytes:65536
    ~transactions:[authoritative_transaction ~cursor:(server_cursor 2) ~transaction:(encoded ~maximum_bytes:65536 own);
      authoritative_transaction ~cursor:(server_cursor 3) ~transaction:(encoded deletion)]
    ~through:(server_cursor 3) ~checksum:None |> T.require_ok ~behavior in
  let view=Database.inspect_sync database |> T.require_ok ~behavior in
  let prepared,crypto=Database.begin_authoritative database ~expected:(sync_view_token view)batch |> T.require_ok ~behavior in
  let decrypted=Option.map(fun request->decrypt_submitted_request request behavior)crypto in
  (match Database.apply_authoritative database prepared ~decrypted |> T.require_ok ~behavior with
   | Authoritative_applied _->()|_->Alcotest.fail "legal delayed-ACK shadow fixture was deferred");
  let snapshot=Database.current_snapshot database |> T.require_ok ~behavior in
  Fun.protect ~finally:(fun()->Database.release_snapshot snapshot)(fun()->
    match Database.get_outline_blocks snapshot [T.authoritative_block_uuid;T.mutation_uuid 92001;T.mutation_uuid 92002]
      |> T.require_ok ~behavior with
    | [Present_block{value=shadow;_};Present_block{value=first;_};Present_block{value=last;_}]->
      T.require(shadow.block.order="a9") "fixture did not retain the active submitted shadow";
      T.require(String.compare last.block.order shadow.block.order>0)
        "next Append was ordered before a still-owned submitted sibling";
      T.require(String.compare first.block.order shadow.block.order>0 && String.compare last.block.order first.block.order>0)
        "replan lost the original queued Append's logical tail"
    | _->Alcotest.fail "fixture lost the shadow or queued append")
;;

let submitted_append_page_shadow_stays_in_journal_index database =
  let behavior="journal catalog hydrates submitted Append's retained page shadow" in
  let module J=Transit_core.Json in let module Codec=Transit_native.Transit.Json in
  T.apply_test_transaction database ~cursor:1
    [T.status_add(T.status_lookup T.page_uuid) "block/journal-day" (J.Int 20261102)];
  let expected=Database.write_precondition ~blocks:[] ~pages:[] ~scopes:[] |> T.require_ok ~behavior in
  let record=match T.commit_mutation database ~expected ~behavior
    (Types.Append_journal{mutation_id=T.mutation_uuid 92900;page=T.mutation_uuid 92901;
      title="Unused candidate";journal_day=20261102;
      root={uuid=T.mutation_uuid 92902;title="Submitted root";task_status=None;bot_page=None;children=Rrbvec.empty}}) with
    |Local_committed record->record|_->Alcotest.fail "Append already existed" in
  let submitted=submit_one database record behavior in
  let own=server_transaction ~mutation_id:record.mutation_id ~operation:"append-journal" submitted in
  let deletion=Codec.to_string ~mode:Codec.Verbose(J.Array[
    J.Array[J.Keyword "db/retractEntity";T.status_lookup T.page_uuid]]) in
  let batch=authoritative_batch ~maximum_count:16 ~maximum_bytes:65536
    ~transactions:[authoritative_transaction ~cursor:(server_cursor 2) ~transaction:(encoded ~maximum_bytes:65536 own);
      authoritative_transaction ~cursor:(server_cursor 3) ~transaction:(encoded deletion)]
    ~through:(server_cursor 3) ~checksum:None |> T.require_ok ~behavior in
  let view=Database.inspect_sync database |> T.require_ok ~behavior in
  let prepared,crypto=Database.begin_authoritative database ~expected:(sync_view_token view)batch |> T.require_ok ~behavior in
  let decrypted=Option.map(fun request->decrypt_submitted_request request behavior)crypto in
  (match Database.apply_authoritative database prepared ~decrypted |> T.require_ok ~behavior with
   |Authoritative_applied _->()|_->Alcotest.fail "valid delayed-ACK page shadow was deferred");
  let snapshot=Database.current_snapshot database |> T.require_ok ~behavior in
  Fun.protect ~finally:(fun()->Database.release_snapshot snapshot)(fun()->
    let journals=Database.get_journals snapshot ~from_day:20261102 ~through_day:20261102 ~limit:1 ~cursor:None
      |> T.require_ok ~behavior in
    T.require(List.length journals.items=1 && (List.hd journals.items).page.page.uuid=T.page_uuid)
      "journal catalog discarded the still-owned submitted page shadow")
;;

let acceptance_is_transport_only database =
  let behavior = "acceptance is durable and transport-only" in
  let commit = commit_insert database ~ordinal:260 ~uuid:T.block_uuid behavior in
  let batch = submit_one database commit behavior in
  let before = Database.current_snapshot database |> T.require_ok ~behavior in
  let before_version = Database.snapshot_version before in
  Database.release_snapshot before;
  let view = Database.inspect_sync database |> T.require_ok ~behavior in
  let barrier = { through = server_cursor 1; checksum = checksum "accepted" } in
  let prepared, crypto =
    Database.begin_outbox_transition
      database
      ~expected:(sync_view_token view)
      (Accept_group { batch_id = submission_batch_id batch; barrier })
    |> T.require_ok ~behavior
  in
  T.require (Option.is_none crypto) "acceptance requested crypto";
  let accepted =
    Database.apply_outbox_transition database prepared ~encrypted:None
    |> T.require_ok ~behavior
  in
  T.require
    (Projection_revision.equal
       accepted.before_projection_revision
       accepted.after_projection_revision)
    "acceptance advanced projection revision";
  let after = Database.current_snapshot database |> T.require_ok ~behavior in
  let after_version = Database.snapshot_version after in
  Database.release_snapshot after;
  T.require
    (Projection_revision.equal
       before_version.projection_revision
       after_version.projection_revision)
    "acceptance changed public snapshot";
  let final_view = Database.inspect_sync database |> T.require_ok ~behavior in
  match sync_view_submissions final_view with
  | [ descriptor ] ->
    (match descriptor.state with
     | Accepted_pending_authoritative id
       when Submission_batch_id.equal id (submission_batch_id batch) -> ()
     | _ -> Alcotest.fail "acceptance did not retain batch correlation")
  | _ -> Alcotest.fail "acceptance changed outbox cardinality"
;;

let acceptance_barrier_cannot_precede_submission_interval database =
  let behavior = "acceptance barrier cannot precede submission interval" in
  let commit = commit_insert database ~ordinal:265 ~uuid:T.block_uuid behavior in
  let batch = submit_one database commit behavior in
  let before = Database.inspect_sync database |> T.require_ok ~behavior in
  match
    Database.begin_outbox_transition
      database
      ~expected:(sync_view_token before)
      (Accept_group
         { batch_id = submission_batch_id batch
         ; barrier = { through = server_cursor 0; checksum = checksum "0000000000000000" }
         })
  with
  | Error (Outbox_transition_invalid _) -> ()
  | Error _ -> Alcotest.fail "early acceptance returned the wrong validation error"
  | Ok _ -> Alcotest.fail "acceptance barrier preceded the submitted cursor interval"
;;

let matching_state_does_not_replace_origin_evidence database =
  let behavior = "matching state does not replace origin evidence" in
  let mutation =
    Types.Save_block
      { mutation_id = T.mutation_uuid 266
      ; block = T.authoritative_block_uuid
      ; title = "Authoritative block"
      }
  in
  let commit =
    match
      T.commit_mutation
        database
        ~expected:
          (T.delete_precondition database ~block:T.authoritative_block_uuid ~behavior)
        mutation
        ~behavior
    with
    | Local_committed commit -> commit
    | Local_existing _ -> Alcotest.fail "fresh satisfied mutation already existed"
  in
  let batch = submit_one database commit behavior in
  let before = Database.inspect_sync database |> T.require_ok ~behavior in
  let barrier = { through = server_cursor 0; checksum = checksum "0000000000000000" } in
  match
    Database.begin_outbox_transition
      database
      ~expected:(sync_view_token before)
      (Accept_group { batch_id = submission_batch_id batch; barrier })
  with
  | Error (Outbox_transition_invalid _) -> ()
  | Error _ -> Alcotest.fail "evidence-free acceptance returned the wrong error"
  | Ok _ -> Alcotest.fail "matching fields replaced missing own-origin evidence"
;;

let definitively_reject_one database (commit : local_commit) batch behavior =
  let view = Database.inspect_sync database |> T.require_ok ~behavior in
  let partition =
    { accepted_prefix = []
    ; failed_member = Some commit.mutation_id
    ; unexecuted_suffix = []
    ; acceptance_barrier = None
    ; missing_uuids = []
    ; diagnostics = [ "rejected by deterministic fixture" ]
    }
  in
  let prepared, crypto =
    Database.begin_outbox_transition
      database
      ~expected:(sync_view_token view)
      (Reject_group
         { batch_id = submission_batch_id batch
         ; resolution = Definitive { reason = Invalid_request; partition }
         })
    |> T.require_ok ~behavior
  in
  T.require (Option.is_none crypto) "rejection requested crypto";
  Database.apply_outbox_transition database prepared ~encrypted:None
  |> T.require_ok ~behavior
;;

let definitive_rejection_rolls_back_once database =
  let behavior = "definitive rejection rolls back logical effect once" in
  let commit = commit_insert database ~ordinal:270 ~uuid:T.block_uuid behavior in
  let batch = submit_one database commit behavior in
  let rejected = definitively_reject_one database commit batch behavior in
  T.require
    (not
       (Projection_revision.equal
          rejected.before_projection_revision
          rejected.after_projection_revision))
    "logical rollback did not advance projection revision";
  (match rejected.logical_change_summary with
   | Exact_logical_change { block_uuids; _ } ->
     T.require
       (List.exists (Logseq_db_types.Graph_types.Uuid.equal T.block_uuid) block_uuids)
       "rollback summary omitted rejected block"
   | No_logical_change | Logical_resync_required _ ->
     Alcotest.fail "single rejected insertion did not return an exact rollback");
  let snapshot = Database.current_snapshot database |> T.require_ok ~behavior in
  (match Database.get_outline_blocks snapshot [ T.block_uuid ] |> T.require_ok ~behavior with
   | [ Missing_block _ ] -> ()
   | _ -> Alcotest.fail "rejected insertion remained visible");
  Database.release_snapshot snapshot;
  let final_view = Database.inspect_sync database |> T.require_ok ~behavior in
  (match sync_view_submissions final_view with
   | [ descriptor ] when descriptor.state = Blocked -> ()
   | _ -> Alcotest.fail "rejected submission did not become Blocked");
  (match
     Database.commit_local
       database
       ~expected:(T.empty_precondition ~behavior)
       (T.insert_blocks ~ordinal:270 ())
     |> T.require_ok ~behavior
   with
   | Local_existing
       (Existing_blocked
          { mutation_id
          ; prior_transport_state = Submitted prior_batch
          ; reason = Rejected
          ; same_id_retry_eligible = false
          ; _
          }) ->
     T.require
       (Graph.Uuid.equal mutation_id commit.mutation_id)
       "blocked lookup returned another mutation";
     T.require
       (Submission_batch_id.equal prior_batch (submission_batch_id batch))
       "blocked lookup lost its submission batch"
   | _ -> Alcotest.fail "blocked same-ID lookup was not Existing_blocked");
  (match
     Database.retry_blocked
       database
       ~expected:(T.empty_precondition ~behavior)
       ~mutation_id:commit.mutation_id
   with
   | Error Blocked_retry_ineligible -> ()
   | Error _ -> Alcotest.fail "rejected mutation retry returned the wrong error"
   | Ok _ -> Alcotest.fail "definitively rejected mutation was retryable with the same ID");
  let discarded =
    Database.discard_blocked database ~mutation_id:commit.mutation_id
    |> T.require_ok ~behavior
  in
  T.require
    (Projection_revision.equal
       discarded.before_projection_revision
       discarded.after_projection_revision)
    "discarding an inactive blocked mutation advanced projection";
  let after_discard = Database.inspect_sync database |> T.require_ok ~behavior in
  T.require
    (sync_view_submissions after_discard = [])
    "discarded mutation remained in the active outbox";
  match
    Database.commit_local
      database
      ~expected:(T.empty_precondition ~behavior)
      (T.insert_blocks ~ordinal:270 ())
    |> T.require_ok ~behavior
  with
  | Local_existing (Existing_discarded existing)
    when Graph.Uuid.equal existing.mutation_id commit.mutation_id -> ()
  | _ -> Alcotest.fail "discarded same-ID lookup was not Existing_discarded"
;;

let discard_open_failure_is_atomic () =
  let behavior = "blocked discard SQLite open failure" in
  with_empty_authoritative_storage (fun path _open_database database ->
    let commit = commit_insert database ~ordinal:271 ~uuid:T.block_uuid behavior in
    let batch = submit_one database commit behavior in
    ignore (definitively_reject_one database commit batch behavior);
    let before = Database.inspect_sync database |> T.require_ok ~behavior in
    let discard () = Database.discard_blocked database ~mutation_id:commit.mutation_id in
    (match with_unavailable_outbox path discard with
     | Error (Blocked_discard_persistence_failed _) -> ()
     | _ -> Alcotest.fail "expected a blocked discard persistence failure");
    let after = Database.inspect_sync database |> T.require_ok ~behavior in
    T.require
      (sync_token_equal (sync_view_token before) (sync_view_token after)
       && sync_view_submissions before = sync_view_submissions after)
      "failed discard changed the outbox or its sync token";
    ignore (discard () |> T.require_ok ~behavior);
    let discarded = Database.inspect_sync database |> T.require_ok ~behavior in
    T.require (sync_view_submissions discarded = []) "successful retry left a blocked row")
;;

let authoritative_batch_updates_the_logical_snapshot database =
  let behavior = "authoritative batch updates one logical snapshot" in
  let module Transit = Transit_core.Json in
  let module Codec = Transit_native.Transit.Json in
  let wire =
    Transit.Array
      [ Transit.Array
          [ Transit.Keyword "db/add"
          ; Transit.Array
              [ Transit.Keyword "block/uuid"
              ; Transit.Uuid (Graph.Uuid.to_string T.authoritative_block_uuid)
              ]
          ; Transit.Keyword "block/updated-at"
          ; Transit.Int 1_704_067_200_123
          ]
      ]
    |> Codec.to_string ~mode:Codec.Verbose
    |> encoded
  in
  let cursor = server_cursor 1 in
  let batch =
    authoritative_batch
      ~maximum_count:16
      ~maximum_bytes:4_096
      ~transactions:[ authoritative_transaction ~cursor ~transaction:wire ]
      ~through:cursor
      ~checksum:None
    |> T.require_ok ~behavior
  in
  let before = Database.current_snapshot database |> T.require_ok ~behavior in
  let before_version = Database.snapshot_version before in
  Database.release_snapshot before;
  let sync = Database.inspect_sync database |> T.require_ok ~behavior in
  let prepared, crypto =
    Database.begin_authoritative database ~expected:(sync_view_token sync) batch
    |> T.require_ok ~behavior
  in
  T.require (Option.is_none crypto) "plaintext authoritative batch requested crypto";
  let committed =
    match
      Database.apply_authoritative database prepared ~decrypted:None
      |> T.require_ok ~behavior
    with
    | Authoritative_applied commit -> commit
    | Authoritative_deferred _ -> Alcotest.fail "ordinary remote batch was deferred"
  in
  T.require
    (Server_cursor.equal committed.checkpoint cursor)
    "authoritative commit did not advance checkpoint";
  T.require
    (not
       (Projection_revision.equal
          before_version.projection_revision
          committed.after_projection_revision))
    "visible authoritative update did not advance projection";
  let after = Database.current_snapshot database |> T.require_ok ~behavior in
  (match
     Database.get_outline_blocks after [ T.authoritative_block_uuid ] |> T.require_ok ~behavior
   with
   | [ Present_block { value; _ } ] ->
     T.require
       (value.block.updated_at_ms = 1_704_067_200_123L)
       "authoritative updated-at was not projected"
   | _ -> Alcotest.fail "authoritative block disappeared after remote update");
  Database.release_snapshot after
;;

let authoritative_rebase_replans_queued_ordinary_mutation database =
  let behavior = "authoritative rebase replans queued ordinary mutation" in
  let snapshot = Database.current_snapshot database |> T.require_ok ~behavior in
  let revision =
    match
      Database.get_outline_blocks snapshot [ T.authoritative_block_uuid ]
      |> T.require_ok ~behavior
    with
    | [ Present_block { revision; _ } ] -> revision
    | _ -> Alcotest.fail "authoritative block is missing"
  in
  Database.release_snapshot snapshot;
  let mutation_id = T.mutation_uuid 278 in
  let mutation =
    Types.Save_block
      { mutation_id; block = T.authoritative_block_uuid; title = "Queued local title" }
  in
  let expected =
    Database.write_precondition
      ~blocks:[ T.authoritative_block_uuid, revision ]
      ~pages:[]
      ~scopes:[]
    |> T.require_ok ~behavior
  in
  ignore (T.commit_mutation database ~expected mutation ~behavior);
  let module Transit = Transit_core.Json in
  let module Codec = Transit_native.Transit.Json in
  let wire =
    Transit.Array
      [ Transit.Array
          [ Transit.Keyword "db/add"
          ; Transit.Array
              [ Transit.Keyword "block/uuid"
              ; Transit.Uuid (Graph.Uuid.to_string T.authoritative_block_uuid)
              ]
          ; Transit.Keyword "block/updated-at"
          ; Transit.Int 1_704_067_200_456
          ]
      ]
    |> Codec.to_string ~mode:Codec.Verbose
  in
  let committed =
    commit_plain_authoritative database ~cursor:(server_cursor 1) wire behavior
  in
  T.require
    (List.exists (Graph.Uuid.equal mutation_id) committed.replanned_queued_ids)
    "queued ordinary mutation was not reported as replanned";
  let snapshot = Database.current_snapshot database |> T.require_ok ~behavior in
  (match
     Database.get_outline_blocks snapshot [ T.authoritative_block_uuid ] |> T.require_ok ~behavior
   with
   | [ Present_block { value; _ } ] ->
     T.require
       (String.equal value.block.title "Queued local title"
        && value.block.updated_at_ms <> 1_704_067_200_456L)
       "replanned queued overlay lost its local field mask"
   | _ -> Alcotest.fail "replanned block disappeared");
  Database.release_snapshot snapshot
;;

let retained_effect_order_and_frozen_snapshot database =
  let behavior = "retained effect prefixes preserve chronology and frozen payloads" in
  let frozen = ref None in
  for ordinal = 1 to 40 do
    let expected = block_precondition database T.authoritative_block_uuid behavior in
    ignore
      (T.commit_mutation
         database
         ~expected
         (Save_block
            { mutation_id = T.mutation_uuid (8000 + ordinal)
            ; block = T.authoritative_block_uuid
            ; title = Printf.sprintf "Ordered title %d" ordinal
            })
         ~behavior);
    if ordinal = 20
    then frozen := Some (Database.current_snapshot database |> T.require_ok ~behavior)
  done;
  let wire =
    let module Transit = Transit_core.Json in
    let module Codec = Transit_native.Transit.Json in
    Transit.Array
      [ Transit.Array
          [ Transit.Keyword "db/add"
          ; Transit.Array
              [ Transit.Keyword "block/uuid"
              ; Transit.Uuid (Graph.Uuid.to_string T.authoritative_block_uuid)
              ]
          ; Transit.Keyword "block/updated-at"
          ; Transit.Int 1_704_067_201_234
          ]
      ]
    |> Codec.to_string ~mode:Codec.Verbose
  in
  let committed =
    commit_plain_authoritative database ~cursor:(server_cursor 1) wire behavior
  in
  T.require
    (List.length committed.replanned_queued_ids = 40)
    "replan lost an active prefix";
  let current = Database.current_snapshot database |> T.require_ok ~behavior in
  let title snapshot =
    match
      Database.get_outline_blocks snapshot [ T.authoritative_block_uuid ]
      |> T.require_ok ~behavior
    with
    | [ Present_block { value; _ } ] -> value.block.title
    | _ -> Alcotest.fail "ordered block disappeared"
  in
  T.require (title current = "Ordered title 40") "replan replayed a bucket out of order";
  T.require
    (title (Option.get !frozen) = "Ordered title 20")
    "replan mutated a frozen snapshot";
  ignore (Database.get_pages current [ T.page_uuid ] |> T.require_ok ~behavior);
  ignore
    (Database.get_structure
       current
       (Children { parent = T.page_uuid; limit = 100; cursor = None })
     |> T.require_ok ~behavior);
  Database.release_snapshot current;
  Database.release_snapshot (Option.get !frozen)
;;

let authoritative_rebase_terminalizes_queued_no_change database =
  let behavior = "authoritative rebase terminalizes queued no-change" in
  let expected = block_precondition database T.authoritative_block_uuid behavior in
  let mutation_id = T.mutation_uuid 279 in
  let mutation =
    Types.Set_task_status
      { mutation_id
      ; block = T.authoritative_block_uuid
      ; status = Status_uuid T.builtin_todo_uuid
      }
  in
  ignore (T.commit_mutation database ~expected mutation ~behavior);
  let module Transit = Transit_core.Json in
  let module Codec = Transit_native.Transit.Json in
  let wire =
    Transit.Array
      [ Transit.Array
          [ Transit.Keyword "db/add"
          ; Transit.Array
              [ Transit.Keyword "block/uuid"
              ; Transit.Uuid (Graph.Uuid.to_string T.authoritative_block_uuid)
              ]
          ; Transit.Keyword "logseq.property/status"
          ; Transit.Keyword "logseq.property/status.todo"
          ]
      ]
    |> Codec.to_string ~mode:Codec.Verbose
  in
  let committed =
    commit_plain_authoritative database ~cursor:(server_cursor 1) wire behavior
  in
  T.require
    (List.exists
       (fun (receipt : terminal_receipt) ->
          match receipt.receipt with
          | No_change_receipt value -> Graph.Uuid.equal value.mutation_id mutation_id
          | Applied_receipt _ | Remote_won_receipt _ | Discarded_receipt _ -> false)
       committed.terminal_receipts)
    "queued no-change did not produce a terminal receipt";
  T.require
    (not (List.exists (Graph.Uuid.equal mutation_id) committed.replanned_queued_ids))
    "queued no-change was reported as an active replan";
  let sync = Database.inspect_sync database |> T.require_ok ~behavior in
  T.require
    (not
       (List.exists
          (fun (descriptor : submission_descriptor) ->
             Graph.Uuid.equal descriptor.mutation_id mutation_id)
          (sync_view_submissions sync)))
    "queued no-change remained in the active outbox"
;;

let authoritative_rebase_blocks_transitive_queued_dependency database =
  let behavior = "authoritative rebase blocks transitive queued dependency" in
  let inserted_id = T.mutation_uuid 280 in
  let inserted = T.missing_block_uuid in
  let insert =
    Types.Insert_blocks
      { initial_task_status = None; asset = None
      ; mutation_id = inserted_id
      ; parent = T.page_uuid
      ; tree = { uuid = inserted; title = "Pending parent child"; children = [] }
      }
  in
  ignore
    (T.commit_mutation
       database
       ~expected:(T.insert_precondition database ~parent:T.page_uuid ~behavior)
       insert
       ~behavior);
  let dependent_id = T.mutation_uuid 281 in
  let dependent =
    Types.Save_block
      { mutation_id = dependent_id; block = inserted; title = "Dependent edit" }
  in
  ignore
    (T.commit_mutation
       database
       ~expected:(block_precondition database inserted behavior)
       dependent
       ~behavior);
  let module Transit = Transit_core.Json in
  let module Codec = Transit_native.Transit.Json in
  let wire =
    Transit.Array
      [ Transit.Array
          [ Transit.Keyword "db/retractEntity"
          ; Transit.Array
              [ Transit.Keyword "block/uuid"
              ; Transit.Uuid (Graph.Uuid.to_string T.page_uuid)
              ]
          ]
      ]
    |> Codec.to_string ~mode:Codec.Verbose
  in
  let committed =
    commit_plain_authoritative database ~cursor:(server_cursor 1) wire behavior
  in
  T.require
    (List.exists (Graph.Uuid.equal inserted_id) committed.blocked_ids
     && List.exists (Graph.Uuid.equal dependent_id) committed.blocked_ids)
    "rebase did not report both blocked queued mutations";
  let empty = T.empty_precondition ~behavior in
  let blocked_reason mutation =
    match
      Database.commit_local database ~expected:empty mutation |> T.require_ok ~behavior
    with
    | Local_existing (Existing_blocked value) -> value.reason
    | Local_existing _ | Local_committed _ ->
      Alcotest.fail "blocked queued mutation did not retain its durable outcome"
  in
  T.require
    (blocked_reason insert = Planner_dependency_changed)
    "missing authoritative parent used the wrong block reason";
  T.require
    (blocked_reason dependent = Dependency_blocked inserted_id)
    "dependent queued mutation did not identify its blocked predecessor"
;;

let authoritative_crypto_is_correlated_and_applied database =
  let behavior = "authoritative crypto is correlated and applied" in
  let module Transit = Transit_core.Json in
  let module Codec = Transit_native.Transit.Json in
  let envelope =
    Codec.to_string (Transit.Array [ Transit.Binary "iv"; Transit.Binary "ciphertext" ])
  in
  let wire =
    Transit.Array
      [ Transit.Array
          [ Transit.Keyword "db/add"
          ; Transit.Array
              [ Transit.Keyword "block/uuid"
              ; Transit.Uuid (Graph.Uuid.to_string T.authoritative_block_uuid)
              ]
          ; Transit.Keyword "block/title"
          ; Transit.String envelope
          ]
      ; Transit.Array
          [ Transit.Keyword "db/add"
          ; Transit.Array
              [ Transit.Keyword "block/uuid"
              ; Transit.Uuid (Graph.Uuid.to_string T.reference_source_uuid)
              ]
          ; Transit.Keyword "block/title"
          ; Transit.String envelope
          ]
      ]
    |> Codec.to_string ~mode:Codec.Verbose
    |> encoded
  in
  let cursor = server_cursor 1 in
  let batch =
    authoritative_batch
      ~maximum_count:16
      ~maximum_bytes:4_096
      ~transactions:[ authoritative_transaction ~cursor ~transaction:wire ]
      ~through:cursor
      ~checksum:None
    |> T.require_ok ~behavior
  in
  let sync = Database.inspect_sync database |> T.require_ok ~behavior in
  let prepared, request =
    match
      Database.begin_authoritative database ~expected:(sync_view_token sync) batch
      |> T.require_ok ~behavior
    with
    | prepared, Some request -> prepared, request
    | _ -> Alcotest.fail "protected authoritative title omitted crypto request"
  in
  let decrypted_values request =
    match Database.unprotection_ciphertexts request with
    | [ (first_id, first); (second_id, second) ] ->
      T.require
        (String.equal first envelope && String.equal second envelope)
        "crypto request changed an envelope";
      [ first_id, "Remote decrypted title"; second_id, "Remote reference title" ]
    | _ -> Alcotest.fail "protected authoritative titles returned the wrong item count"
  in
  let plaintexts = decrypted_values request in
  List.iter
    (fun (name, expected_error, malformed) ->
       match
         Database.apply_authoritative
           database
           prepared
           ~decrypted:(Some (request, malformed))
       with
       | Error (Authoritative_crypto_error actual_error)
         when T.crypto_result_error_equal expected_error actual_error -> ()
       | Error _ -> Alcotest.failf "%s authoritative crypto returned the wrong error" name
       | Ok _ -> Alcotest.failf "%s authoritative crypto was accepted" name)
    (let maximum = Logseq_db_types.Limits.maximum_sync_websocket_downlink_bytes in
     let large = String.make ((maximum / 2) + 1) 'x' in
     ( "aggregate plaintext overflow"
     , Crypto_result_limit_exceeded
     , List.map (fun (id, _) -> id, large) plaintexts )
     :: T.malformed_crypto_results ~maximum_value_bytes:maximum plaintexts);
  let second_prepared, second_request =
    match
      Database.begin_authoritative database ~expected:(sync_view_token sync) batch
      |> T.require_ok ~behavior
    with
    | prepared, Some request -> prepared, request
    | _ -> Alcotest.fail "second authoritative preparation omitted crypto request"
  in
  (match
     Database.apply_authoritative
       database
       prepared
       ~decrypted:(Some (second_request, decrypted_values second_request))
   with
   | Error Authoritative_crypto_unexpected -> ()
   | Error _ -> Alcotest.fail "foreign authoritative request returned the wrong error"
   | Ok _ -> Alcotest.fail "foreign authoritative request was accepted");
  let application =
    match
      Database.apply_authoritative
        database
        second_prepared
        ~decrypted:(Some (second_request, decrypted_values second_request))
      |> T.require_ok ~behavior
    with
    | Authoritative_applied commit -> commit
    | Authoritative_deferred _ -> Alcotest.fail "protected remote update was deferred"
  in
  ignore application;
  (match
     Database.apply_authoritative
       database
       prepared
       ~decrypted:(Some (request, plaintexts))
   with
   | Error (Authoritative_crypto_error Crypto_result_stale) -> ()
   | Error _ -> Alcotest.fail "stale authoritative crypto returned the wrong error"
   | Ok _ -> Alcotest.fail "stale authoritative crypto was accepted");
  let snapshot = Database.current_snapshot database |> T.require_ok ~behavior in
  (match
     Database.get_outline_blocks snapshot [ T.authoritative_block_uuid ] |> T.require_ok ~behavior
   with
   | [ Present_block { value; _ } ] ->
     T.require
       (String.equal value.block.title "Remote decrypted title")
       "decrypted authoritative title was not projected"
   | _ -> Alcotest.fail "authoritative block disappeared after decrypted update");
  Database.release_snapshot snapshot
;;

let submitted_delete_defers_authoritative_batch_until_transport_outcome database =
  let behavior = "submitted delete defers authoritative batch until transport outcome" in
  let mutation =
    Types.Delete_blocks
      { mutation_id = T.mutation_uuid 305; root = T.authoritative_block_uuid }
  in
  let local =
    match
      T.commit_mutation
        database
        ~expected:
          (T.delete_precondition database ~block:T.authoritative_block_uuid ~behavior)
        mutation
        ~behavior
    with
    | Local_committed commit -> commit
    | Local_existing _ -> Alcotest.fail "fresh deferred delete already existed"
  in
  let submitted = submit_one database local behavior in
  let wire =
    server_transaction ~mutation_id:local.mutation_id ~operation:"delete-blocks" submitted
    |> encoded
  in
  let cursor = server_cursor 1 in
  let checksum = checksum "dededededededede" in
  let batch =
    authoritative_batch
      ~maximum_count:16
      ~maximum_bytes:4_096
      ~transactions:[ authoritative_transaction ~cursor ~transaction:wire ]
      ~through:cursor
      ~checksum:(Some checksum)
    |> T.require_ok ~behavior
  in
  let sync = Database.inspect_sync database |> T.require_ok ~behavior in
  let prepared, request =
    match
      Database.begin_authoritative database ~expected:(sync_view_token sync) batch
      |> T.require_ok ~behavior
    with
    | prepared, Some request -> prepared, request
    | _ -> Alcotest.fail "deferred own delete omitted crypto request"
  in
  let decrypted = decrypt_submitted_request request behavior in
  (match
     Database.apply_authoritative database prepared ~decrypted:(Some decrypted)
     |> T.require_ok ~behavior
   with
   | Authoritative_deferred (Await_submission_outcome batch_id) ->
     T.require
       (Submission_batch_id.equal batch_id (submission_batch_id submitted))
       "defer named the wrong submission batch"
   | Authoritative_applied _ ->
     Alcotest.fail "submitted delete allowed authoritative commit before its outcome");
  (match Database.apply_authoritative database prepared ~decrypted:(Some decrypted) with
   | Error Authoritative_preparation_consumed -> ()
   | Error _ -> Alcotest.fail "deferred preparation returned the wrong reuse error"
   | Ok _ -> Alcotest.fail "deferred preparation was reusable");
  let sync = Database.inspect_sync database |> T.require_ok ~behavior in
  let accepted, crypto =
    Database.begin_outbox_transition
      database
      ~expected:(sync_view_token sync)
      (Accept_group
         { batch_id = submission_batch_id submitted
         ; barrier = { through = cursor; checksum }
         })
    |> T.require_ok ~behavior
  in
  T.require (Option.is_none crypto) "acceptance unexpectedly requested crypto";
  Database.apply_outbox_transition database accepted ~encrypted:None
  |> T.require_ok ~behavior
  |> ignore;
  let sync = Database.inspect_sync database |> T.require_ok ~behavior in
  let reprepared, request =
    match
      Database.begin_authoritative database ~expected:(sync_view_token sync) batch
      |> T.require_ok ~behavior
    with
    | prepared, Some request -> prepared, request
    | _ -> Alcotest.fail "reprepared own delete omitted crypto request"
  in
  let decrypted = decrypt_submitted_request request behavior in
  match Database.apply_authoritative database reprepared ~decrypted:(Some decrypted) with
  | Ok (Authoritative_applied _) -> ()
  | Ok (Authoritative_deferred _) ->
    Alcotest.fail "transport outcome did not release the deferred authoritative batch"
  | Error Authoritative_commit_token_conflict ->
    Alcotest.fail "released authoritative batch observed a commit token conflict"
  | Error (Authoritative_commit_persistence_failed message) ->
    Alcotest.failf "released authoritative batch failed persistence: %s" message
  | Error (Authoritative_commit_fatal_state message) ->
    Alcotest.failf "released authoritative batch failed publication: %s" message
  | Error _ -> Alcotest.fail "released authoritative batch returned a state error"
;;

let pull_first_delete_conflict_proves_non_execution database =
  let behavior = "Pull-first delete conflict proves non-execution" in
  let mutation_id = T.mutation_uuid 306 in
  let mutation = Types.Delete_blocks { mutation_id; root = T.authoritative_block_uuid } in
  let local =
    match
      T.commit_mutation
        database
        ~expected:
          (T.delete_precondition database ~block:T.authoritative_block_uuid ~behavior)
        mutation
        ~behavior
    with
    | Local_committed commit -> commit
    | Local_existing _ -> Alcotest.fail "fresh Pull-first delete already existed"
  in
  let submitted = submit_one database local behavior in
  let module Transit = Transit_core.Json in
  let module Codec = Transit_native.Transit.Json in
  let wire =
    Codec.to_string
      ~mode:Codec.Verbose
      (Transit.Array
         [ Transit.Array
             [ Keyword "db/add"
             ; Array
                 [ Keyword "block/uuid"
                 ; Uuid (Graph.Uuid.to_string T.authoritative_block_uuid)
                 ]
             ; Keyword "block/updated-at"
             ; Int 1_704_067_200_457
             ]
         ])
    |> encoded
  in
  let cursor = server_cursor 1 in
  let batch =
    authoritative_batch
      ~maximum_count:16
      ~maximum_bytes:4_096
      ~transactions:[ authoritative_transaction ~cursor ~transaction:wire ]
      ~through:cursor
      ~checksum:None
    |> T.require_ok ~behavior
  in
  let sync = Database.inspect_sync database |> T.require_ok ~behavior in
  let preparation, crypto =
    Database.begin_authoritative database ~expected:(sync_view_token sync) batch
    |> T.require_ok ~behavior
  in
  T.require (Option.is_none crypto) "Pull-first conflict unexpectedly requested crypto";
  let committed =
    match Database.apply_authoritative database preparation ~decrypted:None with
    | Ok (Authoritative_applied commit) -> commit
    | Ok (Authoritative_deferred _) ->
      Alcotest.fail "first-cursor delete conflict was deferred"
    | Error (Authoritative_commit_persistence_failed message) ->
      Alcotest.failf "Pull-first persistence failed: %s" message
    | Error (Authoritative_commit_fatal_state message) ->
      Alcotest.failf "Pull-first publication failed: %s" message
    | Error _ -> Alcotest.fail "Pull-first authoritative commit returned a state error"
  in
  (match committed.terminal_receipts with
   | [ { receipt = Remote_won_receipt receipt
       ; transport_disposition = Retain_terminal_owner_until_response batch_id
       }
     ] ->
     T.require
       (Graph.Uuid.equal receipt.mutation_id mutation_id)
       "Remote_won receipt named the wrong mutation";
     T.require
       (receipt.reason = Proven_unexecuted)
       "Pull-first conflict used the wrong proof reason";
     T.require
       (Submission_batch_id.equal batch_id (submission_batch_id submitted))
       "terminal transport disposition named the wrong batch"
   | _ -> Alcotest.fail "Pull-first conflict omitted its retained terminal receipt");
  let snapshot = Database.current_snapshot database |> T.require_ok ~behavior in
  (match
     Database.get_outline_blocks snapshot [ T.authoritative_block_uuid ] |> T.require_ok ~behavior
   with
   | [ Present_block { value; _ } ] ->
     T.require
       (Int64.equal value.block.updated_at_ms 1_704_067_200_457L)
       "remote winner was not visible after optimistic delete rollback"
   | _ -> Alcotest.fail "remote winner remained hidden after delete conflict");
  Database.release_snapshot snapshot;
  T.require
    (sync_view_submissions (Database.inspect_sync database |> T.require_ok ~behavior) = [])
    "proven-unexecuted delete remained retryable";
  let sync = Database.inspect_sync database |> T.require_ok ~behavior in
  let rejected, crypto =
    Database.begin_outbox_transition
      database
      ~expected:(sync_view_token sync)
      (Reject_group
         { batch_id = submission_batch_id submitted
         ; resolution = Stale { through = cursor }
         })
    |> T.require_ok ~behavior
  in
  T.require (Option.is_none crypto) "late rejection unexpectedly requested crypto";
  let duplicate =
    Database.apply_outbox_transition database rejected ~encrypted:None
    |> T.require_ok ~behavior
  in
  T.require
    (duplicate.activity = Logically_inactive
     && duplicate.logical_change_summary = No_logical_change)
    "late rejection was not an idempotent terminal confirmation";
  let sync = Database.inspect_sync database |> T.require_ok ~behavior in
  let impossible_acceptance =
    Database.begin_outbox_transition
      database
      ~expected:(sync_view_token sync)
      (Accept_group
         { batch_id = submission_batch_id submitted
         ; barrier = { through = cursor; checksum = checksum "1111111111111111" }
         })
  in
  match impossible_acceptance with
  | Error (Outbox_transition_invalid _) -> ()
  | Error _ -> Alcotest.fail "late acceptance returned the wrong integrity error"
  | Ok _ -> Alcotest.fail "late acceptance contradicted proven non-execution"
;;

let stale_delete_resolves_to_no_change_after_equivalent_authoritative_delete database =
  let behavior = "Stale delete resolves after equivalent authoritative delete" in
  let mutation =
    Types.Delete_blocks
      { mutation_id = T.mutation_uuid 310; root = T.authoritative_block_uuid }
  in
  let local =
    match
      T.commit_mutation
        database
        ~expected:
          (T.delete_precondition database ~block:T.authoritative_block_uuid ~behavior)
        mutation
        ~behavior
    with
    | Local_committed commit -> commit
    | Local_existing _ -> Alcotest.fail "fresh delete fixture already existed"
  in
  let submitted = submit_one database local behavior in
  let sync = Database.inspect_sync database |> T.require_ok ~behavior in
  let rejected, _crypto =
    Database.begin_outbox_transition
      database
      ~expected:(sync_view_token sync)
      (Reject_group
         { batch_id = submission_batch_id submitted
         ; resolution = Stale { through = server_cursor 1 }
         })
    |> T.require_ok ~behavior
  in
  Database.apply_outbox_transition database rejected ~encrypted:None
  |> T.require_ok ~behavior
  |> ignore;
  let module Transit = Transit_core.Json in
  let module Codec = Transit_native.Transit.Json in
  let wire =
    submitted
    |> submission_batch_wires
    |> List.hd
    |> submission_wire_protected_transaction
    |> Codec.of_string
    |> (function
     | Transit.Array operations ->
       Transit.Array
         (List.filter
            (function
              | Transit.Array (_ :: Transit.Keyword "db/current-tx" :: _) -> false
              | _ -> true)
            operations)
     | _ -> Alcotest.fail "frozen delete wire is not a transaction array")
    |> Codec.to_string ~mode:Codec.Verbose
    |> encoded
  in
  let cursor = server_cursor 1 in
  let batch =
    authoritative_batch
      ~maximum_count:16
      ~maximum_bytes:4_096
      ~transactions:[ authoritative_transaction ~cursor ~transaction:wire ]
      ~through:cursor
      ~checksum:None
    |> T.require_ok ~behavior
  in
  let sync = Database.inspect_sync database |> T.require_ok ~behavior in
  let authoritative, request =
    match
      Database.begin_authoritative database ~expected:(sync_view_token sync) batch
      |> T.require_ok ~behavior
    with
    | authoritative, Some request -> authoritative, request
    | _ -> Alcotest.fail "equivalent protected delete omitted crypto request"
  in
  let plaintexts =
    Database.unprotection_ciphertexts request
    |> List.map (fun (id, ciphertext) ->
      ( id
      , fake_decrypted_plaintext
          ~message:"equivalent delete changed the protected envelope"
          ciphertext ))
  in
  let committed =
    match
      Database.apply_authoritative
        database
        authoritative
        ~decrypted:(Some (request, plaintexts))
      |> T.require_ok ~behavior
    with
    | Authoritative_applied commit -> commit
    | Authoritative_deferred _ -> Alcotest.fail "equivalent delete was deferred"
  in
  (match committed.terminal_receipts with
   | [ { receipt = No_change_receipt { mutation_id; _ }; _ } ]
     when Graph.Uuid.equal mutation_id local.mutation_id -> ()
   | _ -> Alcotest.fail "equivalent authoritative delete omitted No_change receipt");
  let final_sync = Database.inspect_sync database |> T.require_ok ~behavior in
  T.require
    (sync_view_submissions final_sync = [])
    "resolved Stale delete remained in the active outbox";
  T.require
    (committed.logical_change_summary = No_logical_change)
    "equivalent delete published a logical change"
;;

let stale_delete_without_conflict_becomes_blocked_at_barrier database =
  let behavior = "Stale delete without conflict becomes blocked at barrier" in
  let mutation =
    Types.Delete_blocks
      { mutation_id = T.mutation_uuid 315; root = T.authoritative_block_uuid }
  in
  let local =
    match
      T.commit_mutation
        database
        ~expected:
          (T.delete_precondition database ~block:T.authoritative_block_uuid ~behavior)
        mutation
        ~behavior
    with
    | Local_committed commit -> commit
    | Local_existing _ -> Alcotest.fail "fresh Stale fixture already existed"
  in
  let submitted = submit_one database local behavior in
  let batch_id = submission_batch_id submitted in
  let sync = Database.inspect_sync database |> T.require_ok ~behavior in
  let rejected, _ =
    Database.begin_outbox_transition
      database
      ~expected:(sync_view_token sync)
      (Reject_group { batch_id; resolution = Stale { through = server_cursor 1 } })
    |> T.require_ok ~behavior
  in
  Database.apply_outbox_transition database rejected ~encrypted:None
  |> T.require_ok ~behavior
  |> ignore;
  let module Transit = Transit_core.Json in
  let module Codec = Transit_native.Transit.Json in
  let wire =
    Codec.to_string
      ~mode:Codec.Verbose
      (Transit.Array
         [ Transit.Array
             [ Keyword "db/add"
             ; Keyword "db/current-tx"
             ; Keyword "logseq-overlay/unrelated"
             ; String "remote"
             ]
         ])
    |> encoded
  in
  let cursor = server_cursor 1 in
  let authoritative_batch =
    authoritative_batch
      ~maximum_count:16
      ~maximum_bytes:4_096
      ~transactions:[ authoritative_transaction ~cursor ~transaction:wire ]
      ~through:cursor
      ~checksum:None
    |> T.require_ok ~behavior
  in
  let sync = Database.inspect_sync database |> T.require_ok ~behavior in
  let preparation, _ =
    Database.begin_authoritative
      database
      ~expected:(sync_view_token sync)
      authoritative_batch
    |> T.require_ok ~behavior
  in
  let committed =
    match
      Database.apply_authoritative database preparation ~decrypted:None
      |> T.require_ok ~behavior
    with
    | Authoritative_applied commit -> commit
    | Authoritative_deferred _ -> Alcotest.fail "Stale catch-up was unexpectedly deferred"
  in
  T.require
    (List.exists (Graph.Uuid.equal local.mutation_id) committed.blocked_ids)
    "Stale barrier did not report the blocked mutation";
  let expected =
    Database.write_precondition ~blocks:[] ~pages:[] ~scopes:[] |> T.require_ok ~behavior
  in
  (match Database.commit_local database ~expected mutation |> T.require_ok ~behavior with
   | Local_existing (Existing_blocked { reason = Stale_barrier; _ }) -> ()
   | Local_existing _ -> Alcotest.fail "Stale barrier restored the wrong outcome"
   | Local_committed _ -> Alcotest.fail "Stale barrier allowed the same mutation ID again");
  let sync = Database.inspect_sync database |> T.require_ok ~behavior in
  let duplicate, _ =
    Database.begin_outbox_transition
      database
      ~expected:(sync_view_token sync)
      (Reject_group { batch_id; resolution = Stale { through = cursor } })
    |> T.require_ok ~behavior
  in
  Database.apply_outbox_transition database duplicate ~encrypted:None
  |> T.require_ok ~behavior
  |> fun commit ->
  T.require
    (commit.activity = Logically_inactive
     && commit.logical_change_summary = No_logical_change)
    "late Stale rejection was not idempotent"
;;

let accepted_member_terminalizes_at_its_authoritative_barrier_with
      ~behavior
      ~reorder_wire
      database
  =
  let mutation =
    Types.Save_block
      { mutation_id = T.mutation_uuid 320
      ; block = T.authoritative_block_uuid
      ; title = "Own accepted title"
      }
  in
  let local =
    match
      T.commit_mutation
        database
        ~expected:
          (T.delete_precondition database ~block:T.authoritative_block_uuid ~behavior)
        mutation
        ~behavior
    with
    | Local_committed commit -> commit
    | Local_existing _ -> Alcotest.fail "fresh accepted fixture already existed"
  in
  let submitted = submit_one database local behavior in
  let barrier = { through = server_cursor 1; checksum = checksum "1111111111111111" } in
  let sync = Database.inspect_sync database |> T.require_ok ~behavior in
  let accepted, _crypto =
    Database.begin_outbox_transition
      database
      ~expected:(sync_view_token sync)
      (Accept_group { batch_id = submission_batch_id submitted; barrier })
    |> T.require_ok ~behavior
  in
  Database.apply_outbox_transition database accepted ~encrypted:None
  |> T.require_ok ~behavior
  |> ignore;
  let wire =
    server_transaction ~mutation_id:local.mutation_id ~operation:"save-block" submitted
    |> reorder_wire
    |> encoded
  in
  let batch =
    authoritative_batch
      ~maximum_count:16
      ~maximum_bytes:4_096
      ~transactions:
        [ authoritative_transaction ~cursor:(server_cursor 1) ~transaction:wire ]
      ~through:(server_cursor 1)
      ~checksum:(Some (checksum "1111111111111111"))
    |> T.require_ok ~behavior
  in
  let sync = Database.inspect_sync database |> T.require_ok ~behavior in
  let authoritative, request =
    match
      Database.begin_authoritative database ~expected:(sync_view_token sync) batch
      |> T.require_ok ~behavior
    with
    | prepared, Some request -> prepared, request
    | _ -> Alcotest.fail "accepted protected title omitted crypto request"
  in
  let decrypted = decrypt_submitted_request request behavior in
  let committed =
    match
      Database.apply_authoritative database authoritative ~decrypted:(Some decrypted)
      |> T.require_ok ~behavior
    with
    | Authoritative_applied commit -> commit
    | Authoritative_deferred _ -> Alcotest.fail "accepted authoritative batch deferred"
  in
  (match committed.terminal_receipts with
   | [ { receipt = Applied_receipt { mutation_id; _ }; _ } ]
     when Graph.Uuid.equal mutation_id local.mutation_id -> ()
   | _ -> Alcotest.fail "accepted member omitted its Applied receipt");
  T.require
    (committed.logical_change_summary = No_logical_change)
    "own authoritative incorporation changed the logical projection";
  let final_sync = Database.inspect_sync database |> T.require_ok ~behavior in
  T.require
    (sync_view_submissions final_sync = [])
    "incorporated accepted member remained in the active outbox"
;;

let accepted_member_terminalizes_at_its_authoritative_barrier database =
  accepted_member_terminalizes_at_its_authoritative_barrier_with
    ~behavior:"accepted member terminalizes at authoritative barrier"
    ~reorder_wire:Fun.id
    database
;;

let accepted_member_allows_reordered_normalized_datoms database =
  accepted_member_terminalizes_at_its_authoritative_barrier_with
    ~behavior:"accepted member allows reordered normalized datoms"
    ~reorder_wire:reverse_transit_operations
    database
;;

let accepted_member_rejects_wrong_payload database =
  let behavior = "accepted member rejects wrong payload" in
  let mutation =
    Types.Save_block
      { mutation_id = T.mutation_uuid 323
      ; block = T.authoritative_block_uuid
      ; title = "Wrong digest title"
      }
  in
  let local =
    match
      T.commit_mutation
        database
        ~expected:
          (T.delete_precondition database ~block:T.authoritative_block_uuid ~behavior)
        mutation
        ~behavior
    with
    | Local_committed commit -> commit
    | Local_existing _ -> Alcotest.fail "fresh wrong-digest fixture already existed"
  in
  let submitted = submit_one database local behavior in
  let barrier = { through = server_cursor 1; checksum = checksum "1111111111111111" } in
  let sync = Database.inspect_sync database |> T.require_ok ~behavior in
  let accepted, _ =
    Database.begin_outbox_transition
      database
      ~expected:(sync_view_token sync)
      (Accept_group { batch_id = submission_batch_id submitted; barrier })
    |> T.require_ok ~behavior
  in
  Database.apply_outbox_transition database accepted ~encrypted:None
  |> T.require_ok ~behavior
  |> ignore;
  let module Transit = Transit_core.Json in
  let module Codec = Transit_native.Transit.Json in
  let envelope =
    Codec.to_string (Transit.Array [ Transit.Binary "iv"; Transit.Binary "wrong-digest" ])
  in
  let wire =
    Transit.Array
      [ Transit.Array
          [ Transit.Keyword "db/add"
          ; Transit.Array
              [ Transit.Keyword "block/uuid"
              ; Transit.Uuid (Graph.Uuid.to_string T.authoritative_block_uuid)
              ]
          ; Transit.Keyword "block/title"
          ; Transit.String envelope
          ]
      ; Transit.Array
          [ Transit.Keyword "db/add"
          ; Transit.Array
              [ Transit.Keyword "block/uuid"
              ; Transit.Uuid (Graph.Uuid.to_string T.authoritative_block_uuid)
              ]
          ; Transit.Keyword "block/updated-at"
          ; Transit.Int 1_704_067_200_000
          ]
      ]
    |> Codec.to_string ~mode:Codec.Verbose
    |> encoded
  in
  let batch =
    authoritative_batch
      ~maximum_count:16
      ~maximum_bytes:4_096
      ~transactions:
        [ authoritative_transaction ~cursor:(server_cursor 1) ~transaction:wire ]
      ~through:(server_cursor 1)
      ~checksum:(Some (checksum "1111111111111111"))
    |> T.require_ok ~behavior
  in
  let sync = Database.inspect_sync database |> T.require_ok ~behavior in
  let authoritative, request =
    match
      Database.begin_authoritative database ~expected:(sync_view_token sync) batch
      |> T.require_ok ~behavior
    with
    | authoritative, Some request -> authoritative, request
    | _ -> Alcotest.fail "wrong-digest transaction omitted crypto request"
  in
  let plaintexts =
    match Database.unprotection_ciphertexts request with
    | [ (id, protected) ] ->
      T.require (String.equal protected envelope) "wrong-digest envelope changed";
      [ id, "Contradictory title" ]
    | _ -> Alcotest.fail "wrong-digest transaction returned the wrong crypto count"
  in
  match
    Database.apply_authoritative
      database
      authoritative
      ~decrypted:(Some (request, plaintexts))
  with
  | Error (Authoritative_integrity_failure _) -> ()
  | Error _ -> Alcotest.fail "wrong payload returned the wrong integrity error"
  | Ok _ -> Alcotest.fail "accepted transaction trusted a mismatched payload"
;;

let accepted_member_rejects_extra_touched_fact database =
  let behavior = "accepted member rejects extra touched fact" in
  let mutation =
    Types.Save_block
      { mutation_id = T.mutation_uuid 324
      ; block = T.authoritative_block_uuid
      ; title = "Exact footprint title"
      }
  in
  let local =
    match
      T.commit_mutation
        database
        ~expected:
          (T.delete_precondition database ~block:T.authoritative_block_uuid ~behavior)
        mutation
        ~behavior
    with
    | Local_committed commit -> commit
    | Local_existing _ -> Alcotest.fail "fresh touched-footprint fixture already existed"
  in
  let submitted = submit_one database local behavior in
  let barrier = { through = server_cursor 1; checksum = checksum "1111111111111111" } in
  let sync = Database.inspect_sync database |> T.require_ok ~behavior in
  let accepted, _ =
    Database.begin_outbox_transition
      database
      ~expected:(sync_view_token sync)
      (Accept_group { batch_id = submission_batch_id submitted; barrier })
    |> T.require_ok ~behavior
  in
  Database.apply_outbox_transition database accepted ~encrypted:None
  |> T.require_ok ~behavior
  |> ignore;
  let module Transit = Transit_core.Json in
  let module Codec = Transit_native.Transit.Json in
  let wire =
    submitted
    |> submission_batch_wires
    |> List.hd
    |> submission_wire_protected_transaction
    |> Codec.of_string
    |> (function
     | Transit.Array operations ->
       Transit.Array
         (operations
          @ [ Transit.Array
                [ Transit.Keyword "db/add"
                ; Transit.Array
                    [ Transit.Keyword "block/uuid"
                    ; Transit.Uuid (Graph.Uuid.to_string T.reference_source_uuid)
                    ]
                ; Transit.Keyword "block/order"
                ; Transit.String "tampered-order"
                ]
            ])
     | _ -> Alcotest.fail "submitted save wire is not a transaction array")
    |> Codec.to_string ~mode:Codec.Verbose
    |> encoded
  in
  let batch =
    authoritative_batch
      ~maximum_count:16
      ~maximum_bytes:4_096
      ~transactions:
        [ authoritative_transaction ~cursor:(server_cursor 1) ~transaction:wire ]
      ~through:(server_cursor 1)
      ~checksum:(Some (checksum "1111111111111111"))
    |> T.require_ok ~behavior
  in
  let sync = Database.inspect_sync database |> T.require_ok ~behavior in
  let authoritative, request =
    match
      Database.begin_authoritative database ~expected:(sync_view_token sync) batch
      |> T.require_ok ~behavior
    with
    | authoritative, Some request -> authoritative, request
    | _ -> Alcotest.fail "touched-footprint transaction omitted crypto request"
  in
  let plaintexts =
    Database.unprotection_ciphertexts request
    |> List.map (fun (id, ciphertext) ->
      ( id
      , fake_decrypted_plaintext ~message:"touched-footprint envelope changed" ciphertext
      ))
  in
  match
    Database.apply_authoritative
      database
      authoritative
      ~decrypted:(Some (request, plaintexts))
  with
  | Error (Authoritative_integrity_failure _) -> ()
  | Error _ -> Alcotest.fail "extra touched fact returned the wrong integrity error"
  | Ok _ -> Alcotest.fail "accepted transaction exceeded its frozen touched footprint"
;;

let accepted_member_uses_intermediate_barrier_root database =
  let behavior = "accepted member uses its intermediate barrier root" in
  let mutation =
    Types.Save_block
      { mutation_id = T.mutation_uuid 321
      ; block = T.authoritative_block_uuid
      ; title = "Own intermediate title"
      }
  in
  let local =
    match
      T.commit_mutation
        database
        ~expected:
          (T.delete_precondition database ~block:T.authoritative_block_uuid ~behavior)
        mutation
        ~behavior
    with
    | Local_committed commit -> commit
    | Local_existing _ -> Alcotest.fail "fresh accepted fixture already existed"
  in
  let submitted = submit_one database local behavior in
  let barrier = { through = server_cursor 1; checksum = checksum "3131313131313131" } in
  let sync = Database.inspect_sync database |> T.require_ok ~behavior in
  let accepted, _ =
    Database.begin_outbox_transition
      database
      ~expected:(sync_view_token sync)
      (Accept_group { batch_id = submission_batch_id submitted; barrier })
    |> T.require_ok ~behavior
  in
  Database.apply_outbox_transition database accepted ~encrypted:None
  |> T.require_ok ~behavior
  |> ignore;
  let module Transit = Transit_core.Json in
  let module Codec = Transit_native.Transit.Json in
  let remote_title_wire title =
    Codec.to_string
      ~mode:Codec.Verbose
      (Transit.Array
         [ Transit.Array
             [ Transit.Keyword "db/add"
             ; Transit.Array
                 [ Transit.Keyword "block/uuid"
                 ; Transit.Uuid (Graph.Uuid.to_string T.authoritative_block_uuid)
                 ]
             ; Transit.Keyword "block/title"
             ; Transit.String title
             ]
         ])
    |> encoded
  in
  let batch =
    authoritative_batch
      ~maximum_count:16
      ~maximum_bytes:4_096
      ~transactions:
        [ authoritative_transaction
            ~cursor:(server_cursor 1)
            ~transaction:
              (encoded
                 (server_transaction
                    ~mutation_id:local.mutation_id
                    ~operation:"save-block"
                    submitted))
        ; authoritative_transaction
            ~cursor:(server_cursor 2)
            ~transaction:(remote_title_wire "remote-envelope")
        ]
      ~through:(server_cursor 2)
      ~checksum:None
    |> T.require_ok ~behavior
  in
  let sync = Database.inspect_sync database |> T.require_ok ~behavior in
  let preparation, request =
    match
      Database.begin_authoritative database ~expected:(sync_view_token sync) batch
      |> T.require_ok ~behavior
    with
    | preparation, Some request -> preparation, request
    | _ -> Alcotest.fail "protected barrier fixture omitted crypto request"
  in
  let plaintexts =
    match Database.unprotection_ciphertexts request with
    | [ (first, own_ciphertext); (second, _) ] ->
      [ ( first
        , fake_decrypted_plaintext
            ~message:"intermediate own envelope changed"
            own_ciphertext )
      ; second, "Later remote title"
      ]
    | _ -> Alcotest.fail "barrier fixture returned the wrong crypto item count"
  in
  let committed =
    match
      Database.apply_authoritative
        database
        preparation
        ~decrypted:(Some (request, plaintexts))
      |> T.require_ok ~behavior
    with
    | Authoritative_applied commit -> commit
    | Authoritative_deferred _ -> Alcotest.fail "accepted barrier fixture deferred"
  in
  (match committed.terminal_receipts with
   | [ { receipt = Applied_receipt { mutation_id; _ }; _ } ]
     when Graph.Uuid.equal mutation_id local.mutation_id -> ()
   | _ -> Alcotest.fail "intermediate barrier did not earn Applied receipt");
  let snapshot = Database.current_snapshot database |> T.require_ok ~behavior in
  (match
     Database.get_outline_blocks snapshot [ T.authoritative_block_uuid ] |> T.require_ok ~behavior
   with
   | [ Present_block { value; _ } ] ->
     T.require
       (String.equal value.block.title "Later remote title")
       "later authoritative transaction was not preserved"
   | _ -> Alcotest.fail "accepted barrier target disappeared");
  Database.release_snapshot snapshot
;;

let covered_acceptance_uses_combined_group_requirements database =
  let behavior = "covered acceptance uses combined ordered group requirements" in
  let save ordinal title =
    let mutation =
      Types.Save_block
        { mutation_id = T.mutation_uuid ordinal
        ; block = T.authoritative_block_uuid
        ; title
        }
    in
    match
      T.commit_mutation
        database
        ~expected:
          (T.delete_precondition database ~block:T.authoritative_block_uuid ~behavior)
        mutation
        ~behavior
    with
    | Local_committed commit -> mutation, commit
    | Local_existing _ -> Alcotest.fail "fresh grouped save already existed"
  in
  let first_mutation, first = save 322 "First grouped title" in
  let second_mutation, second = save 323 "Final grouped title" in
  let submit_preparation, request, _ =
    prepare_submit database [ first.mutation_id; second.mutation_id ] behavior
  in
  let submitted =
    Database.apply_outbox_transition
      database
      submit_preparation
      ~encrypted:(Some (protect request behavior))
    |> T.require_ok ~behavior
    |> fun commit -> Option.get commit.submission_batch
  in
  let wires = submission_batch_wires submitted in
  let group_checksum = checksum "4141414141414141" in
  let batch =
    authoritative_batch
      ~maximum_count:16
      ~maximum_bytes:4_096
      ~transactions:
        (List.combine [ first.mutation_id; second.mutation_id ] wires
         |> List.mapi (fun index (mutation_id, wire) ->
           authoritative_transaction
             ~cursor:(server_cursor (index + 1))
             ~transaction:
               (encoded
                  (server_normalized_transaction
                     ~mutation_id
                     ~operation:"save-block"
                     (submission_wire_protected_transaction wire)))))
      ~through:(server_cursor 2)
      ~checksum:(Some group_checksum)
    |> T.require_ok ~behavior
  in
  let sync = Database.inspect_sync database |> T.require_ok ~behavior in
  let preparation, request =
    match
      Database.begin_authoritative database ~expected:(sync_view_token sync) batch
      |> T.require_ok ~behavior
    with
    | preparation, Some request -> preparation, request
    | _ -> Alcotest.fail "grouped authoritative title omitted crypto request"
  in
  let decrypted = decrypt_submitted_request request behavior in
  let authoritative_commit =
    match
      Database.apply_authoritative database preparation ~decrypted:(Some decrypted)
      |> T.require_ok ~behavior
    with
    | Authoritative_applied commit -> commit
    | Authoritative_deferred _ -> Alcotest.fail "ordinary grouped Pull was deferred"
  in
  ignore authoritative_commit;
  let admission = Database.inspect_admission database |> T.require_ok ~behavior in
  T.require
    (admission.retained_origin_evidence_bytes > 0)
    "covered submission did not retain bounded origin evidence";
  let sync = Database.inspect_sync database |> T.require_ok ~behavior in
  let acceptance, _ =
    Database.begin_outbox_transition
      database
      ~expected:(sync_view_token sync)
      (Accept_group
         { batch_id = submission_batch_id submitted
         ; barrier = { through = server_cursor 2; checksum = group_checksum }
         })
    |> T.require_ok ~behavior
  in
  Database.apply_outbox_transition database acceptance ~encrypted:None
  |> T.require_ok ~behavior
  |> ignore;
  let assert_applied mutation =
    match
      Database.commit_local database ~expected:(T.empty_precondition ~behavior) mutation
      |> T.require_ok ~behavior
    with
    | Local_existing (Existing_applied _) -> ()
    | Local_existing _ -> Alcotest.fail "group member terminalized incorrectly"
    | Local_committed _ -> Alcotest.fail "group member lost its terminal receipt"
  in
  assert_applied first_mutation;
  assert_applied second_mutation
;;

let accepted_delete_rejects_missing_own_incorporation database =
  let behavior = "accepted delete rejects missing own incorporation" in
  let mutation =
    Types.Delete_blocks
      { mutation_id = T.mutation_uuid 330; root = T.authoritative_block_uuid }
  in
  let local =
    match
      T.commit_mutation
        database
        ~expected:
          (T.delete_precondition database ~block:T.authoritative_block_uuid ~behavior)
        mutation
        ~behavior
    with
    | Local_committed commit -> commit
    | Local_existing _ -> Alcotest.fail "fresh mismatch fixture already existed"
  in
  let submitted = submit_one database local behavior in
  let barrier = { through = server_cursor 1; checksum = checksum "2222222222222222" } in
  let sync = Database.inspect_sync database |> T.require_ok ~behavior in
  let accepted, _crypto =
    Database.begin_outbox_transition
      database
      ~expected:(sync_view_token sync)
      (Accept_group { batch_id = submission_batch_id submitted; barrier })
    |> T.require_ok ~behavior
  in
  Database.apply_outbox_transition database accepted ~encrypted:None
  |> T.require_ok ~behavior
  |> ignore;
  let module Transit = Transit_core.Json in
  let module Codec = Transit_native.Transit.Json in
  let wire =
    Transit.Array
      [ Transit.Array
          [ Transit.Keyword "db/add"
          ; Transit.Array
              [ Transit.Keyword "block/uuid"
              ; Transit.Uuid (Graph.Uuid.to_string T.authoritative_block_uuid)
              ]
          ; Transit.Keyword "block/updated-at"
          ; Transit.Int 1_704_067_200_789
          ]
      ]
    |> Codec.to_string ~mode:Codec.Verbose
    |> encoded
  in
  let batch =
    authoritative_batch
      ~maximum_count:16
      ~maximum_bytes:4_096
      ~transactions:
        [ authoritative_transaction ~cursor:(server_cursor 1) ~transaction:wire ]
      ~through:(server_cursor 1)
      ~checksum:(Some (checksum "2222222222222222"))
    |> T.require_ok ~behavior
  in
  let sync = Database.inspect_sync database |> T.require_ok ~behavior in
  let authoritative, _crypto =
    Database.begin_authoritative database ~expected:(sync_view_token sync) batch
    |> T.require_ok ~behavior
  in
  (match Database.apply_authoritative database authoritative ~decrypted:None with
   | Error (Authoritative_integrity_failure _) -> ()
   | Error _ -> Alcotest.fail "missing own delete returned the wrong integrity error"
   | Ok _ -> Alcotest.fail "accepted delete tolerated missing own incorporation");
  let snapshot = Database.current_snapshot database |> T.require_ok ~behavior in
  (match
     Database.get_outline_blocks snapshot [ T.authoritative_block_uuid ] |> T.require_ok ~behavior
   with
   | [ Missing_block _ ] -> ()
   | _ -> Alcotest.fail "failed integrity preparation changed the logical delete");
  Database.release_snapshot snapshot;
  let final_sync = Database.inspect_sync database |> T.require_ok ~behavior in
  match sync_view_submissions final_sync with
  | [ descriptor ] ->
    (match descriptor.state with
     | Accepted_pending_authoritative _ -> ()
     | _ -> Alcotest.fail "integrity failure changed accepted delete state")
  | _ -> Alcotest.fail "integrity failure changed accepted delete cardinality"
;;

let accepted_delete_allows_server_normalized_order database =
  let behavior = "accepted delete allows server normalized order" in
  let module Transit = Transit_core.Json in
  let module Codec = Transit_native.Transit.Json in
  let reaction = T.mutation_uuid 332 in
  let add = T.status_add (Transit.String "reaction") in
  T.apply_test_transaction database ~cursor:1
    [ add "block/uuid" (Transit.Uuid (Graph.Uuid.to_string reaction))
    ; add "logseq.property.reaction/emoji-id" (Transit.String "eyes")
    ; add "logseq.property.reaction/target" (T.status_lookup T.authoritative_block_uuid)
    ];
  let mutation =
    Types.Delete_blocks
      { mutation_id = T.mutation_uuid 331; root = T.authoritative_block_uuid }
  in
  let local =
    match
      T.commit_mutation
        database
        ~expected:
          (T.delete_precondition database ~block:T.authoritative_block_uuid ~behavior)
        mutation
        ~behavior
    with
    | Local_committed commit -> commit
    | Local_existing _ -> Alcotest.fail "fresh normalized delete fixture already existed"
  in
  let submitted = submit_one database local behavior in
  let barrier = { through = server_cursor 2; checksum = checksum "2323232323232323" } in
  let sync = Database.inspect_sync database |> T.require_ok ~behavior in
  let accepted, _crypto =
    Database.begin_outbox_transition
      database
      ~expected:(sync_view_token sync)
      (Accept_group { batch_id = submission_batch_id submitted; barrier })
    |> T.require_ok ~behavior
  in
  Database.apply_outbox_transition database accepted ~encrypted:None
  |> T.require_ok ~behavior
  |> ignore;
  let wire =
    let transaction =
      server_transaction
        ~mutation_id:local.mutation_id
        ~operation:"delete-blocks"
        submitted
    in
    match Codec.of_string transaction with
    | Transit.Array operations ->
      let is_updated_at = function
        | Transit.Array
            [ Transit.Keyword ("db/add" | "db/retract")
            ; _
            ; Transit.Keyword "block/updated-at"
            ; _
            ; _
            ] -> true
        | _ -> false
      in
      let updated_at, rest = List.partition is_updated_at operations in
      let cleanup = Transit.Array [Transit.Keyword "db/retractEntity"; T.status_lookup reaction] in
      Codec.to_string ~mode:Codec.Verbose (Transit.Array (updated_at @ rest @ [cleanup]))
      |> encoded
    | _ -> Alcotest.fail "submitted delete was not a Transit array"
  in
  let batch =
    authoritative_batch
      ~maximum_count:16
      ~maximum_bytes:4_096
      ~transactions:
        [ authoritative_transaction ~cursor:barrier.through ~transaction:wire ]
      ~through:barrier.through
      ~checksum:(Some barrier.checksum)
    |> T.require_ok ~behavior
  in
  let sync = Database.inspect_sync database |> T.require_ok ~behavior in
  let authoritative, crypto =
    Database.begin_authoritative database ~expected:(sync_view_token sync) batch
    |> T.require_ok ~behavior
  in
  let decrypted =
    Option.map (fun request -> decrypt_submitted_request request behavior) crypto
  in
  let committed =
    match Database.apply_authoritative database authoritative ~decrypted with
    | Ok (Authoritative_applied commit) -> commit
    | Ok (Authoritative_deferred _) ->
      Alcotest.fail "accepted normalized delete was deferred"
    | Error _ -> Alcotest.fail "accepted normalized delete failed integrity validation"
  in
  (match committed.terminal_receipts with
   | [ { receipt = Applied_receipt { mutation_id; _ }; _ } ]
     when Graph.Uuid.equal mutation_id local.mutation_id -> ()
   | _ -> Alcotest.fail "normalized delete omitted its applied receipt");
  let final_sync = Database.inspect_sync database |> T.require_ok ~behavior in
  T.require
    (sync_view_submissions final_sync = [])
    "normalized delete remained in the active outbox"
;;

let accepted_default_property_delete_settles_holder_replacement database =
  let behavior = "accepted default-property delete settles holder replacement" in
  let mutation_id = T.mutation_uuid 4901 in
  let mutation = Delete_blocks { mutation_id; root = T.default_value_uuid } in
  let local =
    match T.commit_mutation database
            ~expected:(T.delete_precondition database ~block:T.default_value_uuid ~behavior)
            mutation ~behavior
    with
    | Local_committed commit -> commit
    | Local_existing _ -> Alcotest.fail "fresh property-value delete already existed"
  in
  let submitted = submit_one database local behavior in
  let cursor = server_cursor 1 in
  let barrier = { through = cursor; checksum = checksum "2323232323232323" } in
  let inspect () = Database.inspect_sync database |> T.require_ok ~behavior in
  let accepted, _ =
    Database.begin_outbox_transition database ~expected:(sync_view_token (inspect ()))
      (Accept_group { batch_id = submission_batch_id submitted; barrier })
    |> T.require_ok ~behavior
  in
  Database.apply_outbox_transition database accepted ~encrypted:None
  |> T.require_ok ~behavior
  |> ignore;
  let wire = server_transaction ~mutation_id ~operation:"delete-blocks" submitted in
  let committed = commit_plain_authoritative database ~cursor wire behavior in
  (match committed.terminal_receipts with
   | [ { receipt = Applied_receipt receipt; _ } ]
     when Graph.Uuid.equal receipt.mutation_id mutation_id -> ()
   | _ -> Alcotest.fail "holder replacement did not settle the accepted delete");
  let sync = inspect () in
  T.require (Server_cursor.equal (sync_view_checkpoint sync) cursor && sync_view_submissions sync = [])
    "accepted property-value delete did not advance the cursor and clear the outbox"
;;

let accepted_delete_replays_server_cleanup_after_reopen () =
  let behavior = "accepted delete replays server cleanup after reopen" in
  let module Transit = Transit_core.Json in
  let module Codec = Transit_native.Transit.Json in
  with_reopenable_mirror ~behavior (fun _path reopen database ->
    let source = T.status_lookup T.reference_source_uuid in
    let target = T.status_lookup T.authoritative_block_uuid in
    let retained = T.status_lookup T.default_value_uuid in
    let history_uuid = T.mutation_uuid 4900 in
    let history = Transit.String "deleted-block-history" in
    T.apply_test_transaction database ~cursor:1
      [ T.status_add source "block/refs" retained
      ; T.status_add source "block/refs" (T.status_lookup T.property_holder_uuid)
      ; T.status_add history "block/uuid" (Transit.Uuid (Graph.Uuid.to_string history_uuid))
      ; T.status_add history "block/created-at" (Transit.Int 1_704_067_200_000)
      ; T.status_add history "logseq.property.history/block" target
      ; T.status_add history "logseq.property.history/ref-value" retained
      ];
    let mutation_id = T.mutation_uuid 334 in
    let mutation = Delete_blocks { mutation_id; root = T.authoritative_block_uuid } in
    let local =
      match T.commit_mutation database
              ~expected:(T.delete_precondition database ~block:T.authoritative_block_uuid ~behavior)
              mutation ~behavior with
      | Local_committed commit -> commit
      | Local_existing _ -> Alcotest.fail "fresh delete already existed"
    in
    let submitted = submit_one database local behavior in
    let barrier = { through = server_cursor 2; checksum = checksum "2323232323232323" } in
    let inspect database = Database.inspect_sync database |> T.require_ok ~behavior in
    let accepted, _ =
      Database.begin_outbox_transition database ~expected:(sync_view_token (inspect database))
        (Accept_group { batch_id = submission_batch_id submitted; barrier })
      |> T.require_ok ~behavior
    in
    Database.apply_outbox_transition database accepted ~encrypted:None
    |> T.require_ok ~behavior
    |> ignore;
    Database.close database |> T.require_ok ~behavior;
    let database = reopen () in
    let operations =
      match Codec.of_string (server_transaction ~mutation_id ~operation:"delete-blocks" submitted) with
      | Transit.Array operations ->
        List.map
          (function
            | Transit.Array [ Keyword "db.fn/retractAttribute"; entity; Keyword "block/refs" ]
              when entity = source ->
              Transit.Array [ Keyword "db/retract"; source; Keyword "block/refs"; target; Int 1 ]
            | operation -> operation)
          operations
      | _ -> Alcotest.fail "submitted delete was not a Transit array"
    in
    let through = server_cursor 3 in
    let apply operations =
      let transaction =
        Codec.to_string ~mode:Codec.Verbose (Transit.Array operations)
        |> encoded ~maximum_bytes:4_096
      in
      let batch =
        authoritative_batch ~maximum_count:16 ~maximum_bytes:4_096
          ~transactions:[ authoritative_transaction ~cursor:barrier.through ~transaction
                        ; authoritative_transaction ~cursor:through ~transaction:(encoded "[]")
                        ]
          ~through ~checksum:(Some barrier.checksum)
        |> T.require_ok ~behavior
      in
      let prepared, crypto =
        Database.begin_authoritative database ~expected:(sync_view_token (inspect database)) batch
        |> T.require_ok ~behavior
      in
      let decrypted = Option.map (fun request -> decrypt_submitted_request request behavior) crypto in
      Database.apply_authoritative database prepared ~decrypted
    in
    let history_retract =
      Transit.Array [ Keyword "db/retractEntity"; T.status_lookup history_uuid ]
    in
    (match apply (operations @ [ history_retract ]) with
     | Ok (Authoritative_applied { terminal_receipts = [ { receipt = Applied_receipt receipt; _ } ]; _ })
       when Graph.Uuid.equal receipt.mutation_id mutation_id -> ()
     | Error (Authoritative_integrity_failure detail) -> Alcotest.fail detail
     | _ -> Alcotest.fail "normalized delete did not settle");
    Database.close database |> T.require_ok ~behavior;
    let final_sync = inspect (reopen ()) in
    T.require
      (Server_cursor.equal (sync_view_checkpoint final_sync) through
       && sync_view_submissions final_sync = [])
      "normalized delete did not persist its checkpoint and settled outbox")
;;

let queued_delete_yields_to_remote_change_before_submission database =
  let behavior = "queued delete yields to remote change before submission" in
  let mutation =
    Types.Delete_blocks
      { mutation_id = T.mutation_uuid 340; root = T.authoritative_block_uuid }
  in
  let local =
    match
      T.commit_mutation
        database
        ~expected:
          (T.delete_precondition database ~block:T.authoritative_block_uuid ~behavior)
        mutation
        ~behavior
    with
    | Local_committed commit -> commit
    | Local_existing _ -> Alcotest.fail "fresh remote-won fixture already existed"
  in
  let module Transit = Transit_core.Json in
  let module Codec = Transit_native.Transit.Json in
  let wire =
    Transit.Array
      [ Transit.Array
          [ Transit.Keyword "db/add"
          ; Transit.Array
              [ Transit.Keyword "block/uuid"
              ; Transit.Uuid (Graph.Uuid.to_string T.authoritative_block_uuid)
              ]
          ; Transit.Keyword "block/updated-at"
          ; Transit.Int 1_704_067_200_999
          ]
      ]
    |> Codec.to_string ~mode:Codec.Verbose
    |> encoded
  in
  let batch =
    authoritative_batch
      ~maximum_count:16
      ~maximum_bytes:4_096
      ~transactions:
        [ authoritative_transaction ~cursor:(server_cursor 1) ~transaction:wire ]
      ~through:(server_cursor 1)
      ~checksum:None
    |> T.require_ok ~behavior
  in
  let sync = Database.inspect_sync database |> T.require_ok ~behavior in
  let authoritative, _crypto =
    Database.begin_authoritative database ~expected:(sync_view_token sync) batch
    |> T.require_ok ~behavior
  in
  let committed =
    match
      Database.apply_authoritative database authoritative ~decrypted:None
      |> T.require_ok ~behavior
    with
    | Authoritative_applied commit -> commit
    | Authoritative_deferred _ -> Alcotest.fail "queued delete conflict was deferred"
  in
  (match committed.terminal_receipts with
   | [ { receipt = Remote_won_receipt receipt
       ; transport_disposition = No_transport_owner
       }
     ]
     when Graph.Uuid.equal receipt.mutation_id local.mutation_id
          && receipt.reason = Before_submission -> ()
   | _ -> Alcotest.fail "queued delete conflict omitted Remote_won receipt");
  let snapshot = Database.current_snapshot database |> T.require_ok ~behavior in
  (match
     Database.get_outline_blocks snapshot [ T.authoritative_block_uuid ] |> T.require_ok ~behavior
   with
   | [ Present_block { value; _ } ] ->
     T.require
       (value.block.updated_at_ms = 1_704_067_200_999L)
       "Remote_won did not reveal the remote block"
   | _ -> Alcotest.fail "queued delete continued to hide remote state");
  Database.release_snapshot snapshot;
  let final_sync = Database.inspect_sync database |> T.require_ok ~behavior in
  T.require
    (sync_view_submissions final_sync = [])
    "Remote_won delete remained in the active outbox";
  match
    Database.commit_local database ~expected:(T.empty_precondition ~behavior) mutation
    |> T.require_ok ~behavior
  with
  | Local_existing (Existing_remote_won receipt) when receipt.reason = Before_submission
    -> ()
  | _ -> Alcotest.fail "same-ID lookup lost Remote_won history"
;;

let queued_default_property_delete_detects_new_holder database =
  let behavior = "queued default-property delete detects a new holder" in
  let mutation =
    Types.Delete_blocks { mutation_id = T.mutation_uuid 341; root = T.default_value_uuid }
  in
  let local =
    match
      T.commit_mutation
        database
        ~expected:(T.delete_precondition database ~block:T.default_value_uuid ~behavior)
        mutation
        ~behavior
    with
    | Local_committed commit -> commit
    | Local_existing _ -> Alcotest.fail "fresh default-property delete already existed"
  in
  let module Transit = Transit_core.Json in
  let module Codec = Transit_native.Transit.Json in
  let holder = Transit.String "remote-default-property-holder" in
  let lookup uuid =
    Transit.Array
      [ Transit.Keyword "block/uuid"; Transit.Uuid (Graph.Uuid.to_string uuid) ]
  in
  let add attribute value =
    Transit.Array [ Transit.Keyword "db/add"; holder; Transit.Keyword attribute; value ]
  in
  let wire =
    Transit.Array
      [ add "block/uuid" (Transit.Uuid "44444444-4444-4444-8444-444444444441")
      ; add "block/parent" (lookup T.page_uuid)
      ; add "block/page" (lookup T.page_uuid)
      ; add "block/order" (Transit.String "a00000006")
      ; add "test.property/default" (lookup T.default_value_uuid)
      ]
    |> Codec.to_string ~mode:Codec.Verbose
    |> encoded
  in
  let batch =
    authoritative_batch
      ~maximum_count:16
      ~maximum_bytes:4_096
      ~transactions:
        [ authoritative_transaction ~cursor:(server_cursor 1) ~transaction:wire ]
      ~through:(server_cursor 1)
      ~checksum:None
    |> T.require_ok ~behavior
  in
  let sync = Database.inspect_sync database |> T.require_ok ~behavior in
  let preparation, crypto =
    Database.begin_authoritative database ~expected:(sync_view_token sync) batch
    |> T.require_ok ~behavior
  in
  T.require (Option.is_none crypto) "default-property holder change requested crypto";
  let committed =
    match
      Database.apply_authoritative database preparation ~decrypted:None
      |> T.require_ok ~behavior
    with
    | Authoritative_applied commit -> commit
    | Authoritative_deferred _ ->
      Alcotest.fail "queued default-property delete was deferred"
  in
  match committed.terminal_receipts with
  | [ { receipt = Remote_won_receipt receipt; transport_disposition = No_transport_owner }
    ]
    when Graph.Uuid.equal receipt.mutation_id local.mutation_id
         && List.mem
              (Auxiliary_write_footprint_changed Default_property_holder)
              (delete_conflict_kinds receipt.conflicts) -> ()
  | _ -> Alcotest.fail "new default-property holder did not terminalize queued delete"
;;

let submitted_save_retains_required_block_shadow database =
  let behavior = "submitted save retains its required block shadow" in
  let mutation =
    Types.Save_block
      { mutation_id = T.mutation_uuid 342
      ; block = T.authoritative_block_uuid
      ; title = "Frozen submitted title"
      }
  in
  let local =
    match
      T.commit_mutation
        database
        ~expected:(block_precondition database T.authoritative_block_uuid behavior)
        mutation
        ~behavior
    with
    | Local_committed commit -> commit
    | Local_existing _ -> Alcotest.fail "fresh shadow fixture mutation already existed"
  in
  ignore (submit_one database local behavior);
  let module Transit = Transit_core.Json in
  let module Codec = Transit_native.Transit.Json in
  let wire =
    Transit.Array
      [ Transit.Array
          [ Transit.Keyword "db/retractEntity"
          ; Transit.Array
              [ Transit.Keyword "block/uuid"
              ; Transit.Uuid (Graph.Uuid.to_string T.authoritative_block_uuid)
              ]
          ]
      ]
    |> Codec.to_string ~mode:Codec.Verbose
  in
  ignore (commit_plain_authoritative database ~cursor:(server_cursor 1) wire behavior);
  let snapshot = Database.current_snapshot database |> T.require_ok ~behavior in
  Fun.protect
    ~finally:(fun () -> Database.release_snapshot snapshot)
    (fun () ->
       (match
          Database.get_outline_blocks snapshot [ T.authoritative_block_uuid ]
          |> T.require_ok ~behavior
        with
        | [ Present_block { value; _ } ] ->
          T.require
            (String.equal value.block.title "Frozen submitted title")
            "submitted title disappeared with its authoritative entity"
        | _ -> Alcotest.fail "submitted block shadow was not visible");
       (match
          Database.get_structure
            snapshot
            (Children { parent = T.page_uuid; limit = 200; cursor = None })
          |> T.require_ok ~behavior
        with
        | Children_result { items; _ } ->
          T.require
            (List.exists
               (fun (item : child_member) ->
                  Graph.Uuid.equal item.block.block.uuid T.authoritative_block_uuid)
               items)
            "submitted block shadow lost its required parent membership"
        | Page_tree_result _ -> Alcotest.fail "children query returned a page tree");
       match
         Database.get_structure
           snapshot
           (Page_tree
              { page = T.page_uuid; maximum_depth = 1; limit = 200; cursor = None })
         |> T.require_ok ~behavior
       with
       | Page_tree_result { items; _ } ->
         let item =
           List.find
             (fun (item : tree_member) ->
                Graph.Uuid.equal item.block.block.uuid T.authoritative_block_uuid)
             items
         in
         (match
            Database.get_outline_blocks snapshot [ T.authoritative_block_uuid ]
            |> T.require_ok ~behavior
          with
          | [ Present_block { value; revision } ] ->
            T.require
              (value = item.block && revision = item.revision)
              "page tree lost submitted shadow content or revision"
          | _ -> Alcotest.fail "submitted point shadow is missing")
       | Children_result _ -> Alcotest.fail "page tree query returned children")
;;

let queued_delete_detects_new_remote_descendant database =
  let behavior = "queued delete detects a new remote descendant" in
  let mutation =
    Types.Delete_blocks
      { mutation_id = T.mutation_uuid 341; root = T.authoritative_block_uuid }
  in
  ignore
    (T.commit_mutation
       database
       ~expected:
         (T.delete_precondition database ~block:T.authoritative_block_uuid ~behavior)
       mutation
       ~behavior);
  let module Transit = Transit_core.Json in
  let module Codec = Transit_native.Transit.Json in
  let entity = Transit.String "remote-descendant" in
  let lookup uuid =
    Transit.Array
      [ Transit.Keyword "block/uuid"; Transit.Uuid (Graph.Uuid.to_string uuid) ]
  in
  let wire =
    Transit.Array
      [ Transit.Array
          [ Transit.Keyword "db/add"
          ; entity
          ; Transit.Keyword "block/uuid"
          ; Transit.Uuid (Graph.Uuid.to_string T.missing_block_uuid)
          ]
      ; Transit.Array
          [ Transit.Keyword "db/add"
          ; entity
          ; Transit.Keyword "block/parent"
          ; lookup T.authoritative_block_uuid
          ]
      ; Transit.Array
          [ Transit.Keyword "db/add"
          ; entity
          ; Transit.Keyword "block/page"
          ; lookup T.page_uuid
          ]
      ; Transit.Array
          [ Transit.Keyword "db/add"
          ; entity
          ; Transit.Keyword "block/order"
          ; Transit.String "a00000001.00000000"
          ]
      ]
    |> Codec.to_string ~mode:Codec.Verbose
  in
  let committed =
    commit_plain_authoritative database ~cursor:(server_cursor 1) wire behavior
  in
  match committed.terminal_receipts with
  | [ { receipt = Remote_won_receipt receipt; _ } ] ->
    T.require
      (List.mem Descendant_closure_changed (delete_conflict_kinds receipt.conflicts))
      "new descendant conflict omitted Descendant_closure_changed"
  | _ -> Alcotest.fail "new descendant did not resolve queued delete as Remote_won"
;;

let submit_group database commits behavior =
  let ids = List.map (fun (commit : local_commit) -> commit.mutation_id) commits in
  let prepared, request, _ = prepare_submit database ids behavior in
  let protected_values = protect request behavior in
  Database.apply_outbox_transition database prepared ~encrypted:(Some protected_values)
  |> T.require_ok ~behavior
  |> fun commit -> Option.get commit.submission_batch
;;

let partial_rejection_preserves_prefix_and_retries_independent_suffix database =
  let behavior = "partial rejection preserves prefix and retries independent suffix" in
  let first_uuid = T.uuid "55555555-5555-4555-8555-555555555551" in
  let second_uuid = T.uuid "55555555-5555-4555-8555-555555555552" in
  let third_uuid = T.uuid "55555555-5555-4555-8555-555555555553" in
  let first = commit_insert database ~ordinal:280 ~uuid:first_uuid behavior in
  let second = commit_insert database ~ordinal:281 ~uuid:second_uuid behavior in
  let third = commit_insert database ~ordinal:282 ~uuid:third_uuid behavior in
  let original = submit_group database [ first; second; third ] behavior in
  let original_wires = submission_batch_wires original in
  let third_bytes =
    original_wires
    |> List.find (fun wire ->
      Graph.Uuid.equal (submission_wire_mutation_id wire) third.mutation_id)
    |> submission_wire_protected_transaction
  in
  let view = Database.inspect_sync database |> T.require_ok ~behavior in
  let partition =
    { accepted_prefix = [ first.mutation_id ]
    ; failed_member = Some second.mutation_id
    ; unexecuted_suffix = [ third.mutation_id ]
    ; acceptance_barrier =
        Some { through = server_cursor 1; checksum = checksum "prefix" }
    ; missing_uuids = []
    ; diagnostics = [ "deterministic partial rejection" ]
    }
  in
  let prepared, crypto =
    Database.begin_outbox_transition
      database
      ~expected:(sync_view_token view)
      (Reject_group
         { batch_id = submission_batch_id original
         ; resolution = Definitive { reason = Invalid_request; partition }
         })
    |> T.require_ok ~behavior
  in
  T.require (Option.is_none crypto) "partial rejection requested crypto";
  let rejected =
    Database.apply_outbox_transition database prepared ~encrypted:None
    |> T.require_ok ~behavior
  in
  let retry =
    match rejected.submission_batch with
    | Some retry -> retry
    | None -> Alcotest.fail "partial rejection omitted independent suffix retry batch"
  in
  T.require
    (not
       (Submission_batch_id.equal
          (submission_batch_id original)
          (submission_batch_id retry)))
    "partial rejection reused the original batch ID";
  (match submission_batch_wires retry with
   | [ wire ] ->
     T.require
       (Graph.Uuid.equal (submission_wire_mutation_id wire) third.mutation_id)
       "retry batch contains the wrong suffix member";
     T.require
       (String.equal (submission_wire_protected_transaction wire) third_bytes)
       "partial rejection changed frozen suffix bytes"
   | _ -> Alcotest.fail "retry batch cardinality does not match independent suffix");
  let state_of id =
    Database.inspect_sync database
    |> T.require_ok ~behavior
    |> sync_view_submissions
    |> List.find (fun descriptor -> Graph.Uuid.equal descriptor.mutation_id id)
    |> fun descriptor -> descriptor.state
  in
  (match state_of first.mutation_id with
   | Accepted_pending_authoritative batch
     when Submission_batch_id.equal batch (submission_batch_id original) -> ()
   | _ -> Alcotest.fail "accepted prefix did not retain the original batch");
  T.require (state_of second.mutation_id = Blocked) "failed member did not become Blocked";
  (match state_of third.mutation_id with
   | Submitted batch when Submission_batch_id.equal batch (submission_batch_id retry) ->
     ()
   | _ -> Alcotest.fail "independent suffix did not enter its retry group");
  let snapshot = Database.current_snapshot database |> T.require_ok ~behavior in
  (match
     Database.get_outline_blocks snapshot [ first_uuid; second_uuid; third_uuid ]
     |> T.require_ok ~behavior
   with
   | [ Present_block _; Missing_block _; Present_block _ ] -> ()
   | _ ->
     Alcotest.fail "partial rejection exposed an intermediate or incorrect projection");
  Database.release_snapshot snapshot
;;

let invalid_partial_rejection_partition_fails_before_durability database =
  let behavior = "invalid partial rejection partition fails before durability" in
  let first =
    commit_insert
      database
      ~ordinal:290
      ~uuid:(T.uuid "55555555-5555-4555-8555-555555555561")
      behavior
  in
  let second =
    commit_insert
      database
      ~ordinal:291
      ~uuid:(T.uuid "55555555-5555-4555-8555-555555555562")
      behavior
  in
  let original = submit_group database [ first; second ] behavior in
  let before = Database.inspect_sync database |> T.require_ok ~behavior in
  let invalid =
    { accepted_prefix = [ second.mutation_id ]
    ; failed_member = Some first.mutation_id
    ; unexecuted_suffix = []
    ; acceptance_barrier =
        Some { through = server_cursor 1; checksum = checksum "invalid" }
    ; missing_uuids = []
    ; diagnostics = []
    }
  in
  (match
     Database.begin_outbox_transition
       database
       ~expected:(sync_view_token before)
       (Reject_group
          { batch_id = submission_batch_id original
          ; resolution = Definitive { reason = Invalid_request; partition = invalid }
          })
   with
   | Error (Outbox_transition_invalid _) -> ()
   | Error _ -> Alcotest.fail "invalid partition returned the wrong error"
   | Ok _ -> Alcotest.fail "non-prefix rejection partition was prepared");
  let after = Database.inspect_sync database |> T.require_ok ~behavior in
  T.require
    (sync_token_equal (sync_view_token before) (sync_view_token after))
    "invalid partition changed durable sync state"
;;

let partial_rejection_blocks_suffix_dependent_on_failed_insert database =
  let behavior = "partial rejection blocks suffix dependent on failed insert" in
  let inserted = commit_insert database ~ordinal:300 ~uuid:T.block_uuid behavior in
  let edited =
    match
      T.commit_mutation
        database
        ~expected:(block_precondition database T.block_uuid behavior)
        (T.save_block ~ordinal:301 ~title:"Depends on insert" ())
        ~behavior
    with
    | Local_committed commit -> commit
    | Local_existing _ -> Alcotest.fail "fresh dependent mutation already existed"
  in
  let original = submit_group database [ inserted; edited ] behavior in
  let view = Database.inspect_sync database |> T.require_ok ~behavior in
  let partition =
    { accepted_prefix = []
    ; failed_member = Some inserted.mutation_id
    ; unexecuted_suffix = [ edited.mutation_id ]
    ; acceptance_barrier = None
    ; missing_uuids = [ T.block_uuid ]
    ; diagnostics = [ "suffix target was introduced by failed member" ]
    }
  in
  let prepared, crypto =
    Database.begin_outbox_transition
      database
      ~expected:(sync_view_token view)
      (Reject_group
         { batch_id = submission_batch_id original
         ; resolution = Definitive { reason = Missing_dependencies; partition }
         })
    |> T.require_ok ~behavior
  in
  T.require (Option.is_none crypto) "dependent rejection requested crypto";
  let committed =
    Database.apply_outbox_transition database prepared ~encrypted:None
    |> T.require_ok ~behavior
  in
  T.require
    (Option.is_none committed.submission_batch)
    "dependent suffix was incorrectly returned as a retry batch";
  let states =
    Database.inspect_sync database
    |> T.require_ok ~behavior
    |> sync_view_submissions
    |> List.map (fun descriptor -> descriptor.state)
  in
  T.require
    (states = [ Blocked; Blocked ])
    "failed member and dependent suffix did not become atomically Blocked";
  let snapshot = Database.current_snapshot database |> T.require_ok ~behavior in
  (match Database.get_outline_blocks snapshot [ T.block_uuid ] |> T.require_ok ~behavior with
   | [ Missing_block _ ] -> ()
   | _ -> Alcotest.fail "dependent suffix remained in the logical projection");
  Database.release_snapshot snapshot
;;

let reopened_submission_does_not_reuse_terminal_batch () =
  let behavior = "reopened submission does not reuse a terminal batch" in
  T.with_temp_directory "overlay-batch-reopen-" (fun support ->
    ignore (T.seed_mirror support);
    let dependencies = T.dependencies ~behavior in
    Eio_main.run (fun _ ->
      Eio.Switch.run (fun sw ->
        let open_database () =
          let inspection =
            Database.inspect_mirror
              ~application_support_directory:support
              ~graph_id:T.graph_uuid
            |> T.require_ok ~behavior
          in
          Database.open_ ~sw dependencies inspection ~graph_name:"oracle-graph"
          |> T.require_ok ~behavior
        in
        let first = open_database () in
        let old_id = ref None in
        accepted_member_terminalizes_at_its_authoritative_barrier_with
          ~behavior
          ~reorder_wire:(fun wire ->
            let view = Database.inspect_sync first |> T.require_ok ~behavior in
            (match sync_view_submissions view with
             | [ { state = Accepted_pending_authoritative id; _ } ] -> old_id := Some id
             | _ -> Alcotest.fail "first batch lost its acceptance owner");
            wire)
          first;
        Database.close first |> T.require_ok ~behavior;
        let second = open_database () in
        Fun.protect
          ~finally:(fun () -> ignore (Database.close second))
          (fun () ->
             let local =
               T.commit_mutation
                 second
                 ~expected:
                   (T.delete_precondition
                      second
                      ~block:T.authoritative_block_uuid
                      ~behavior)
                 (Save_block
                    { mutation_id = T.mutation_uuid 321
                    ; block = T.authoritative_block_uuid
                    ; title = "After reopen"
                    })
                 ~behavior
             in
             let local =
               match local with
               | Local_committed commit -> commit
               | Local_existing _ -> Alcotest.fail "new edit already existed"
             in
             let batch = submit_one second local behavior in
             let old_id = Option.get !old_id in
             T.require
               (not (Submission_batch_id.equal old_id (submission_batch_id batch)))
               "reopen reused a batch ID retained by a terminal receipt";
             let view = Database.inspect_sync second |> T.require_ok ~behavior in
             let late, _ =
               Database.begin_outbox_transition
                 second
                 ~expected:(sync_view_token view)
                 (Accept_group
                    { batch_id = old_id
                    ; barrier =
                        { through = server_cursor 1
                        ; checksum = checksum "1111111111111111"
                        }
                    })
               |> T.require_ok ~behavior
             in
             ignore
               (Database.apply_outbox_transition second late ~encrypted:None
                |> T.require_ok ~behavior);
             let after = Database.inspect_sync second |> T.require_ok ~behavior in
             T.require
               (sync_view_submissions view = sync_view_submissions after)
               "old terminal acknowledgement changed the reopened submission"))))
;;

let stale_view database behavior =
  Database.inspect_sync database |> T.require_ok ~behavior
;;

let reject_stale database batch through behavior =
  let prepared, crypto =
    Database.begin_outbox_transition
      database
      ~expected:(sync_view_token (stale_view database behavior))
      (Reject_group
         { batch_id = submission_batch_id batch
         ; resolution = Stale { through = server_cursor through }
         })
    |> T.require_ok ~behavior
  in
  T.require (Option.is_none crypto) "Stale recovery requested encryption";
  Database.apply_outbox_transition database prepared ~encrypted:None
  |> T.require_ok ~behavior
;;

let stale_apply_wires database first wires behavior =
  let transactions =
    List.mapi
      (fun ordinal wire ->
         authoritative_transaction
           ~cursor:(server_cursor (first + ordinal))
           ~transaction:(encoded ~maximum_bytes:16384 wire))
      wires
  in
  let batch =
    authoritative_batch
      ~maximum_count:16
      ~maximum_bytes:65536
      ~transactions
      ~through:(server_cursor (first + List.length wires - 1))
      ~checksum:None
    |> T.require_ok ~behavior
  in
  let prepared, request =
    Database.begin_authoritative
      database
      ~expected:(sync_view_token (stale_view database behavior))
      batch
    |> T.require_ok ~behavior
  in
  let decrypted =
    Option.map (fun request -> decrypt_submitted_request request behavior) request
  in
  match Database.apply_authoritative database prepared ~decrypted with
  | Ok (Authoritative_applied commit) -> commit
  | Ok (Authoritative_deferred _) -> Alcotest.fail "Stale recovery unexpectedly deferred"
  | Error (Authoritative_integrity_failure message) ->
    Alcotest.failf "Stale integrity failure: %s" message
  | Error _ -> Alcotest.fail "Stale authoritative transition failed"
;;

let stale_remote_wire uuid attribute value =
  let module J = Transit_core.Json in
  Transit_native.Transit.Json.to_string
    ~mode:Transit_native.Transit.Json.Verbose
    (J.Array
       [ J.Array
           [ J.Keyword "db/add"
           ; J.Array [ J.Keyword "block/uuid"; J.Uuid (Graph.Uuid.to_string uuid) ]
           ; J.Keyword attribute
           ; value
           ]
       ])
;;

let stale_commit database mutation behavior =
  let expected =
    match mutation with
    | Append_journal _ -> Database.write_precondition ~blocks:[] ~pages:[] ~scopes:[] |> T.require_ok ~behavior
    | Insert_blocks { parent; _ } -> T.insert_precondition database ~parent ~behavior
    | Create_journal_page { page; _ } ->
      let snapshot = Database.current_snapshot database |> T.require_ok ~behavior in
      let revision =
        match Database.get_pages snapshot [ page ] |> T.require_ok ~behavior with
        | [ Missing_page { revision; _ } ] -> revision
        | _ -> Alcotest.fail "Stale journal fixture already exists"
      in
      Database.release_snapshot snapshot;
      Database.write_precondition ~blocks:[] ~pages:[ page, revision ] ~scopes:[]
      |> T.require_ok ~behavior
    | Set_asset_reference { block; _ }
    | Publish_asset { block; _ }
    | Save_block { block; _ }
    | Set_task_status { block; _ }
    | Clear_task_status { block; _ } -> block_precondition database block behavior
    | Delete_blocks { root; _ } -> T.delete_precondition database ~block:root ~behavior
  in
  match T.commit_mutation database ~expected mutation ~behavior with
  | Local_committed commit -> commit
  | Local_existing _ -> Alcotest.fail "Stale mutation fixture already exists"
;;

let retired_capture_keeps_queued_content () =
  let behavior = "retired Bot capture survives upgrade" in
  let module J = Transit_core.Json in
  let module Codec = Transit_native.Transit.Json in
  let module Uuid = Logseq_db_types.Graph_types.Uuid in
  let mutation_id = T.mutation_uuid 7950 in
  let page = T.mutation_uuid 7951 in
  let block = T.mutation_uuid 7952 in
  let tag = T.mutation_uuid 7953 in
  let title = "Queued capture" in
  let task = T.uuid "00000002-1282-1814-5700-000000000000" in
  (* Fingerprint captured from the retired append identity for this fixture. *)
  let old_fingerprint = "34793225c6807835e2bea2439431b0d9d25e5dfc08e02a4095562d109a011180" in
  T.with_temp_directory "overlay-retired-capture-" (fun support ->
    let path = T.seed_mirror support in
    let dependencies = T.dependencies ~behavior in
    Eio_main.run (fun _ -> Eio.Switch.run (fun sw ->
      let open_database () =
        let inspection = Database.inspect_mirror ~application_support_directory:support
            ~graph_id:T.graph_uuid |> T.require_ok ~behavior in
        Database.open_ ~sw dependencies inspection ~graph_name:"oracle-graph"
        |> T.require_ok ~behavior
      in
      let first = open_database () in
      T.seed_task_statuses first;
      let mutation =
        Append_journal
          { mutation_id; page; title = "Legacy day"; journal_day = 20261102
          ; root = { uuid = block; title; task_status = Some (T.status_uuid 2)
                   ; bot_page = None; children = Rrbvec.empty }
          }
      in
      let local = stale_commit first mutation behavior in
      Database.close first |> T.require_ok ~behavior;
      let sqlite = Sqlite3.db_open ~mode:`NO_CREATE path in
      Fun.protect ~finally:(fun () -> T.require (Sqlite3.db_close sqlite) "close retired fixture")
        (fun () ->
           let normalized = ref None in
           Sqlite3.Rc.check
             (Sqlite3.exec sqlite ~cb:(fun row _ -> normalized := row.(0))
                "SELECT json_extract(record, '$.normalized_transaction') FROM sync_outbox");
           let transaction =
             match Codec.of_string (Option.get !normalized) with
             | J.Array operations ->
               let add_tag = J.Array
                 [ J.Keyword "db/add"; J.String ("overlay-insert:" ^ Uuid.to_string block)
                 ; J.Keyword "block/tags"; T.status_lookup tag ] in
               Codec.to_string ~mode:Codec.Verbose (J.Array (add_tag :: operations))
             | _ -> Alcotest.fail "expected an append transaction"
           in
           let statement = Sqlite3.prepare sqlite
               "UPDATE sync_outbox SET record = json_set(record, '$.mutation[1].root.bot_tag', ?, '$.fingerprint', ?, '$.normalized_transaction', ?)" in
           Fun.protect ~finally:(fun () -> Sqlite3.Rc.check (Sqlite3.finalize statement)) (fun () ->
             Sqlite3.Rc.check (Sqlite3.bind_values statement
               [ TEXT (Uuid.to_string tag); TEXT old_fingerprint; TEXT transaction ]);
             T.require (Sqlite3.step statement = DONE && Sqlite3.changes sqlite = 1)
               "rewrite exactly one retired Capture"));
      let database = open_database () in
      Fun.protect ~finally:(fun () -> Database.close database |> T.require_ok ~behavior) (fun () ->
        let snapshot = Database.current_snapshot database |> T.require_ok ~behavior in
        let result = Database.get_outline_blocks snapshot [block] |> T.require_ok ~behavior in
        Database.release_snapshot snapshot;
        (match result with
         | [Present_block {value; _}] ->
           T.require (value.block.title = title && value.block.tags = [task] && value.block.refs = [])
             "reopened Capture should preserve its content and Task status"
         | _ -> Alcotest.fail "queued Capture missing after upgrade");
        ignore (submit_one database local behavior)))))
;;

let clear_removes_only_builtin_task ?(stale = false) database =
  let behavior = "clear status and only the built-in Task tag" in
  let module J = Transit_core.Json in
  let block = T.authoritative_block_uuid in
  let task = T.uuid "00000002-1282-1814-5700-000000000000" in
  let other = T.mutation_uuid 7797 in
  let other_entity = J.String "other-task-tag" in
  T.apply_test_transaction database ~cursor:1
    [ T.status_add other_entity "block/uuid" (J.Uuid (Graph.Uuid.to_string other))
    ; T.status_add other_entity "block/title" (J.String "Task")
    ; T.status_add (T.status_lookup block) "block/tags" other_entity
    ; T.status_add (T.status_lookup block) "block/tags" (J.Keyword "logseq.class/Task")
    ; T.status_add (T.status_lookup block) "logseq.property/status"
        (J.Keyword "logseq.property/status.todo")
    ];
  let read () =
    let snapshot = Database.current_snapshot database |> T.require_ok ~behavior in
    Fun.protect ~finally:(fun () -> Database.release_snapshot snapshot) (fun () ->
      match Database.get_outline_blocks snapshot [block] |> T.require_ok ~behavior with
      | [Present_block {value;_}] -> value
      | _ -> Alcotest.fail "clear target missing")
  in
  let before = read () in
  T.require (List.mem task before.block.tags && List.mem other before.block.tags
             && Option.is_some before.task_status) "clear fixture missing status or tags";
  let check stage =
    let after = read () in
    T.require (after.task_status = None && after.block.title = before.block.title
               && after.block.tags = List.filter (fun tag -> not (Graph.Uuid.equal tag task)) before.block.tags)
      "%s: clear must remove status and built-in Task without changing title or other tags" stage
  in
  let local = stale_commit database (Clear_task_status {mutation_id=T.mutation_uuid 7798;block}) behavior in
  check "local commit";
  let submitted = submit_one database local behavior in
  let submitted, cursor =
    if not stale then submitted, 2
    else (
      ignore (reject_stale database submitted 2 behavior);
      T.apply_test_transaction database ~cursor:2
        [J.Array [J.Keyword "db.fn/retractAttribute"; T.status_lookup block;
                  J.Keyword "logseq.property/status"]];
      check "after remote removed only status";
      submit_one database local behavior, 3)
  in
  T.require (List.length (submission_batch_wires submitted) = 1) "clear split its transaction";
  let wire = server_transaction ~mutation_id:local.mutation_id ~operation:"clear-task-status" submitted in
  ignore (stale_apply_wires database cursor [wire] behavior);
  check "authoritative echo"
;;

let legacy_task_tag_submission ?(recovery = `Echo) ~append () =
  let behavior = if append then "legacy append" else "legacy clear" in
  let module J = Transit_core.Json in
  let module Codec = Transit_native.Transit.Json in
  let task = T.uuid "00000002-1282-1814-5700-000000000000" in
  let block = if append then T.mutation_uuid 7821 else T.authoritative_block_uuid in
  let mutation_id = T.mutation_uuid 7820 in
  let title = "Legacy capture" in
  let without_task_operation source =
    match Codec.of_string source with
    | J.Array operations ->
      J.Array
        (List.filter
           (function
             | J.Array [_; _; J.Keyword "block/tags"; J.Keyword "logseq.class/Task"] -> false
             | _ -> true)
           operations)
      |> Codec.to_string ~mode:Codec.Verbose
    | _ -> Alcotest.fail "expected a submitted Transit transaction"
  in
  T.with_temp_directory "overlay-legacy-task-" (fun support ->
    let path = T.seed_mirror support in
    let dependencies = T.dependencies ~behavior in
    Eio_main.run (fun _ -> Eio.Switch.run (fun sw ->
      let open_database () =
        Database.inspect_mirror ~application_support_directory:support ~graph_id:T.graph_uuid
        |> T.require_ok ~behavior
        |> fun inspection -> Database.open_ ~sw dependencies inspection ~graph_name:"oracle-graph"
        |> T.require_ok ~behavior
      in
      let first = open_database () in
      T.seed_task_statuses first;
      let baseline = sync_view_checkpoint (stale_view first behavior) |> Server_cursor.to_int64 in
      let baseline = Int64.to_int baseline in
      let before_title, baseline =
        if append then title, baseline
        else (
          T.apply_test_transaction first ~cursor:(baseline + 1)
            [ T.status_add (T.status_lookup block) "block/tags" (J.Keyword "logseq.class/Task")
            ; T.status_add (T.status_lookup block) "logseq.property/status"
                (J.Keyword "logseq.property/status.todo")
            ];
          let snapshot = Database.current_snapshot first |> T.require_ok ~behavior in
          let outline = Database.get_outline_blocks snapshot [block] |> T.require_ok ~behavior in
          Database.release_snapshot snapshot;
          match outline with
          | [Present_block {value; _}] -> value.block.title, baseline + 1
          | _ -> Alcotest.fail "legacy clear target missing")
      in
      let mutation =
        if append then
          Append_journal
            { mutation_id; page = T.mutation_uuid 7822; title = "Legacy day"; journal_day = 20261102
            ; root = {uuid = block; title; task_status = Some (T.status_uuid 2); bot_page = None; children = Rrbvec.empty}
            }
        else Clear_task_status {mutation_id; block}
      in
      let local = stale_commit first mutation behavior in
      let submitted =
        if recovery = `Queued then None else Some (submit_one first local behavior)
      in
      let protected_wire = Option.map submitted_transaction submitted in
      Database.close first |> T.require_ok ~behavior;
      let legacy_wire = Option.map without_task_operation protected_wire in
      let sqlite = Sqlite3.db_open ~mode:`NO_CREATE path in
      Fun.protect ~finally:(fun () -> T.require (Sqlite3.db_close sqlite) "close legacy fixture")
        (fun () ->
           let normalized = ref None in
           Sqlite3.Rc.check
             (Sqlite3.exec sqlite ~cb:(fun row _ -> normalized := row.(0))
                "SELECT json_extract(record, '$.normalized_transaction') FROM sync_outbox");
           let old_normalized = without_task_operation (Option.get !normalized) in
           let stmt = Sqlite3.prepare sqlite
               "UPDATE sync_outbox SET record = json_set(record, '$.normalized_transaction', ?, '$.protected_transaction', ?)" in
           Fun.protect ~finally:(fun () -> Sqlite3.Rc.check (Sqlite3.finalize stmt)) (fun () ->
             Sqlite3.Rc.check (Sqlite3.bind_values stmt [TEXT old_normalized; (match legacy_wire with None -> NULL | Some wire -> TEXT wire)]);
             T.require (Sqlite3.step stmt = DONE && Sqlite3.changes sqlite = 1)
               "legacy fixture did not rewrite exactly one submitted record"));
      let database = open_database () in
      Fun.protect ~finally:(fun () -> Database.close database |> T.require_ok ~behavior) (fun () ->
        let check stage =
          let snapshot = Database.current_snapshot database |> T.require_ok ~behavior in
          let outline = Database.get_outline_blocks snapshot [block] |> T.require_ok ~behavior in
          Database.release_snapshot snapshot;
          match outline with
          | [Present_block {value; _}] ->
            T.require (value.block.title = before_title
                       && value.task_status = (if append then Some (Status_uuid (T.status_uuid 2)) else None))
              "%s: legacy title or status changed" stage;
            T.require (List.mem task value.block.tags = not append)
              "%s: projection must respect legacy Task tag semantics" stage
          | _ -> Alcotest.failf "%s: legacy block missing" stage
        in
        check "after reopen";
        (match recovery with
         | `Stale ->
           ignore (reject_stale database (Option.get submitted) (baseline + 1) behavior);
           ignore (stale_apply_wires database (baseline + 1)
             [stale_remote_wire T.page_uuid "block/updated-at" (J.Int 99)] behavior);
           check "after Stale replan"
         | `Queued | `Echo -> ());
        if recovery <> `Echo then (
          let fresh = submit_one database local behavior in
          let cursor = baseline + (if recovery = `Stale then 2 else 1) in
          let barrier = { through = server_cursor cursor; checksum = checksum "1111111111111111" } in
          let accepted, _ = Database.begin_outbox_transition database
              ~expected:(sync_view_token (stale_view database behavior))
              (Accept_group {batch_id = submission_batch_id fresh; barrier}) |> T.require_ok ~behavior in
          ignore (Database.apply_outbox_transition database accepted ~encrypted:None |> T.require_ok ~behavior);
          ignore (stale_apply_wires database cursor
            [server_transaction ~mutation_id ~operation:behavior fresh] behavior);
          check "after recovered record echo";
          T.require (sync_view_submissions (stale_view database behavior) = [])
            "recovered record did not retire")
        else (
        let submitted = Option.get submitted in
        let protected_wire = Option.get protected_wire in
        let legacy_wire = Option.get legacy_wire in
        let barrier = { through = server_cursor (baseline + 1); checksum = checksum "1111111111111111" } in
        let accepted, _ = Database.begin_outbox_transition database
            ~expected:(sync_view_token (stale_view database behavior))
            (Accept_group {batch_id = submission_batch_id submitted; barrier}) |> T.require_ok ~behavior in
        ignore (Database.apply_outbox_transition database accepted ~encrypted:None |> T.require_ok ~behavior);
        let apply wire =
          let cursor = server_cursor (baseline + 1) in
          let transaction = server_normalized_transaction ~mutation_id ~operation:behavior wire in
          let batch = authoritative_batch ~maximum_count:1 ~maximum_bytes:16384
              ~transactions:[authoritative_transaction ~cursor ~transaction:(encoded ~maximum_bytes:16384 transaction)]
              ~through:cursor ~checksum:None |> T.require_ok ~behavior in
          let preparation, request = Database.begin_authoritative database
              ~expected:(sync_view_token (stale_view database behavior)) batch |> T.require_ok ~behavior in
          Database.apply_authoritative database preparation
            ~decrypted:(Option.map (fun request -> decrypt_submitted_request request behavior) request)
        in
        (match apply protected_wire with
         | Error (Authoritative_integrity_failure source) ->
           let module D = Logseq_db_types.Authoritative_diagnostic in
           (match D.decode source with
            | Some diagnostic ->
              T.require (List.mem "reason=payload-mismatch" (String.split_on_char ';' (D.message diagnostic)
                |> List.map String.trim))
                "legacy negative control failed outside the payload guard"
            | None -> Alcotest.fail "legacy negative control returned no diagnostic")
         | Error _ -> Alcotest.fail "legacy negative control returned the wrong error"
         | Ok _ -> Alcotest.fail "legacy submission accepted a mismatched Task tag operation");
        check "after mismatched echo";
        (match apply legacy_wire |> T.require_ok ~behavior with
         | Authoritative_applied _ -> ()
         | Authoritative_deferred _ -> Alcotest.fail "matching legacy echo deferred");
        check "after matching echo";
        T.require (sync_view_submissions (stale_view database behavior) = [])
          "matching legacy echo did not retire the outbox record")))))
;;

let stale_mutation kind =
  let mutation_id = T.mutation_uuid 901 in
  match kind with
  | "insert" -> T.insert_blocks ~ordinal:901 ()
  | "journal" -> T.create_journal_page ~ordinal:901 ()
  | "save" ->
    Save_block
      { mutation_id; block = T.authoritative_block_uuid; title = "Stale local title" }
  | "set" ->
    Set_task_status
      { mutation_id
      ; block = T.authoritative_block_uuid
      ; status = Status_uuid T.builtin_todo_uuid
      }
  | "clear" -> Clear_task_status { mutation_id; block = T.authoritative_block_uuid }
  | _ -> invalid_arg "unknown Stale mutation fixture"
;;

let stale_recovery ~kind ~progress ~executed database =
  let behavior = "Stale recovery " ^ kind in
  let baseline =
    if kind = "clear"
    then (
      ignore
        (stale_apply_wires
           database
           1
           [ stale_remote_wire
               T.authoritative_block_uuid
               "logseq.property/status"
               (Transit_core.Json.Keyword "logseq.property/status.todo")
           ]
           behavior);
      1)
    else 0
  in
  let mutation = stale_mutation kind in
  let local = stale_commit database mutation behavior in
  let submitted = submit_one database local behavior in
  let through = baseline + 1 in
  let first_wire =
    if executed
    then server_transaction ~mutation_id:local.mutation_id ~operation:kind submitted
    else stale_remote_wire T.page_uuid "block/updated-at" (Transit_core.Json.Int 99)
  in
  if progress > 0 then ignore (stale_apply_wires database through [ first_wire ] behavior);
  if progress > 1
  then
    ignore
      (stale_apply_wires
         database
         (through + 1)
         [ stale_remote_wire T.page_uuid "block/updated-at" (Transit_core.Json.Int 100) ]
         behavior);
  ignore (reject_stale database submitted through behavior);
  if progress = 0
  then (
    let pending = sync_view_submissions (stale_view database behavior) in
    T.require
      (List.for_all (fun d -> d.state <> Queued && d.state <> Blocked) pending)
      "Stale mutation was replanned before reaching its barrier";
    ignore (reject_stale database submitted through behavior);
    let committed = stale_apply_wires database through [ first_wire ] behavior in
    if executed
    then
      T.require
        (List.exists
           (fun terminal ->
              match terminal.receipt with
              | Applied_receipt value ->
                Graph.Uuid.equal value.mutation_id local.mutation_id
              | _ -> false)
           committed.terminal_receipts)
        "own execution was not reported as Applied");
  let view = stale_view database behavior in
  if executed
  then (
    T.require
      (sync_view_submissions view = [])
      "validated own execution remained in the outbox";
    match
      Database.commit_local database ~expected:(T.empty_precondition ~behavior) mutation
      |> T.require_ok ~behavior
    with
    | Local_existing (Existing_applied _) -> ()
    | _ -> Alcotest.fail "validated own execution did not retain Applied receipt")
  else (
    (match sync_view_submissions view with
     | [ { state = Queued; attempt_count = 1; mutation_id; _ } ] ->
       T.require
         (Graph.Uuid.equal mutation_id local.mutation_id)
         "replanning changed mutation identity"
     | _ -> Alcotest.fail "proven-unexecuted mutation was not replanned as Queued");
    let fresh = submit_one database local behavior in
    T.require
      (not
         (Submission_batch_id.equal
            (submission_batch_id fresh)
            (submission_batch_id submitted)))
      "replanning reused the frozen submission attempt";
    T.require
      (Server_cursor.equal (submission_batch_t_before fresh) (sync_view_checkpoint view))
      "replanning reused the old baseline");
  let before = sync_view_submissions (stale_view database behavior) in
  ignore (reject_stale database submitted through behavior);
  T.require
    (before = sync_view_submissions (stale_view database behavior))
    "repeated old rejection changed recovered work"
;;

let stale_insert_dependency ~missing database =
  let behavior = "Stale insert dependency recovery" in
  let inserted = stale_commit database (T.insert_blocks ~ordinal:901 ()) behavior in
  let submitted = submit_one database inserted behavior in
  let dependent = stale_commit database (T.set_task_status ~ordinal:902 ()) behavior in
  ignore (reject_stale database submitted 1 behavior);
  let wire =
    if missing
    then
      let module J = Transit_core.Json in
      Transit_native.Transit.Json.to_string
        ~mode:Transit_native.Transit.Json.Verbose
        (J.Array
           [ J.Array
               [ J.Keyword "db/retractEntity"
               ; J.Array
                   [ J.Keyword "block/uuid"; J.Uuid (Graph.Uuid.to_string T.page_uuid) ]
               ]
           ])
    else stale_remote_wire T.page_uuid "block/updated-at" (Transit_core.Json.Int 100)
  in
  ignore (stale_apply_wires database 1 [ wire ] behavior);
  let states =
    sync_view_submissions (stale_view database behavior) |> List.map (fun d -> d.state)
  in
  if missing
  then (
    T.require (states = [ Blocked; Blocked ]) "invalid replan did not block its dependent";
    match
      Database.commit_local
        database
        ~expected:(T.empty_precondition ~behavior)
        (T.set_task_status ~ordinal:902 ())
      |> T.require_ok ~behavior
    with
    | Local_existing (Existing_blocked { reason = Dependency_blocked id; _ }) ->
      T.require
        (Graph.Uuid.equal id inserted.mutation_id)
        "blocked dependency lost its owner"
    | _ -> Alcotest.fail "invalid dependent did not expose its block reason")
  else (
    T.require
      (states = [ Queued; Queued ])
      "Stale settlement did not release dependent work";
    ignore (submit_group database [ inserted; dependent ] behavior))
;;

let stale_group_superseding_own_members database =
  let behavior = "Stale group own ordinal evidence" in
  let save ordinal title =
    stale_commit
      database
      (Save_block
         { mutation_id = T.mutation_uuid ordinal
         ; block = T.authoritative_block_uuid
         ; title
         })
      behavior
  in
  let first = save 901 "First" in
  let second = save 902 "Final" in
  let submitted = submit_group database [ first; second ] behavior in
  let wires =
    submission_batch_wires submitted
    |> List.map (fun wire ->
      server_normalized_transaction
        ~mutation_id:(submission_wire_mutation_id wire)
        ~operation:"save"
        (submission_wire_protected_transaction wire))
  in
  ignore (reject_stale database submitted 2 behavior);
  ignore (stale_apply_wires database 1 wires behavior);
  T.require
    (sync_view_submissions (stale_view database behavior) = [])
    "superseded own member was resubmitted or blocked"
;;

let stale_wrong_ordinal_is_not_own database =
  let behavior = "Stale wrong ordinal does not prove execution" in
  let local = stale_commit database (stale_mutation "save") behavior in
  let submitted = submit_one database local behavior in
  let own =
    server_transaction ~mutation_id:local.mutation_id ~operation:"save" submitted
  in
  ignore
    (stale_apply_wires
       database
       1
       [ stale_remote_wire T.page_uuid "block/updated-at" (Transit_core.Json.Int 99)
       ; own
       ; stale_remote_wire
           T.authoritative_block_uuid
           "block/title"
           (Transit_core.Json.String "encrypted:\"Later remote\"")
       ]
       behavior);
  ignore (reject_stale database submitted 2 behavior);
  match sync_view_submissions (stale_view database behavior) with
  | [ { state = Queued; _ } ] -> ()
  | _ -> Alcotest.fail "matching content at the wrong ordinal was treated as execution"
;;

let stale_group_remote_prefix_is_not_own database =
  let behavior = "Stale group requires original conditional prefix" in
  let save ordinal title =
    stale_commit
      database
      (Save_block
         { mutation_id = T.mutation_uuid ordinal
         ; block = T.authoritative_block_uuid
         ; title
         })
      behavior
  in
  let first = save 901 "First" in
  let second = save 902 "Final" in
  let submitted = submit_group database [ first; second ] behavior in
  let second_wire =
    List.nth (submission_batch_wires submitted) 1 |> submission_wire_protected_transaction
  in
  ignore
    (stale_apply_wires
       database
       1
       [ stale_remote_wire T.page_uuid "block/updated-at" (Transit_core.Json.Int 99)
       ; second_wire
       ; stale_remote_wire
           T.authoritative_block_uuid
           "block/title"
           (Transit_core.Json.String "encrypted:\"Remote winner\"")
       ]
       behavior);
  ignore (reject_stale database submitted 3 behavior);
  T.require
    (List.map (fun d -> d.state) (sync_view_submissions (stale_view database behavior))
     = [ Queued; Queued ])
    "matching suffix without the original batch prefix was treated as execution"
;;

let stale_content_equality_is_only_no_change database =
  let behavior = "Stale content equality cannot establish own execution" in
  let local = stale_commit database (stale_mutation "set") behavior in
  let submitted = submit_one database local behavior in
  ignore (reject_stale database submitted 1 behavior);
  let module J = Transit_core.Json in
  let module Codec = Transit_native.Transit.Json in
  let operations wire =
    match Codec.of_string wire with
    | J.Array values -> values
    | _ -> assert false
  in
  let wire =
    Codec.to_string
      ~mode:Codec.Verbose
      (J.Array
         (operations
            (stale_remote_wire
               T.authoritative_block_uuid
               "logseq.property/status"
               (J.Keyword "logseq.property/status.todo"))
          @ operations (stale_remote_wire T.page_uuid "block/updated-at" (J.Int 99))))
  in
  let committed = stale_apply_wires database 1 [ wire ] behavior in
  T.require
    (List.exists
       (fun terminal ->
          match terminal.receipt with
          | No_change_receipt value ->
            Graph.Uuid.equal value.mutation_id local.mutation_id
          | _ -> false)
       committed.terminal_receipts)
    "equivalent remote content earned an Applied execution receipt";
  T.require
    (sync_view_submissions (stale_view database behavior) = [])
    "No_change intent remained queued"
;;

let stale_insert_collision_blocks_intent database =
  let behavior = "Stale insert does not overwrite a conflicting UUID" in
  let inserted = stale_commit database (T.insert_blocks ~ordinal:901 ()) behavior in
  let submitted = submit_one database inserted behavior in
  let module J = Transit_core.Json in
  let module Codec = Transit_native.Transit.Json in
  let rec remote_title = function
    | J.String value when String.starts_with ~prefix:"encrypted:" value ->
      J.String "encrypted:\"Peer owns this UUID\""
    | J.Array values -> J.Array (List.map remote_title values)
    | value -> value
  in
  let remote =
    submitted_transaction submitted
    |> Codec.of_string
    |> remote_title
    |> Codec.to_string ~mode:Codec.Verbose
  in
  ignore (reject_stale database submitted 1 behavior);
  ignore (stale_apply_wires database 1 [ remote ] behavior);
  T.require
    (List.map (fun d -> d.state) (sync_view_submissions (stale_view database behavior))
     = [ Blocked ])
    "replanning a conflicting insertion overwrote the authoritative UUID";
  let snapshot = Database.current_snapshot database |> T.require_ok ~behavior in
  (match Database.get_outline_blocks snapshot [ T.block_uuid ] |> T.require_ok ~behavior with
   | [ Present_block { value; _ } ] ->
     T.require
       (value.block.title = "Peer owns this UUID")
       "blocked insertion hid the remote title"
   | _ -> Alcotest.fail "collision rollback lost the remote block");
  Database.release_snapshot snapshot
;;

let stale_invalid_barrier_is_rejected database =
  let behavior = "Stale barrier must advance the frozen baseline" in
  let local = stale_commit database (stale_mutation "insert") behavior in
  let batch = submit_one database local behavior in
  match
    Database.begin_outbox_transition
      database
      ~expected:(sync_view_token (stale_view database behavior))
      (Reject_group
         { batch_id = submission_batch_id batch
         ; resolution = Stale { through = server_cursor 0 }
         })
  with
  | Error (Outbox_transition_invalid _) -> ()
  | _ -> Alcotest.fail "non-advancing Stale barrier was admitted as non-execution proof"
;;

let numeric_cursor_construction_and_comparison () =
  let cursor n =
    Server_cursor.of_int64 n
    |> Result.map_error (fun `Negative_cursor -> "negative cursor")
  in
  List.iter
    (fun n ->
       T.require
         (Result.is_error (cursor n))
         "negative authoritative cursor was constructible")
    [ -1L; Int64.min_int ];
  List.iter
    (fun (a, b) ->
       let a = cursor a |> T.require_ok ~behavior:"numeric cursor" in
       let b = cursor b |> T.require_ok ~behavior:"numeric cursor" in
       T.require (Server_cursor.compare a b < 0) "numeric comparison reversed";
       T.require (Server_cursor.equal a a) "numeric equality changed")
    [ 0L, 1L; Int64.pred Int64.max_int, Int64.max_int ]
;;

let rejected_status_rename_restores_catalog database =
  let behavior = "rejected status rename restores catalog metadata" in
  T.seed_task_statuses database;
  let status = T.status_uuid 0 in
  let commit =
    Database.commit_local
      database
      ~expected:(block_precondition database status behavior)
      (Save_block
         { mutation_id = T.mutation_uuid 710; block = status; title = "Renamed locally" })
    |> T.require_ok ~behavior
    |> function
    | Local_committed c -> c
    | _ -> Alcotest.fail "rename reused mutation"
  in
  let title () =
    let snapshot = Database.current_snapshot database |> T.require_ok ~behavior in
    Fun.protect
      ~finally:(fun () -> Database.release_snapshot snapshot)
      (fun () ->
         let catalog =
           Database.get_task_statuses snapshot ~limit:200 ~cursor:None
           |> T.require_ok ~behavior
         in
         (List.find
            (fun (d : Graph.task_status_definition) -> Graph.Uuid.equal d.uuid status)
            catalog.items)
           .title)
  in
  Alcotest.(check string) "queued rename visible" "Renamed locally" (title ());
  let batch = submit_one database commit behavior in
  let view = Database.inspect_sync database |> T.require_ok ~behavior in
  let partition =
    { accepted_prefix = []
    ; failed_member = Some commit.mutation_id
    ; unexecuted_suffix = []
    ; acceptance_barrier = None
    ; missing_uuids = []
    ; diagnostics = [ "Synthetic rejection" ]
    }
  in
  let prepared, crypto =
    Database.begin_outbox_transition
      database
      ~expected:(sync_view_token view)
      (Reject_group
         { batch_id = submission_batch_id batch
         ; resolution = Definitive { reason = Invalid_request; partition }
         })
    |> T.require_ok ~behavior
  in
  T.require (crypto = None) "rename rejection requested crypto";
  ignore
    (Database.apply_outbox_transition database prepared ~encrypted:None
     |> T.require_ok ~behavior);
  Alcotest.(check string)
    "rejected rename rolled back in catalog"
    "Duplicate name"
    (title ())
;;

let accepted_journal_protected_retractions
      ~attribute
      ~retract_after_add
      ~copies
      ~source_tx
      ~different_value
      database
  =
  let behavior = "accepted journal protected retractions" in
  let module J = Transit_core.Json in
  let module Codec = Transit_native.Transit.Json in
  let title = "2026-09-02" in
  let protected = attribute = "block/title" || attribute = "block/name" in
  let initial_value = if protected then J.String title else J.Int 1_704_067_200_000 in
  let stub = J.String "journal-stub" in
  T.apply_test_transaction
    database
    ~cursor:1
    [ J.Array
        [ J.Keyword "db/add"
        ; stub
        ; J.Keyword "block/uuid"
        ; J.Uuid (Graph.Uuid.to_string T.missing_page_uuid)
        ]
    ; J.Array [ J.Keyword "db/add"; stub; J.Keyword attribute; initial_value ]
    ];
  let local = stale_commit database (T.create_journal_page ~ordinal:930 ()) behavior in
  let submitted = submit_one database local behavior in
  let accepted, _ =
    Database.begin_outbox_transition
      database
      ~expected:(sync_view_token (stale_view database behavior))
      (Accept_group
         { batch_id = submission_batch_id submitted
         ; barrier = { through = server_cursor 2; checksum = checksum "1111111111111111" }
         })
    |> T.require_ok ~behavior
  in
  ignore
    (Database.apply_outbox_transition database accepted ~encrypted:None
     |> T.require_ok ~behavior);
  let entity =
    J.Array [ J.Keyword "block/uuid"; J.Uuid (Graph.Uuid.to_string T.missing_page_uuid) ]
  in
  let operation op attr value =
    J.Array
      ([ J.Keyword op; entity; J.Keyword attr; value ]
       @ if source_tx then [ J.Int 1 ] else [])
  in
  let operations =
    match Codec.of_string (submitted_transaction submitted) with
    | J.Array operations ->
      List.concat_map
        (function
          | J.Array [ J.Keyword "db/add"; _; J.Keyword attr; value ] ->
            let value =
              if different_value && attr = attribute
              then J.String ("encrypted:" ^ Codec.to_string (J.String "Different title"))
              else value
            in
            List.init
              (if attr = attribute then copies else 1)
              (fun _ -> operation "db/add" attr value)
          | _ -> Alcotest.fail "journal submission contained an unexpected operation")
        operations
    | _ -> Alcotest.fail "journal submission was not an array"
  in
  let old_value =
    if protected
    then
      J.String ("encrypted: " ^ Codec.to_string (J.String title))
    else initial_value
  in
  let retracts = List.init copies (fun _ -> operation "db/retract" attribute old_value) in
  let wire =
    Codec.to_string
      ~mode:Codec.Verbose
      (J.Array
         (if retract_after_add then operations @ retracts else retracts @ operations))
  in
  let batch =
    authoritative_batch
      ~maximum_count:16
      ~maximum_bytes:16384
      ~transactions:
        [ authoritative_transaction
            ~cursor:(server_cursor 2)
            ~transaction:(encoded ~maximum_bytes:16384 wire)
        ]
      ~through:(server_cursor 2)
      ~checksum:None
    |> T.require_ok ~behavior
  in
  let before = stale_view database behavior in
  let prepared, crypto =
    Database.begin_authoritative database ~expected:(sync_view_token before) batch
    |> T.require_ok ~behavior
  in
  let decrypted =
    Option.map (fun request -> decrypt_submitted_request request behavior) crypto
  in
  let result = Database.apply_authoritative database prepared ~decrypted in
  if protected && not different_value
  then (
    let committed =
      match result with
      | Ok (Authoritative_applied commit) -> commit
      | Error (Authoritative_integrity_failure message) ->
        Alcotest.failf "same-value protected rewrite failed: %s" message
      | _ -> Alcotest.fail "same-value protected rewrite did not commit"
    in
    T.require
      (List.exists
         (fun (terminal : terminal_receipt) ->
            match terminal.receipt with
            | Applied_receipt value ->
              Graph.Uuid.equal value.mutation_id local.mutation_id
            | _ -> false)
         committed.terminal_receipts)
      "normalized rewrite did not acknowledge the accepted mutation";
    let after = stale_view database behavior in
    T.require
      (sync_view_checkpoint after = server_cursor 2)
      "normalized rewrite did not advance checkpoint";
    T.require
      (sync_view_submissions after = [])
      "normalized rewrite retained the accepted outbox";
    let snapshot = Database.current_snapshot database |> T.require_ok ~behavior in
    Fun.protect
      ~finally:(fun () -> Database.release_snapshot snapshot)
      (fun () ->
         match
           Database.get_pages snapshot [ T.missing_page_uuid ] |> T.require_ok ~behavior
         with
         | [ Present_page { value; _ } ] ->
           T.require
             (value.page.title = title && value.page.name = title)
             "normalized journal lost a protected field"
         | _ -> Alcotest.fail "normalized journal page is missing"))
  else (
    (match result with
     | Error (Authoritative_integrity_failure _) -> ()
     | _ -> Alcotest.fail "non-equivalent or unprotected rewrite bypassed integrity");
    let after = stale_view database behavior in
    T.require
      (sync_view_checkpoint before = sync_view_checkpoint after
       && sync_view_submissions before = sync_view_submissions after)
      "failed rewrite changed checkpoint or accepted outbox")
;;

let protected_retraction_cases =
  [ "title before add, four fields", "block/title", false, 1, false, false
  ; "name before add, source tx", "block/name", false, 1, true, false
  ; "title after add, source tx", "block/title", true, 1, true, false
  ; "name after add, four fields", "block/name", true, 1, false, false
  ; "duplicate protected operations", "block/title", false, 2, true, false
  ; "different protected values still reject", "block/title", false, 1, true, true
  ; ( "unprotected same-value operations still reject"
    , "block/created-at"
    , false
    , 1
    , true
    , false )
  ]
  |> List.map
       (fun (name, attribute, retract_after_add, copies, source_tx, different_value) ->
          T.database_case
            name
            (accepted_journal_protected_retractions
               ~attribute
               ~retract_after_add
               ~copies
               ~source_tx
               ~different_value))
;;

let pure_cases =
  [ Alcotest.test_case
      "numeric cursor construction and comparison"
      `Quick
      numeric_cursor_construction_and_comparison
  ; Alcotest.test_case
      "revision codecs reject unknown versions"
      `Quick
      revision_codecs_reject_unknown_versions
  ; Alcotest.test_case
      "encoded transaction enforces byte bound"
      `Quick
      encoded_transaction_enforces_byte_bound
  ; Alcotest.test_case
      "opaque sync values use validated constructors"
      `Quick
      opaque_sync_values_have_validated_constructors
  ; Alcotest.test_case
      "authoritative cursors are strictly ordered"
      `Quick
      authoritative_batch_requires_strict_cursor_order
  ; Alcotest.test_case
      "authoritative through cursor matches final member"
      `Quick
      authoritative_batch_requires_through_match
  ]
;;

let stale_cases =
  List.concat_map
    (fun kind ->
       List.concat_map
         (fun progress ->
            List.map
              (fun executed ->
                 T.database_case
                   (Printf.sprintf
                      "Stale %s progress=%d executed=%b"
                      kind
                      progress
                      executed)
                   (stale_recovery ~kind ~progress ~executed))
              [ false; true ])
         [ 0; 1; 2 ])
    [ "insert"; "save"; "journal"; "set"; "clear" ]
  @ [ T.database_case
        "Stale releases dependent insert"
        (stale_insert_dependency ~missing:false)
    ; T.database_case
        "Stale blocks invalid intent and dependent"
        (stale_insert_dependency ~missing:true)
    ; T.database_case
        "Stale own group preserves superseding ordinals"
        stale_group_superseding_own_members
    ; T.database_case
        "Stale wrong ordinal is not execution"
        stale_wrong_ordinal_is_not_own
    ; T.database_case
        "Stale rejects non-advancing barrier"
        stale_invalid_barrier_is_rejected
    ; T.database_case
        "Stale group requires original conditional prefix"
        stale_group_remote_prefix_is_not_own
    ; T.database_case
        "Stale content equality is only No_change"
        stale_content_equality_is_only_no_change
    ; T.database_case
        "Stale insert blocks UUID collision"
        stale_insert_collision_blocks_intent
    ]
;;

(* Server deletion recursively removes every UUID-bearing block/parent
   descendant, including generated property-value entities outside the ordinary
   block projection. The accepted echo must therefore match that complete
   deletion frontier. *)
let accepted_delete_includes_hidden_property_value_descendant database =
  let behavior = "accepted delete includes hidden property value descendants" in
  let module J = Transit_core.Json in
  let module Codec = Transit_native.Transit.Json in
  let child = T.mutation_uuid 350 in
  let hidden = T.mutation_uuid 351 in
  let root_ref = T.status_lookup T.authoritative_block_uuid in
  let page_ref = T.status_lookup T.page_uuid in
  T.apply_test_transaction
    database
    ~cursor:1
    [ T.status_add
        (J.String "hidden-child")
        "block/uuid"
        (J.Uuid (Graph.Uuid.to_string child))
    ; T.status_add (J.String "hidden-child") "block/title" (J.String "Visible child")
    ; T.status_add (J.String "hidden-child") "block/parent" root_ref
    ; T.status_add (J.String "hidden-child") "block/page" page_ref
    ; T.status_add (J.String "hidden-child") "block/order" (J.String "a000000011")
    ; T.status_add (J.String "hidden-child") "block/created-at" (J.Int 1_704_067_200_000)
    ; T.status_add (J.String "hidden-child") "block/updated-at" (J.Int 1_704_067_200_000)
    ; T.status_add
        (J.String "hidden-child")
        "test.property/default"
        (J.String "hidden-property-value")
    ; T.status_add
        (J.String "hidden-property-value")
        "block/uuid"
        (J.Uuid (Graph.Uuid.to_string hidden))
    ; T.status_add
        (J.String "hidden-property-value")
        "block/parent"
        (J.String "hidden-child")
    ; T.status_add (J.String "hidden-property-value") "block/page" page_ref
    ; T.status_add
        (J.String "hidden-property-value")
        "block/order"
        (J.String "a000000012")
    ; T.status_add
        (J.String "hidden-property-value")
        "block/created-at"
        (J.Int 1_704_067_200_000)
    ; T.status_add
        (J.String "hidden-property-value")
        "block/updated-at"
        (J.Int 1_704_067_200_000)
    ; T.status_add
        (J.String "hidden-property-value")
        "logseq.property/created-from-property"
        (J.Keyword "test.property/default")
    ; T.status_add (J.String "hidden-property-value") "logseq.property/value" (J.Int 42)
    ; T.status_add (J.String "hidden-property-value") "block/tx-id" (J.Int 1)
    ; T.status_add (J.String "hidden-property-value") "logseq.property/created-by-ref" page_ref
    ];
  let mutation =
    Types.Delete_blocks
      { mutation_id = T.mutation_uuid 352; root = T.authoritative_block_uuid }
  in
  let local =
    match
      T.commit_mutation
        database
        ~expected:(T.delete_precondition database ~block:T.authoritative_block_uuid ~behavior)
        mutation
        ~behavior
    with
    | Local_committed commit -> commit
    | Local_existing _ -> Alcotest.fail "fresh hidden-delete fixture already existed"
  in
  let submitted = submit_one database local behavior in
  let server_wire =
    server_transaction
      ~mutation_id:local.mutation_id
      ~operation:"delete-blocks"
      submitted
  in
  (match Codec.of_string server_wire with
   | J.Array operations ->
     let hidden_lookup = T.status_lookup hidden in
     T.require
       (List.exists
          (function
            | J.Array [ J.Keyword "db/retractEntity"; entity ] -> entity = hidden_lookup
            | _ -> false)
          operations)
       "delete wire omitted the hidden property-value descendant"
   | _ -> Alcotest.fail "hidden-delete submission was not a transaction array");
  let wire = encoded ~maximum_bytes:16_384 server_wire in
  let barrier = { through = server_cursor 2; checksum = checksum "2424242424242424" } in
  let sync = Database.inspect_sync database |> T.require_ok ~behavior in
  let accepted, _crypto =
    Database.begin_outbox_transition
      database
      ~expected:(sync_view_token sync)
      (Accept_group { batch_id = submission_batch_id submitted; barrier })
    |> T.require_ok ~behavior
  in
  Database.apply_outbox_transition database accepted ~encrypted:None
  |> T.require_ok ~behavior
  |> ignore;
  let batch =
    authoritative_batch
      ~maximum_count:16
      ~maximum_bytes:16_384
      ~transactions:[ authoritative_transaction ~cursor:barrier.through ~transaction:wire ]
      ~through:barrier.through
      ~checksum:(Some barrier.checksum)
    |> T.require_ok ~behavior
  in
  let sync = Database.inspect_sync database |> T.require_ok ~behavior in
  let prepared, crypto =
    Database.begin_authoritative database ~expected:(sync_view_token sync) batch
    |> T.require_ok ~behavior
  in
  let decrypted = Option.map (fun request -> decrypt_submitted_request request behavior) crypto in
  match Database.apply_authoritative database prepared ~decrypted with
  | Ok (Authoritative_applied commit) ->
    T.require
      (List.exists
         (fun (terminal : terminal_receipt) ->
            match terminal.receipt with
            | Applied_receipt value -> Graph.Uuid.equal value.mutation_id local.mutation_id
            | _ -> false)
         commit.terminal_receipts)
      "hidden descendant delete did not acknowledge its accepted mutation"
  | Ok (Authoritative_deferred _) ->
    Alcotest.fail "hidden descendant delete unexpectedly deferred authoritative echo"
  | Error (Authoritative_integrity_failure detail) ->
    Alcotest.failf "hidden descendant delete failed integrity validation: %s" detail
  | Error _ -> Alcotest.fail "hidden descendant delete failed before integrity validation"
;;

let database_cases =
  stale_cases
  @ [ T.database_case
        "rejected status rename restores catalog"
        rejected_status_rename_restores_catalog
    ; Alcotest.test_case
        "reopen never reuses a terminal batch identity"
        `Quick
        reopened_submission_does_not_reuse_terminal_batch
    ; T.database_case
        "empty sync view has checkpoint and no submissions"
        empty_sync_view_has_checkpoint_and_no_submissions
    ; T.database_case
        "empty submission group fails atomically"
        empty_submission_group_fails_before_durability
    ; T.database_case
        "outbox crypto results are validated before application"
        outbox_crypto_results_are_validated_before_application
    ; T.database_case "queued local commit is queryable" queued_local_commit_is_queryable
    ; Alcotest.test_case "SQLite open failure rolls back outbox submission"
        `Quick outbox_open_failure_is_atomic
    ; T.database_case
        "local submission uses normalized transaction"
        local_submission_uses_normalized_transaction
    ; T.database_case
        "local submission uses server-compatible fractional indices"
        local_submission_uses_server_compatible_fractional_indices
    ; T.database_case
        "submit is atomic and retry is byte-identical"
        (atomic_submit_and_retry_are_byte_identical ~advance:false)
    ; T.database_case
        "retry preserves its frozen baseline after an authoritative change"
        (atomic_submit_and_retry_are_byte_identical ~advance:true)
    ; T.database_case
        "submission rejects an unfrozen queued dependency"
        submission_rejects_unfrozen_queued_dependency
    ; T.database_case
        "submission rejects reordered members"
        submission_rejects_reordered_members
    ; T.database_case
        "stale sync token changes nothing"
        stale_sync_token_fails_without_state_change
    ; T.database_case
        "delete submission is singleton-only"
        delete_submission_requires_singleton
    ; T.database_case
        "delete submission freezes complete wire footprint"
        delete_submission_freezes_complete_wire_footprint
    ; T.database_case
        "accepted delete includes hidden property value descendants"
        accepted_delete_includes_hidden_property_value_descendant
    ; T.database_case
        "admission charges plaintext and protected bytes"
        admission_charges_plaintext_and_protected_bytes
    ; Alcotest.test_case
        "dependency shadow is admitted at first submission"
        `Quick
        dependency_shadow_is_admitted_at_first_submission
    ; T.database_case "acceptance is transport-only" acceptance_is_transport_only
    ; T.database_case
        "acceptance barrier cannot precede submission interval"
        acceptance_barrier_cannot_precede_submission_interval
    ; T.database_case
        "matching state does not replace origin evidence"
        matching_state_does_not_replace_origin_evidence
    ; T.database_case
        "definitive rejection rolls back once"
        definitive_rejection_rolls_back_once
    ; Alcotest.test_case
        "SQLite open failure rolls back blocked discard"
        `Quick
        discard_open_failure_is_atomic
    ; T.database_case
        "authoritative batch updates logical snapshot"
        authoritative_batch_updates_the_logical_snapshot
    ; T.database_case
        "authoritative rebase replans queued ordinary mutation"
        authoritative_rebase_replans_queued_ordinary_mutation
    ; T.database_case
        "retained effect order and frozen snapshot"
        retained_effect_order_and_frozen_snapshot
    ; T.database_case
        "authoritative rebase terminalizes queued no-change"
        authoritative_rebase_terminalizes_queued_no_change
    ; T.database_case
        "authoritative rebase blocks transitive queued dependency"
        authoritative_rebase_blocks_transitive_queued_dependency
    ; T.database_case
        "authoritative crypto is correlated and applied"
        authoritative_crypto_is_correlated_and_applied
    ; T.database_case
        "submitted delete defers authoritative batch until transport outcome"
        submitted_delete_defers_authoritative_batch_until_transport_outcome
    ; T.database_case
        "Pull-first delete conflict proves non-execution"
        pull_first_delete_conflict_proves_non_execution
    ; T.database_case
        "Stale delete resolves after equivalent authoritative delete"
        stale_delete_resolves_to_no_change_after_equivalent_authoritative_delete
    ; T.database_case
        "Stale delete without conflict becomes blocked at barrier"
        stale_delete_without_conflict_becomes_blocked_at_barrier
    ; T.database_case
        "accepted member terminalizes at authoritative barrier"
        accepted_member_terminalizes_at_its_authoritative_barrier
    ; T.database_case
        "accepted member allows reordered normalized datoms"
        accepted_member_allows_reordered_normalized_datoms
    ; T.database_case
        "accepted member rejects wrong payload digest"
        accepted_member_rejects_wrong_payload
    ; T.database_case
        "accepted member rejects extra touched fact"
        accepted_member_rejects_extra_touched_fact
    ; T.database_case
        "accepted member uses intermediate barrier root"
        accepted_member_uses_intermediate_barrier_root
    ; T.database_case
        "covered acceptance uses combined group requirements"
        covered_acceptance_uses_combined_group_requirements
    ; T.database_case
        "accepted delete rejects missing own incorporation"
        accepted_delete_rejects_missing_own_incorporation
    ; T.database_case
        "accepted delete allows server normalized order"
        accepted_delete_allows_server_normalized_order
    ; T.database_case
        "accepted default-property delete settles holder replacement"
        accepted_default_property_delete_settles_holder_replacement
    ; Alcotest.test_case
        "accepted delete replays server cleanup after reopen"
        `Quick
        accepted_delete_replays_server_cleanup_after_reopen
    ; T.database_case
        "queued delete yields to remote change before submission"
        queued_delete_yields_to_remote_change_before_submission
    ; T.database_case
        "queued delete detects a new remote descendant"
        queued_delete_detects_new_remote_descendant
    ; T.database_case
        "queued default-property delete detects a new holder"
        queued_default_property_delete_detects_new_holder
    ; T.database_case
        "submitted save retains its dependency shadow"
        submitted_save_retains_required_block_shadow
    ; T.database_case
        "partial rejection preserves prefix and retries independent suffix"
        partial_rejection_preserves_prefix_and_retries_independent_suffix
    ; T.database_case
        "invalid partial rejection partition fails before durability"
        invalid_partial_rejection_partition_fails_before_durability
    ; T.database_case
        "partial rejection blocks suffix dependent on failed insert"
        partial_rejection_blocks_suffix_dependent_on_failed_insert
    ]
;;

let queued_delete_survives_own_append_echo ?(existing_block=false) ?(remote_later=false) ~remote_change db =
 let behavior="queued delete follows own append echo" in
 let root=if existing_block then T.authoritative_block_uuid else T.mutation_uuid 9001 in
 let append=Types.Append_journal {mutation_id=T.mutation_uuid 9002;page=T.mutation_uuid 9003;
 title="2026-11-07";journal_day=20261107;
 root={uuid=root;title="Synthetic capture";task_status=None;bot_page=None;children=Rrbvec.empty}} in
 let mutation = if existing_block then
   Types.Save_block {mutation_id=T.mutation_uuid 9002;block=root;title="Own saved title"}
   else append in
 let expected = if existing_block then T.delete_precondition db ~block:root ~behavior
   else T.empty_precondition ~behavior in
 let intent=Database.persist_local_intent db ~namespace:(String.make 64 'a') ~payload:"append"
 ~expected mutation |> T.require_ok ~behavior in
 let proof=Database.commit_local_intent db intent |> T.require_ok ~behavior in
 let local=Database.intent_commit_outcome proof in
 let deletion=Types.Delete_blocks{mutation_id=T.mutation_uuid 9004;root} in
 ignore(T.commit_mutation db ~expected:(T.delete_precondition db ~block:root ~behavior) deletion ~behavior);
 let submitted=submit_one db local behavior in
 let wire=server_transaction ~mutation_id:local.mutation_id ~operation:"append-journal" submitted in
 let barrier={through=server_cursor 1;checksum=checksum "1111111111111111"} in
 let sync=Database.inspect_sync db |> T.require_ok ~behavior in
 let prepared,_=Database.begin_outbox_transition db ~expected:(sync_view_token sync)
 (Accept_group{batch_id=submission_batch_id submitted;barrier}) |> T.require_ok ~behavior in
 ignore(Database.apply_outbox_transition db prepared ~encrypted:None |> T.require_ok ~behavior);
 let transactions = [authoritative_transaction ~cursor:(server_cursor 1)
   ~transaction:(encoded ~maximum_bytes:65536 wire)] in
 let transactions = if not remote_change then transactions else
   transactions @ [authoritative_transaction ~cursor:(server_cursor 2)
     ~transaction:(encoded (Printf.sprintf
       "[[\"~:db/add\",[\"~:block/uuid\",\"~u%s\"],\"~:block/updated-at\",1704067200999]]"
       (Graph.Uuid.to_string root)))] in
 let batch=authoritative_batch ~maximum_count:16 ~maximum_bytes:65536
 ~transactions
 ~through:(server_cursor (if remote_change then 2 else 1)) ~checksum:(Some barrier.checksum) |> T.require_ok ~behavior in
 let sync=Database.inspect_sync db |> T.require_ok ~behavior in
 let prepared,crypto=Database.begin_authoritative db ~expected:(sync_view_token sync) batch |> T.require_ok ~behavior in
 let decrypted=Option.map(fun req->decrypt_submitted_request req behavior)crypto in
 let commit=match Database.apply_authoritative db prepared ~decrypted |> T.require_ok ~behavior with
 |Authoritative_applied c->c|_->failwith "deferred" in
 let remote_won = List.exists (fun terminal -> match terminal.receipt with
   | Remote_won_receipt r -> Graph.Uuid.equal r.mutation_id (T.mutation_uuid 9004)
   | _ -> false) commit.terminal_receipts in
 T.require (remote_won = remote_change) "own echo was mistaken for a remote delete conflict";
 let sync=Database.inspect_sync db |> T.require_ok ~behavior in
 T.require (List.length (sync_view_submissions sync) = if remote_change then 0 else 1)
   "queued delete was lost or genuine remote conflict was ignored";
 let snapshot=Database.current_snapshot db |> T.require_ok ~behavior in
 let present=match Database.get_outline_blocks snapshot [root] |> T.require_ok ~behavior with
   | [Present_block _] -> true | _ -> false in
 Database.release_snapshot snapshot;
 T.require (present = remote_change) "own echo resurrected locally deleted block";
 if remote_later then (
   let remote = Printf.sprintf
     "[[\"~:db/add\",[\"~:block/uuid\",\"~u%s\"],\"~:block/updated-at\",1704067200999]]"
     (Graph.Uuid.to_string root) in
   let later = commit_plain_authoritative db ~cursor:(server_cursor 2) remote behavior in
   T.require (List.exists (fun terminal -> match terminal.receipt with
     | Remote_won_receipt r -> Graph.Uuid.equal r.mutation_id (T.mutation_uuid 9004)
     | _ -> false) later.terminal_receipts)
     "real remote change in a later batch did not win")
 else if not remote_change then (
   let prepared, request, _ = prepare_submit db [T.mutation_uuid 9004] behavior in
   let protected = protect request behavior in
   let sent = Database.apply_outbox_transition db prepared ~encrypted:(Some protected)
     |> T.require_ok ~behavior in
   T.require (Option.is_some sent.submission_batch) "preserved delete cannot submit")
;;

let () =
  Alcotest.run
    "logseq_overlay_db sync"
    [ "atomic append",[T.database_case "tail survives later submitted shadow" atomic_append_tail_includes_later_submitted_shadow;
      T.database_case "mixed-day queued prefix uses incremental owners" atomic_append_queue_replans_actual_owners;
      atomic_append_with_reopen "complete protected transaction echoes atomically" ~remote_day:false;
      atomic_append_with_reopen
        "complete protected transaction accepts server-reordered datoms"
        ~remote_day:false ~reorder_wire:reverse_transit_operations;
      atomic_append_with_reopen "accepted Bot capture settles after clearing its default TODO" ~remote_day:false ~clear_follow_up:true;
      with_reopened_overlay "inserted Bot follow-ups require numeric schedules and preserve initial status" insert_bot_follow_up_with_status;
      atomic_append_with_reopen "queued append adopts remote day and follows its tail" ~remote_day:true;
      T.database_case "journal catalog keeps submitted page shadow" submitted_append_page_shadow_stays_in_journal_index;
      Alcotest.test_case "retired Capture keeps queued content" `Quick retired_capture_keeps_queued_content]
    ; "task tags",
      [ T.database_case "clear preserves title and unrelated tags" (clear_removes_only_builtin_task ~stale:false)
      ; T.database_case "stale clear still removes Task when only status was cleared remotely" (clear_removes_only_builtin_task ~stale:true)
      ; Alcotest.test_case "legacy append keeps tags across reopen and echo" `Quick (legacy_task_tag_submission ~append:true)
      ; Alcotest.test_case "legacy clear keeps tags across reopen and echo" `Quick (legacy_task_tag_submission ~append:false)
      ; Alcotest.test_case "legacy queued append keeps tags" `Quick (legacy_task_tag_submission ~recovery:`Queued ~append:true)
      ; Alcotest.test_case "legacy queued clear keeps tags" `Quick (legacy_task_tag_submission ~recovery:`Queued ~append:false)
      ; Alcotest.test_case "legacy stale append keeps tags" `Quick (legacy_task_tag_submission ~recovery:`Stale ~append:true)
      ; Alcotest.test_case "legacy stale clear keeps tags" `Quick (legacy_task_tag_submission ~recovery:`Stale ~append:false)
      ]
    ; "empty authoritative compatibility",
      [ T.database_case "empty array advances only sync state" (empty_authoritative_preserves_logical_state "[]")
      ; T.database_case "empty Transit list advances only sync state" (empty_authoritative_preserves_logical_state
          (Transit_native.Transit.Json.to_string (Transit_core.Json.List [])))
      ; T.database_case "mixed batch preserves empty cursor slots" empty_authoritative_mixed_batch
      ; Alcotest.test_case "empty cursor and revision survive reopen" `Quick empty_authoritative_survives_reopen
      ; Alcotest.test_case "late decode failure rolls back mixed batch" `Quick (empty_authoritative_failure_is_atomic ~storage:false)
      ; Alcotest.test_case "storage failure rolls back mixed batch" `Quick (empty_authoritative_failure_is_atomic ~storage:true)
      ; T.database_case "empty payload keeps both token guards" empty_authoritative_keeps_token_guards
      ; T.database_case "malformed neighbours and empty outer batch reject" empty_authoritative_keeps_invalid_input_rejection ]
    ; "authoritative writer recovery",
      [ Alcotest.test_case "confirmed rollback preserves the attached mirror" `Quick
          (authoritative_writer_recovery `Clean_rollback)
      ; Alcotest.test_case "changed checkpoint refuses recovery" `Quick
          (authoritative_writer_recovery `Checkpoint_changed)
      ; Alcotest.test_case "changed outbox revision refuses recovery" `Quick
          (authoritative_writer_recovery `Outbox_revision_changed)
      ; Alcotest.test_case "changed outbox encoding refuses recovery" `Quick
          (authoritative_writer_recovery `Outbox_record_changed)
      ; Alcotest.test_case "unconfirmed rollback leaves the writer fatal" `Quick
          (authoritative_writer_recovery `Unconfirmed_rollback) ]
    ; "queued delete own echoes", [
        T.database_case "queued delete survives own append echo"
          (queued_delete_survives_own_append_echo ~remote_change:false);
        T.database_case "queued delete still yields to remote edit after own echo"
          (queued_delete_survives_own_append_echo ~remote_change:true);
        T.database_case "queued delete yields to later remote batch after own echo"
          (queued_delete_survives_own_append_echo ~remote_later:true ~remote_change:false);
        T.database_case "queued delete survives earlier local save echo"
          (queued_delete_survives_own_append_echo ~existing_block:true ~remote_change:false)]
    ; "validated wire inputs", pure_cases
    ; "protected same-value rewrites", protected_retraction_cases
    ; "durable sync view", database_cases ]
;;
