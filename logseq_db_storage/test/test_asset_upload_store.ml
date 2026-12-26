module S = Logseq_db_storage.Asset_upload_store
module I = Logseq_db_types.Asset_upload_intent
module A = Logseq_db_types.Asset_descriptor
module U = Logseq_db_types.Graph_types.Uuid

let get = function
  | Ok x -> x
  | Error e -> failwith e
;;

let uuid n = get (U.of_string (Printf.sprintf "00000000-0000-4000-8000-%012d" n))

let intent ?(origin = "https://sync.example") ?(graph = uuid 1) ?(account = "user") n =
  get
    (I.prepare
       ~replace_reference:(Some (uuid 99))
       ~operation_id:(uuid n)
       ~origin
       ~account
       ~graph
       ~asset:(uuid (n + 100))
       ~version:(get (A.version ~checksum:(String.make 64 'a') ~file_type:"png"))
       ~title:"Fixture image"
       ~size:4L
       ~staged_file:("staged-" ^ string_of_int n)
       ~target:(uuid 4)
       ~local_mutation:(uuid (n + 200))
       ~metadata_mutation:(uuid (n + 300))
       ~journal_day:None
       ~journal_title:None)
;;

let migration_name = "asset-upload-intents-journal-format-v1"
let migration_path path = Filename.concat (Filename.dirname path) "migration.sqlite"

let remove_database path =
  List.iter
    (fun suffix ->
      let file = path ^ suffix in
      if Sys.file_exists file then Sys.remove file)
    [ ""; "-journal"; "-wal"; "-shm" ]
;;

let rec remove_tree path =
  if Sys.file_exists path then
    if Sys.is_directory path then (
      Sys.readdir path |> Array.iter (fun name -> remove_tree (Filename.concat path name));
      Sys.rmdir path)
    else Sys.remove path
;;

let fixture test =
  let path = Filename.temp_file "asset-upload" ".sqlite" in
  Sys.remove path;
  let directory = path ^ "-dir" in
  Sys.mkdir directory 0o700;
  let path = Filename.concat directory "asset-upload-intents.sqlite" in
  Fun.protect
    ~finally:(fun () -> remove_tree directory)
    (fun () -> test path)
;;

let with_open_db path f =
  let db = Sqlite3.db_open path in
  Fun.protect ~finally:(fun () -> ignore (Sqlite3.db_close db)) (fun () -> f db)
;;

let exec db sql = Sqlite3.Rc.check (Sqlite3.exec db sql)

let scalar db sql =
  let stmt = Sqlite3.prepare db sql in
  Fun.protect
    ~finally:(fun () -> ignore (Sqlite3.finalize stmt))
    (fun () ->
      match Sqlite3.step stmt with
      | Sqlite3.Rc.ROW -> Sqlite3.column_int stmt 0
      | _ -> Alcotest.fail ("query returned no row: " ^ sql))
;;

let stored_payload db operation =
  let stmt =
    Sqlite3.prepare db "SELECT payload FROM asset_upload_intents WHERE operation=?"
  in
  Fun.protect
    ~finally:(fun () -> ignore (Sqlite3.finalize stmt))
    (fun () ->
      Sqlite3.Rc.check (Sqlite3.bind_text stmt 1 (U.to_string operation));
      match Sqlite3.step stmt with
      | Sqlite3.Rc.ROW -> Some (Sqlite3.column_text stmt 0)
      | Sqlite3.Rc.DONE -> None
      | _ -> Alcotest.fail "upload payload query failed")
;;

let migrate path =
  get
    (Logseq_db_storage.App_migrations.run
       ~application_support_directory:(Filename.dirname path))
;;

let contains text needle =
  let length = String.length needle in
  let rec loop offset =
    offset + length <= String.length text
    && (String.sub text offset length = needle || loop (offset + 1))
  in
  loop 0
;;

let with_schema_db path f =
  with_open_db path (fun db ->
    get (S.initialize_database db);
    f db)
;;

let with_open_writable path f =
  let db = get (S.open_writable ~database_path:path) in
  Fun.protect ~finally:(fun () -> ignore (Sqlite3.db_close db)) (fun () -> f db)
;;

let with_db path f = with_open_writable path f
;;

let insert_upload_row db (checkpoint : I.t) payload =
  let stmt =
    Sqlite3.prepare
      db
      "INSERT INTO asset_upload_intents(operation,origin,account,graph,revision,payload) \
       VALUES(?,?,?,?,?,?)"
  in
  Fun.protect
    ~finally:(fun () -> ignore (Sqlite3.finalize stmt))
    (fun () ->
      Sqlite3.Rc.check
        (Sqlite3.bind_values
           stmt
           [ Sqlite3.Data.TEXT (U.to_string checkpoint.operation_id)
           ; Sqlite3.Data.TEXT checkpoint.origin
           ; Sqlite3.Data.TEXT checkpoint.account
           ; Sqlite3.Data.TEXT (U.to_string checkpoint.graph)
           ; Sqlite3.Data.INT (Int64.of_int checkpoint.revision)
           ; Sqlite3.Data.TEXT payload
           ]);
      Sqlite3.Rc.check (Sqlite3.step stmt))
;;

let restart () =
  fixture (fun path ->
    let original = intent 2 in
    with_db path (fun db -> get (S.save db ~expected:None original));
    with_db path (fun db ->
      Alcotest.(check bool)
        "checkpoint survives reopening"
        true
        (get (S.read db ~operation:original.operation_id) = Some original)))
;;

let atomic_revision () =
  fixture (fun path ->
    with_db path (fun db ->
      let initial = intent 2 in
      get (S.save db ~expected:None initial);
      get (S.save db ~expected:None initial);
      let local = get (I.advance initial Local_committed) in
      get (S.save db ~expected:(Some 0) local);
      Alcotest.(check bool)
        "stale checkpoint rejected"
        true
        (Result.is_error (S.save db ~expected:None initial));
      let cancelled = get (I.advance initial Cancelled) in
      Alcotest.(check bool)
        "CAS rejects conflicting checkpoint"
        true
        (Result.is_error (S.save db ~expected:(Some 0) cancelled));
      Alcotest.(check bool)
        "current phase retained"
        true
        (get (S.read db ~operation:initial.operation_id) = Some local)))
;;

let paging () =
  fixture (fun path ->
    with_db path (fun db ->
      List.iter
        (fun i -> get (S.save db ~expected:None i))
        [ intent 2; intent 3; intent ~account:"other" 4 ];
      let page after =
        get
          (S.list
             db
             ~origin:"https://sync.example"
             ~account:"user"
             ~graph:(uuid 1)
             ~after
             ~limit:1)
      in
      let first = page None in
      Alcotest.(check int) "bounded first page" 1 (List.length first);
      let second = page (Some (List.hd first).operation_id) in
      Alcotest.(check int) "bounded second page" 1 (List.length second);
      Alcotest.(check int)
        "account scoped end"
        0
        (List.length (page (Some (List.hd second).operation_id)))))
;;

let scoped_cleanup () =
  fixture (fun path ->
    let a = intent 2
    and b = intent ~graph:(uuid 8) 3
    and c = intent ~account:"other" 4
    and d = intent ~origin:"https://other.example" 5 in
    with_db path (fun db ->
      List.iter (fun i -> get (S.save db ~expected:None i)) [ a; b; c; d ];
      let captured = get (S.capture_graph db ~namespace:(String.make 64 'a') ~origin:a.origin ~account:a.account ~graph:a.graph) in
      get (S.delete_captured_graph db captured);
      get (S.delete_captured_graph db captured);
      Alcotest.(check bool)
        "selected graph removed"
        true
        (get (S.read db ~operation:a.operation_id) = None);
      List.iter
        (fun i ->
           Alcotest.(check bool)
             "other scope retained"
             true
             (get (S.read db ~operation:i.I.operation_id) = Some i))
        [ b; c; d ];
      get (S.delete_account db ~origin:b.origin ~account:b.account ~input_namespaces:Seq.empty));
    with_db path (fun db ->
      Alcotest.(check bool)
        "account cleanup survives restart"
        true
        (get (S.read db ~operation:b.operation_id) = None);
      List.iter
        (fun i ->
           Alcotest.(check bool)
             "other owner survives restart"
             true
             (get (S.read db ~operation:i.I.operation_id) = Some i))
        [ c; d ]))
;;

let generated_checkpoint_validation () =
  fixture (fun path ->
    with_db path (fun db ->
      let original = intent 2 in
      get (S.save db ~expected:None original);
      let payload = ref "" in
      Sqlite3.Rc.check
        (Sqlite3.exec db "SELECT payload FROM asset_upload_intents" ~cb:(fun row _ ->
           payload := Option.get row.(0)));
      let replace before after source =
        let n = String.length before in
        let rec find i =
          if i + n > String.length source
          then source
          else if String.sub source i n = before
          then
            String.sub source 0 i
            ^ after
            ^ String.sub source (i + n) (String.length source - i - n)
          else find (i + 1)
        in
        find 0
      in
      let write payload =
        let stmt = Sqlite3.prepare db "UPDATE asset_upload_intents SET payload=?" in
        Fun.protect
          ~finally:(fun () -> ignore (Sqlite3.finalize stmt))
          (fun () ->
             Sqlite3.Rc.check (Sqlite3.bind_text stmt 1 payload);
             Sqlite3.Rc.check (Sqlite3.step stmt))
      in
      let reject label expected payload =
        write payload;
        match S.read db ~operation:original.operation_id with
        | Error message -> Alcotest.(check string) label expected message
        | Ok _ -> Alcotest.fail "invalid checkpoint was accepted"
      in
      reject "invalid JSON excludes sensitive input" "Upload checkpoint JSON is invalid"
        "SENSITIVE-fixture-body";
      reject "unsupported version" "Unsupported upload checkpoint format"
        (replace "\"format_version\":1" "\"format_version\":2" !payload);
      Alcotest.(check bool) "generated phase variant" true (String.contains !payload '[');
      reject
        "old checkpoint phase rejected"
        "Upload checkpoint shape is invalid"
        (replace "[\"Prepared\"]" "\"prepared\"" !payload);
      reject
        "invalid UUID rejected"
        (Logseq_db_types.Failure_diagnostic.create ~operation:"restoreUploads"
           ~reason:"invalidContent" ~source:"invalid UUID" ()
         |> Logseq_db_types.Failure_diagnostic.encode)
        (replace (U.to_string original.graph) "not-a-uuid" !payload);
      reject "negative asset size rejected" "Upload checkpoint intent is invalid" (replace "\"size\":4" "\"size\":-1" !payload);
      reject
        "revision invariant rejected"
        "Upload checkpoint phase is invalid"
        (replace "\"revision\":0" "\"revision\":-1" !payload);
      Alcotest.(check bool) "oversized encoded checkpoint rejected" true
        (Result.is_error (S.save db ~expected:None
           (intent ~origin:(String.make 8193 'x') 3)));
      write !payload;
      Alcotest.(check bool)
        "valid generated checkpoint recovers"
        true
        (get (S.read db ~operation:original.operation_id) = Some original)))
;;

let exact_retirement_preserves_new_and_changed_operations () =
  fixture (fun path ->
    let first = intent 2 and second = intent 3 and replacement = intent 8 in
    let captured = with_db path (fun db ->
      get (S.save db ~expected:None first); get (S.save db ~expected:None second);
      get (S.capture_graph db ~namespace:(String.make 64 'a') ~origin:first.origin ~account:first.account ~graph:first.graph)) in
    let captured = S.captured_graph_to_yojson captured |> S.captured_graph_of_yojson |> get in
    with_db path (fun db ->
      get (S.save db ~expected:None replacement);
      let changed = get (I.advance second Local_committed) in
      get (S.save db ~expected:(Some second.revision) changed);
      Alcotest.(check bool) "changed captured checkpoint defers cleanup" true
        (Result.is_error (S.delete_captured_graph db captured));
      Alcotest.(check bool) "failed cleanup retains every captured row" true
        (get (S.read db ~operation:first.operation_id) = Some first);
      Alcotest.(check bool) "new operation survives failed old cleanup" true
        (get (S.read db ~operation:replacement.operation_id) = Some replacement)))
;;

let exact_retirement_survives_restart_and_replacement () =
  fixture (fun path ->
    let old = intent 2 and fresh = intent 8 in
    let captured = with_db path (fun db ->
      get (S.save db ~expected:None old);
      get (S.capture_graph db ~namespace:(String.make 64 'a') ~origin:old.origin ~account:old.account ~graph:old.graph)) in
    with_db path (fun db ->
      get (S.save db ~expected:None fresh);
      get (S.delete_captured_graph db captured));
    with_db path (fun db ->
      get (S.delete_captured_graph db captured);
      Alcotest.(check bool) "old captured row absent" true (get (S.read db ~operation:old.operation_id) = None);
      Alcotest.(check bool) "new same-graph row retained after replay" true
        (get (S.read db ~operation:fresh.operation_id) = Some fresh)))
;;

let retirement_capture_decode_causes () =
  let check expected input = match S.captured_graph_of_yojson input with
    | Error message -> Alcotest.(check string) "finite retirement cause" expected message
    | Ok _ -> Alcotest.fail "invalid capture was accepted" in
  check "Retirement capture shape is invalid" (`String "SENSITIVE-fixture-body");
  check "Unsupported retirement capture format" (`Assoc ["version", `Int 99]);
  check "Retirement capture graph identity is invalid"
    (`Assoc ["version", `Int 1; "origin", `String "synthetic";
      "account", `String "synthetic"; "graph", `String "SENSITIVE-invalid-uuid"])
;;

let input_schema_additive_and_readonly_reopen () =
  let module M=Logseq_db_storage.Mutation_effect_store in
  let namespace=String.make 64 'a' in
  fixture(fun path->
    let old=intent 820 in
    with_db path(fun db->
      get(S.save db ~expected:None old);
      get(S.initialize_database db);
      let stmt=Sqlite3.prepare db "SELECT count(*) FROM sqlite_master WHERE name IN ('overlay_intents_v1','overlay_intents_pending_v1')" in
      Fun.protect ~finally:(fun()->ignore(Sqlite3.finalize stmt))(fun()->
        Alcotest.(check bool) "schema inspect succeeds" true(Sqlite3.step stmt=Sqlite3.Rc.ROW);
        Alcotest.(check int) "input reservation table and recovery index exist" 2(Sqlite3.column_int stmt 0));
      let row=M.prepare db ~namespace ~mutation_id:(uuid 821) ~payload:"canonical complete source bytes" |> Result.get_ok in
      Alcotest.(check bool) "reservation is unknown before real Prepared" true(row.evidence=None);
      get(S.initialize_database db);
      Alcotest.(check bool) "migration preserves old upload checkpoint" true(S.read db ~operation:old.operation_id=Ok(Some old)));
    let db=Sqlite3.db_open ~mode:`READONLY path in
    Fun.protect ~finally:(fun()->ignore(Sqlite3.db_close db))(fun()->
      let page=M.pending db ~namespace ~after:None ~limit:1 |> Result.get_ok in
      Alcotest.(check bool) "unknown input survives genuinely readonly restart" true
        (match page.items with [row]->row.payload="canonical complete source bytes" && row.evidence=None && not row.acknowledged|_->false);
      Alcotest.(check bool) "unknown reservation cannot be acknowledged away" true
        (Result.is_error(M.acknowledge db ~namespace ~mutation_id:(uuid 821) ~evidence:"invented"))))
;;

let input_owner ?(namespace=String.make 64 'a') ?(account="user") () :S.Inputs.owner =
  {namespace;origin="https://sync.example";account;graph=uuid 1}
;;

let source_input ?(source_file="/isolated-picker/source.png") ?(namespace=String.make 64 'a') ?(journal_day=None) prepared =
  let source:Logseq_db_types.Asset_import.t={operation=prepared.I.operation_id;asset=prepared.asset;
    target=prepared.target;replace_reference=prepared.replace_reference;local_mutation=prepared.local_mutation;
    metadata_mutation=prepared.metadata_mutation;source_file;title=prepared.title;file_type=prepared.version.file_type; journal_day } in
  Logseq_db_types.Asset_import.Pure_intent.create ~namespace source |> Result.get_ok
;;

let strip_json_field key source =
  let needle = "\"" ^ key ^ "\":" in
  let n = String.length needle and length = String.length source in
  let rec find i =
    if i + n > length then source
    else if String.sub source i n = needle then remove i
    else find (i + 1)
  and remove i =
    let value_start = i + n in
    let value_end =
      if value_start + 4 <= length && String.sub source value_start 4 = "null" then value_start + 4
      else if value_start < length && source.[value_start] = '"' then
        let rec quote j = if source.[j] = '"' then j + 1 else quote (j + 1) in
        quote (value_start + 1)
      else
        let rec plain j =
          if j >= length || source.[j] = ',' || source.[j] = '}' then j else plain (j + 1)
        in plain value_start
    in
    if i > 0 && source.[i - 1] = ','
    then String.sub source 0 (i - 1) ^ String.sub source value_end (length - value_end)
    else if value_end < length && source.[value_end] = ','
    then String.sub source 0 i ^ String.sub source (value_end + 1) (length - value_end - 1)
    else String.sub source 0 i
  in
  find 0
;;

let strip_json_fields keys bytes = List.fold_left (fun text key -> strip_json_field key text) bytes keys

let legacy_checkpoint_payload checkpoint =
  strip_json_fields [ "journal_day"; "journal_title" ] (I.Pure_codec.encode checkpoint)
;;

let input_legacy_paging_uses_last_visible_cursor () =
  let module R = S.Inputs in
  fixture (fun path -> with_db path (fun db ->
    let first = intent 950 and second = intent 951 in
    let owner = input_owner () in
    let seed (prepared : I.t) =
      let input = source_input prepared in
      ignore (get (R.reserve db ~owner ~input));
      ignore (get (R.commit_prepared db ~owner ~input prepared))
    in
    seed first;
    let legacy = intent 952 in
    let old_input = strip_json_fields ["journal_day"] (Logseq_db_types.Asset_import.Pure_intent.encode (source_input legacy)) in
    let old_proof = strip_json_fields ["journal_day"; "journal_title"] (I.Pure_codec.encode legacy) in
    let stmt = Sqlite3.prepare db "INSERT INTO overlay_intents_v1(namespace,mutation_id,payload,evidence) VALUES(?,?,?,?)" in
    Fun.protect ~finally:(fun () -> ignore (Sqlite3.finalize stmt)) (fun () ->
      Sqlite3.Rc.check (Sqlite3.bind_values stmt
        [ Sqlite3.Data.TEXT owner.namespace
        ; Sqlite3.Data.TEXT (U.to_string legacy.operation_id)
        ; Sqlite3.Data.BLOB old_input; Sqlite3.Data.BLOB old_proof ]);
      Sqlite3.Rc.check (Sqlite3.step stmt));
    seed second;
    let page = get (R.pending db ~owner ~after:None ~maximum_items:2 ~maximum_bytes:32768) in
    Alcotest.(check bool) "skipped trailing legacy row returns last visible cursor" true
      (match page.items with
       | [row] -> Logseq_db_types.Asset_import.Pure_intent.operation row.input = first.operation_id
                  && page.next = Some row.sequence
       | _ -> false);
    let next = get (R.pending db ~owner ~after:page.next ~maximum_items:2 ~maximum_bytes:32768) in
    Alcotest.(check bool) "next page skips legacy and reaches visible end" true
      (match next.items with
       | [row] -> Logseq_db_types.Asset_import.Pure_intent.operation row.input = second.operation_id
                  && next.next = None
       | _ -> false);
    let one = get (R.pending db ~owner ~after:None ~maximum_items:1 ~maximum_bytes:32768) in
    Alcotest.(check bool) "limit one returns only a visible item with its own cursor" true
      (match one.items with
       | [row] -> Logseq_db_types.Asset_import.Pure_intent.operation row.input = first.operation_id
                  && one.next = Some row.sequence
       | _ -> false);
    let tail = get (R.pending db ~owner ~after:(Some (List.hd one.items).sequence) ~maximum_items:1 ~maximum_bytes:32768) in
    Alcotest.(check bool) "limit one tail skips leading legacy to next visible item" true
      (match tail.items with
       | [row] -> Logseq_db_types.Asset_import.Pure_intent.operation row.input = second.operation_id
                  && tail.next = None
       | _ -> false);
    let tail_end = get (R.pending db ~owner ~after:(Some (List.hd tail.items).sequence) ~maximum_items:1 ~maximum_bytes:32768) in
    Alcotest.(check bool) "limit one tail reaches complete empty" true
      (tail_end.items = [] && tail_end.next = None)))
;;

let account_cleanup_retires_complete_inputs () =
  let module R = S.Inputs in
  fixture (fun path ->
    let a = intent 900 and b = intent ~graph:(uuid 8) 901
    and c = intent ~account:"other" 902
    and d = intent ~origin:"https://other.example" 903
    and pending = intent ~graph:(uuid 9) 904
    and foreign_pending = intent ~account:"other" ~graph:(uuid 10) 905 in
    let owner namespace (prepared : I.t) : R.owner =
      {namespace=String.make 64 namespace;origin=prepared.origin;
       account=prepared.account;graph=prepared.graph} in
    let entries = List.map (fun (namespace, prepared) ->
      let owner = owner namespace prepared in
      owner, source_input ~namespace:owner.namespace prepared, prepared)
      ['a',a; 'b',b; 'c',c; 'd',d; 'e',pending; 'f',foreign_pending] in
    with_db path (fun db ->
      List.iter (fun (owner, input, prepared) ->
        ignore (get (R.reserve db ~owner ~input));
        if prepared.I.operation_id <> pending.operation_id
           && prepared.operation_id <> foreign_pending.operation_id then
          ignore (get (R.commit_prepared db ~owner ~input prepared))) entries;
      let owner, input, _ = List.nth entries 1 in
      let proof = get (R.read db ~owner ~operation:b.operation_id)
        |> Option.get |> fun row -> Option.get row.evidence in
      get (R.acknowledge db ~owner ~input ~evidence:proof);
      get (S.delete_account db ~origin:a.origin ~account:a.account
        ~input_namespaces:(List.to_seq [String.make 64 'a';String.make 64 'b';String.make 64 'e']));
      List.iter (fun (owner, _, prepared) ->
        let removed = prepared.I.origin=a.origin && prepared.account=a.account in
        Alcotest.(check bool) "account input retirement is exact" removed
          (get (R.read db ~owner ~operation:prepared.operation_id)=None);
        Alcotest.(check bool) "checkpoint follows the same account retirement" removed
          (get (S.read db ~operation:prepared.operation_id)=None))
        (List.filter (fun (_,_,prepared)->prepared.I.operation_id<>pending.operation_id
          && prepared.operation_id<>foreign_pending.operation_id) entries);
      let owner,_,_ = List.nth entries 4 in
      Alcotest.(check bool) "unprepared source retires with its account" true
        (get (R.read db ~owner ~operation:pending.operation_id)=None);
      get (S.delete_account db ~origin:a.origin ~account:a.account
        ~input_namespaces:(List.to_seq [String.make 64 'a';String.make 64 'b';String.make 64 'e'])));
    with_db path (fun db ->
      List.iter (fun (owner,_,prepared) ->
        let removed = prepared.I.origin=a.origin && prepared.account=a.account in
        Alcotest.(check bool) "account input cleanup survives restart" removed
          (get (R.read db ~owner ~operation:prepared.operation_id)=None)) entries))
;;

let account_cleanup_rolls_back_on_checkpoint_failure () =
  let module R = S.Inputs in
  fixture (fun path -> with_db path (fun db ->
    let prepared = intent 906 in
    let owner = input_owner () in
    let input = source_input prepared in
    ignore (get (R.reserve db ~owner ~input));
    ignore (get (R.commit_prepared db ~owner ~input prepared));
    Alcotest.(check bool) "invalid namespace cannot partially retire inputs" true
      (Result.is_error (S.delete_account db ~origin:prepared.origin ~account:prepared.account
        ~input_namespaces:(List.to_seq [owner.namespace; "invalid"])));
    Alcotest.(check bool) "namespace validation rolls back earlier input deletes" true
      (Option.is_some (get (R.read db ~owner ~operation:prepared.operation_id)));
    Sqlite3.Rc.check (Sqlite3.exec db
      "CREATE TRIGGER deny_checkpoint_delete BEFORE DELETE ON asset_upload_intents BEGIN SELECT RAISE(FAIL,'synthetic delete failure'); END");
    Alcotest.(check bool) "account cleanup reports SQLite failure" true
      (Result.is_error (S.delete_account db ~origin:prepared.origin ~account:prepared.account
        ~input_namespaces:(Seq.return owner.namespace)));
    Alcotest.(check bool) "failed account cleanup preserves checkpoint" true
      (S.read db ~operation:prepared.operation_id=Ok (Some prepared));
    Alcotest.(check bool) "failed account cleanup preserves input and proof" true
      (Option.is_some (get (R.read db ~owner ~operation:prepared.operation_id)))))
;;

let input_reservation_restart_conflict_and_unknown_ack () =
  let module R=S.Inputs in
  let module P=Logseq_db_types.Asset_import.Pure_intent in
  fixture(fun path->
    let prepared=intent 850 in let input=source_input prepared in
    let sequence=with_db path(fun db->
      let saved=get(R.reserve db ~owner:(input_owner()) ~input) in
      Alcotest.(check bool) "reservation never invents Prepared" true(saved.prepared=None && saved.evidence=None);
      let same=get(R.reserve db ~owner:(input_owner()) ~input) in
      Alcotest.(check int64) "same full input idempotent" saved.sequence same.sequence;
      Alcotest.(check bool) "same operation different source is a conflict" true
        (Result.is_error(R.reserve db ~owner:(input_owner()) ~input:(source_input ~source_file:"/isolated-picker/another.png" prepared)));
      Alcotest.(check bool) "unknown input cannot ACK" true
        (Result.is_error(R.acknowledge db ~owner:(input_owner()) ~input ~evidence:"invented")); saved.sequence) in
    let db=Sqlite3.db_open ~mode:`READONLY path in
    Fun.protect ~finally:(fun()->ignore(Sqlite3.db_close db))(fun()->
      let saved=get(R.read db ~owner:(input_owner ~namespace:(P.namespace input)()) ~operation:(P.operation input)) |> Option.get in
      Alcotest.(check int64) "restart retains original sequence" sequence saved.sequence;
      Alcotest.(check string) "restart retains every canonical source byte" (P.encode input)(P.encode saved.input);
      Alcotest.(check bool) "readonly recovery stays unknown without running staging" true(saved.prepared=None);
      let page=get(R.pending db ~owner:(input_owner ~namespace:(P.namespace input)()) ~after:None ~maximum_items:1 ~maximum_bytes:32768) in
      Alcotest.(check bool) "one complete readonly pending row" true(List.length page.items=1 && page.next=None)))
;;

let input_prepared_atomic_commit_and_ack () =
  let module R=S.Inputs in
  fixture(fun path->with_db path(fun db->
    let prepared=intent 860 in let input=source_input prepared in
    ignore(get(R.reserve db ~owner:(input_owner()) ~input));
    Alcotest.(check bool) "foreign owner cannot prove adoption of this namespace input" true
      (Result.is_error(R.commit_prepared db ~owner:(input_owner()) ~input (intent ~account:"foreign-user" 860)));
    Sqlite3.Rc.check(Sqlite3.exec db "CREATE TRIGGER deny_input_evidence BEFORE UPDATE OF evidence ON overlay_intents_v1 BEGIN SELECT RAISE(FAIL,'synthetic evidence failure'); END");
    Alcotest.(check bool) "checkpoint and evidence failure is reported" true
      (Result.is_error(R.commit_prepared db ~owner:(input_owner()) ~input prepared));
    Alcotest.(check bool) "no checkpoint survives failed proof transaction" true(S.read db ~operation:prepared.operation_id=Ok None);
    let row=get(R.read db ~owner:(input_owner()) ~operation:prepared.operation_id) |> Option.get in
    Alcotest.(check bool) "reservation still unknown after rollback" true(row.prepared=None && row.evidence=None);
    Sqlite3.Rc.check(Sqlite3.exec db "DROP TRIGGER deny_input_evidence");
    let row=get(R.commit_prepared db ~owner:(input_owner()) ~input prepared) in
    let proof=Option.get row.evidence in
    Alcotest.(check bool) "actual original Prepared evidence returned" true(row.prepared=Some prepared);
    let advanced=get(I.advance prepared Local_committed) in
    get(S.save db ~expected:(Some 0) advanced);
    let same=get(R.commit_prepared db ~owner:(input_owner()) ~input prepared) in
    Alcotest.(check bool) "duplicate original proof does not downgrade upload phase" true
      (same.evidence=Some proof && S.read db ~operation:prepared.operation_id=Ok(Some advanced));
    Alcotest.(check bool) "forged proof cannot ACK" true(Result.is_error(R.acknowledge db ~owner:(input_owner()) ~input ~evidence:(proof^" ")));
    get(R.acknowledge db ~owner:(input_owner()) ~input ~evidence:proof);
    get(R.acknowledge db ~owner:(input_owner()) ~input ~evidence:proof);
    let row=get(R.read db ~owner:(input_owner()) ~operation:prepared.operation_id) |> Option.get in
    Alcotest.(check bool) "ACK retains immutable source and original proof" true(row.acknowledged && row.evidence=Some proof && row.prepared=Some prepared);
    let page=get(R.pending db ~owner:(input_owner()) ~after:None ~maximum_items:1 ~maximum_bytes:32768) in
    Alcotest.(check bool) "ACK hides row only from pending enumeration" true(page.items=[] && page.next=None)))
;;


let input_rejects_mismatched_journal_day_proof () =
  let module R=S.Inputs in
  fixture(fun path->with_db path(fun db->
  let day = 20260809 in
  let anchor =
    Option.get (Logseq_db_types.Journal_title.journal_page_anchor ~day)
  in
  let mismatched =
    get
      (I.prepare
         ~replace_reference:None
         ~operation_id:(uuid 861)
         ~origin:"https://sync.example"
         ~account:"user"
         ~graph:(uuid 1)
         ~asset:(uuid 961)
         ~version:(get (A.version ~checksum:(String.make 64 'a') ~file_type:"png"))
         ~title:"Mismatched day proof"
         ~size:4L
         ~staged_file:"staged-861"
         ~target:anchor
         ~local_mutation:(uuid 1061)
         ~metadata_mutation:(uuid 1161)
         ~journal_day:None
         ~journal_title:None)
  in
  let mismatched_input = source_input ~journal_day:(Some day) mismatched in
  ignore (get (R.reserve db ~owner:(input_owner()) ~input:mismatched_input));
  Alcotest.(check bool) "adoption rejects mismatched journal_day proof" true
    (Result.is_error
       (R.commit_prepared db ~owner:(input_owner()) ~input:mismatched_input mismatched));    ()))
;;

let input_recovery_bounds_and_legacy_conflict () =
  let module R=S.Inputs in
  fixture(fun path->with_db path(fun db->
    let namespace=String.make 64 'a' in
    let prepared=intent 870 in
    ignore(get(R.reserve db ~owner:(input_owner()) ~input:(source_input prepared)));
    ignore(get(R.reserve db ~owner:(input_owner()) ~input:(source_input(intent 871))));
    ignore(get(R.reserve db ~owner:(input_owner ~namespace:(String.make 64 'b')()) ~input:(source_input ~namespace:(String.make 64 'b')(intent 872))));
    let page=get(R.pending db ~owner:(input_owner ~namespace ()) ~after:None ~maximum_items:1 ~maximum_bytes:32768) in
    Alcotest.(check bool) "partial page has exact continuation" true(List.length page.items=1 && page.next<>None);
    let bounded=get(R.pending db ~owner:(input_owner ~namespace ()) ~after:None ~maximum_items:2 ~maximum_bytes:(R.encoded_bytes(List.hd page.items)+Logseq_db_types.Asset_import.Recovery.maximum_page_overhead+1)) in
    Alcotest.(check bool) "encoded byte boundary preserves explicit continuation" true
      (List.length bounded.items=1 && bounded.next=page.next);
    let next=get(R.pending db ~owner:(input_owner ~namespace ()) ~after:page.next ~maximum_items:1 ~maximum_bytes:32768) in
    Alcotest.(check bool) "second page reaches scoped end" true(List.length next.items=1 && next.next=None);
    Alcotest.(check bool) "unfit byte budget cannot claim empty complete" true
      (Result.is_error(R.pending db ~owner:(input_owner ~namespace ()) ~after:None ~maximum_items:2 ~maximum_bytes:32));
    let legacy=intent 873 in get(S.save db ~expected:None legacy);
    Alcotest.(check bool) "old checkpoint cannot invent complete original source bytes" true
      (Result.is_error(R.reserve db ~owner:(input_owner()) ~input:(source_input legacy)));
    let module M=Logseq_db_storage.Mutation_effect_store in
    ignore(M.prepare db ~namespace ~mutation_id:(uuid 874) ~payload:"corrupt full input" |> Result.get_ok);
    Alcotest.(check bool) "corrupt source row is an error, not empty recovery" true
      (Result.is_error(R.pending db ~owner:(input_owner ~namespace ()) ~after:next.next ~maximum_items:8 ~maximum_bytes:32768))))
;;

let input_reads_do_not_initialize_schema () =
  let module R=S.Inputs in
  fixture(fun path->
    let db=Sqlite3.db_open path in
    Fun.protect ~finally:(fun()->ignore(Sqlite3.db_close db))(fun()->
      let namespace=String.make 64 'a' in
      Alcotest.(check bool) "missing input store is known absence" true(R.read db ~owner:(input_owner ~namespace ()) ~operation:(uuid 880)=Ok None);
      let page=get(R.pending db ~owner:(input_owner ~namespace ()) ~after:None ~maximum_items:1 ~maximum_bytes:32768) in
      Alcotest.(check bool) "fresh readonly page is complete empty" true(page.items=[] && page.next=None);
      let stmt=Sqlite3.prepare db "SELECT count(*) FROM sqlite_master WHERE name='overlay_intents_v1'" in
      Fun.protect ~finally:(fun()->ignore(Sqlite3.finalize stmt))(fun()->
        Alcotest.(check bool) "schema query succeeds" true(Sqlite3.step stmt=Sqlite3.Rc.ROW);
        Alcotest.(check int) "read did not run DDL" 0(Sqlite3.column_int stmt 0)));
    let db=Sqlite3.db_open path in
    Fun.protect ~finally:(fun()->ignore(Sqlite3.db_close db))(fun()->
      Sqlite3.Rc.check(Sqlite3.exec db "CREATE TABLE overlay_intents_v1(unrelated INTEGER)");
      Alcotest.(check bool) "malformed existing input store is not absence" true
        (Result.is_error(R.read db ~owner:(input_owner()) ~operation:(uuid 880)))))
;;

let input_retirement_exact_snapshot_and_changed_ack () =
  let module R=S.Inputs in
  let namespace=String.make 64 'a' in
  fixture(fun path->with_db path(fun db->
    let prepared=intent 890 in let input=source_input prepared in
    ignore(get(R.reserve db ~owner:(input_owner()) ~input));
    let row=get(R.commit_prepared db ~owner:(input_owner()) ~input prepared) in
    let capture=get(S.capture_graph db ~namespace ~origin:prepared.origin ~account:prepared.account ~graph:prepared.graph) in
    let capture=get(S.captured_graph_of_yojson(S.captured_graph_to_yojson capture)) in
    Alcotest.(check bool) "source capture cannot be retargeted to a foreign namespace" false
      (S.captured_graph_matches capture ~namespace:(String.make 64 'b') ~origin:prepared.origin ~account:prepared.account ~graph:prepared.graph);
    get(R.acknowledge db ~owner:(input_owner()) ~input ~evidence:(Option.get row.evidence));
    Alcotest.(check bool) "changed ACK protects all original rows from stale deletion" true(Result.is_error(S.delete_captured_graph db capture));
    Alcotest.(check bool) "stale deletion rolls back checkpoint removal" true(S.read db ~operation:prepared.operation_id=Ok(Some prepared));
    let capture=get(S.capture_graph db ~namespace ~origin:prepared.origin ~account:prepared.account ~graph:prepared.graph) in
    let later=source_input(intent 891) in ignore(get(R.reserve db ~owner:(input_owner()) ~input:later));
    let foreign=source_input ~namespace:(String.make 64 'b')(intent ~account:"other" 892) in ignore(get(R.reserve db ~owner:(input_owner ~namespace:(String.make 64 'b') ~account:"other"()) ~input:foreign));
    get(S.delete_captured_graph db capture);get(S.delete_captured_graph db capture);
    Alcotest.(check bool) "only exact captured input retired" true(R.read db ~owner:(input_owner ~namespace ()) ~operation:prepared.operation_id=Ok None);
    Alcotest.(check bool) "new input survives old exact deletion" true(Option.is_some(get(R.read db ~owner:(input_owner ~namespace ()) ~operation:(uuid 891))));
    Alcotest.(check bool) "foreign namespace survives exact deletion" true
      (Option.is_some(get(R.read db ~owner:(input_owner ~namespace:(String.make 64 'b')()) ~operation:(uuid 892))))))
;;

let input_persisted_foreign_evidence_is_not_adoption () =
  let module R=S.Inputs in
  let foreign=intent ~account:"foreign-user" 885 in
  let foreign_input=source_input ~namespace:(String.make 64 'b') foreign in
  let foreign_proof=fixture(fun path->with_db path(fun db->
    let owner=input_owner ~namespace:(String.make 64 'b') ~account:"foreign-user"() in
    ignore(get(R.reserve db ~owner ~input:foreign_input));
    let row=get(R.commit_prepared db ~owner ~input:foreign_input foreign) in Option.get row.evidence)) in
  fixture(fun path->with_db path(fun db->
    let prepared=intent 885 in let input=source_input prepared in let owner=input_owner() in
    ignore(get(R.reserve db ~owner ~input));
    let stmt=Sqlite3.prepare db "UPDATE overlay_intents_v1 SET evidence=? WHERE namespace=?" in
    Fun.protect ~finally:(fun()->ignore(Sqlite3.finalize stmt))(fun()->
      Sqlite3.Rc.check(Sqlite3.bind_values stmt[TEXT foreign_proof;TEXT owner.namespace]);
      Sqlite3.Rc.check(Sqlite3.step stmt));
    Alcotest.(check bool) "foreign persisted proof cannot be read as this owner adoption" true
      (Result.is_error(R.read db ~owner ~operation:prepared.operation_id));
    Alcotest.(check bool) "foreign persisted proof cannot enter pending recovery" true
      (Result.is_error(R.pending db ~owner ~after:None ~maximum_items:1 ~maximum_bytes:32768));
    Alcotest.(check bool) "foreign persisted proof cannot ACK unknown source" true
      (Result.is_error(R.acknowledge db ~owner ~input ~evidence:foreign_proof));
    Alcotest.(check bool) "foreign persisted proof cannot be frozen for destructive retirement" true
      (Result.is_error(S.capture_graph db ~namespace:owner.namespace ~origin:owner.origin ~account:owner.account ~graph:owner.graph))))
;;

let legacy_capture_never_captures_new_input_rows () =
  let module R=S.Inputs in
  fixture(fun path->with_db path(fun db->
    let prepared=intent 886 in get(S.save db ~expected:None prepared);
    let owner=input_owner() in
    let current=get(S.capture_graph db ~namespace:owner.namespace ~origin:owner.origin ~account:owner.account ~graph:owner.graph) in
    let old_json=match S.captured_graph_to_yojson current with `Assoc fields->
      `Assoc(("version",`Int 1)::List.filter(fun(key,_)->not(List.mem key["version";"inputs";"namespace"]))fields)
      |_->assert false in
    let old=get(S.captured_graph_of_yojson old_json) in
    let fresh=source_input(intent 887) in ignore(get(R.reserve db ~owner ~input:fresh));
    get(S.delete_captured_graph db old);
    Alcotest.(check bool) "legacy manifest retires only original checkpoint" true(S.read db ~operation:prepared.operation_id=Ok None);
    Alcotest.(check bool) "legacy manifest cannot erase later source input" true
      (Option.is_some(get(R.read db ~owner ~operation:(uuid 887))))))
;;

let terminal_cleanup_both_orders_and_idempotent () =
  let module R = S.Inputs in
  fixture (fun path -> with_db path (fun db ->
    let complete = intent 700 and cancelled = intent 701 and active = intent 702 in
    let prepare (prepared : I.t) =
      let input = source_input prepared in
      ignore (get (R.reserve db ~owner:(input_owner()) ~input));
      let row = get (R.commit_prepared db ~owner:(input_owner()) ~input prepared) in
      let proof = Option.get row.evidence in
      input, proof
    in
    let complete_input, complete_proof = prepare complete in
    let cancelled_input, _ = prepare cancelled in
    let active_input, active_proof = prepare active in
    get (S.save db ~expected:(Some 0) (get (I.advance complete Local_committed)));
    let complete =
      List.fold_left (fun previous phase ->
        let next = get (I.advance previous phase) in
        get (S.save db ~expected:(Some previous.I.revision) next); next)
        (get (I.advance complete Local_committed))
        [ I.Uploading; I.Remote_stored; I.Metadata_pending; I.Complete ]
    in
    let cancelled = get (I.advance cancelled Cancelled) in
    get (S.save db ~expected:(Some 0) cancelled);
    let namespace = (input_owner ()).namespace in
    (* ACK first keeps the active proof, then terminal cleanup retires both. *)
    get (R.acknowledge db ~owner:(input_owner()) ~input:complete_input ~evidence:complete_proof);
    get (S.delete_terminal db ~expected:complete ~namespace);
    get (S.delete_terminal db ~expected:complete ~namespace);
    Alcotest.(check bool) "ACK-first terminal removes record and proof" true
      (get (S.read db ~operation:complete.operation_id) = None
       && get (R.read db ~owner:(input_owner()) ~operation:complete.operation_id) = None);
    (* Terminal first: proof is retired without waiting for a production ACK. *)
    get (S.delete_terminal db ~expected:cancelled ~namespace);
    Alcotest.(check bool) "terminal-first removes unacknowledged proof" true
      (get (S.read db ~operation:cancelled.operation_id) = None
       && get (R.read db ~owner:(input_owner()) ~operation:cancelled.operation_id) = None);
    (* Late ACK after cleanup is an idempotent no-op and cannot resurrect rows. *)
    get (R.acknowledge db ~owner:(input_owner()) ~input:cancelled_input ~evidence:"late evidence");
    Alcotest.(check bool) "late ACK leaves cleaned rows absent" true
      (get (S.read db ~operation:cancelled.operation_id) = None
       && get (R.read db ~owner:(input_owner()) ~operation:cancelled.operation_id) = None);
    Alcotest.(check bool) "nonterminal record cannot be retired as terminal" true
      (Result.is_error (S.delete_terminal db ~expected:active ~namespace));
    Alcotest.(check bool) "changed checkpoint is not deleted" true
      (Result.is_error (S.delete_terminal db ~expected:(get (I.advance active Cancelled)) ~namespace)
       && get (S.read db ~operation:complete.operation_id) = None
       && get (S.read db ~operation:active.operation_id) = Some active
       && Option.is_some (get (R.read db ~owner:(input_owner()) ~operation:active.operation_id)));
    (* Active unacknowledged proof remains intact for recovery/replay. *)
    Alcotest.(check bool) "active checkpoint and proof survive terminal cleanup" true
      (get (S.read db ~operation:active.operation_id) = Some active
       && get (R.read db ~owner:(input_owner()) ~operation:active.operation_id) <> None);
    ignore active_input;
    ignore active_proof))
;;

let legacy_upgrade_discards_legacy_preserves_compatible_and_corruption () =
  let module R = S.Inputs in
  let module M = Logseq_db_storage.Mutation_effect_store in
  fixture (fun path ->
    let compatible = intent 800 and compatible_terminal = intent 801
    and legacy = intent 810 and old_proof_intent = intent 811 in
    let owner = input_owner () in
    let namespace = owner.namespace in
    let strip = strip_json_fields in
    let legacy_input = source_input legacy in
    let old_input_bytes = strip ["journal_day"] (Logseq_db_types.Asset_import.Pure_intent.encode legacy_input) in
    let old_proof_bytes = strip ["journal_day"; "journal_title"] (I.Pure_codec.encode legacy) in
    let old_unknown_bytes = strip ["journal_day"] (Logseq_db_types.Asset_import.Pure_intent.encode (source_input old_proof_intent)) in
    let compatible_input = source_input compatible in
    let compatible_terminal_input = source_input compatible_terminal in
    with_schema_db path (fun db ->
      ignore (get (R.reserve db ~owner ~input:compatible_input));
      ignore (get (R.commit_prepared db ~owner ~input:compatible_input compatible));
      ignore (get (R.reserve db ~owner ~input:compatible_terminal_input));
      ignore (get (R.commit_prepared db ~owner ~input:compatible_terminal_input compatible_terminal));
      ignore (List.fold_left (fun previous phase ->
        let next = get (I.advance previous phase) in
        get (S.save db ~expected:(Some previous.I.revision) next); next)
        compatible_terminal [ I.Local_committed; I.Uploading; I.Remote_stored; I.Metadata_pending; I.Complete ]);
      ignore (Result.get_ok (M.prepare db ~namespace:(String.make 64 'c') ~mutation_id:(uuid 890) ~payload:"unrelated opaque bytes"));
      Sqlite3.Rc.check (Sqlite3.exec db "CREATE TABLE unrelated_kv(k TEXT PRIMARY KEY,v TEXT); INSERT INTO unrelated_kv VALUES('keep','yes')");
      let insert_legacy_intent (prepared : I.t) payload =
        let stmt = Sqlite3.prepare db "INSERT INTO asset_upload_intents(operation,origin,account,graph,revision,payload) VALUES(?,?,?,?,?,?)" in
        Fun.protect ~finally:(fun () -> ignore (Sqlite3.finalize stmt)) (fun () ->
          Sqlite3.Rc.check (Sqlite3.bind_values stmt
            [ Sqlite3.Data.TEXT (U.to_string prepared.operation_id); Sqlite3.Data.TEXT prepared.origin; Sqlite3.Data.TEXT prepared.account;
              Sqlite3.Data.TEXT (U.to_string prepared.graph); Sqlite3.Data.INT (Int64.of_int prepared.revision); Sqlite3.Data.TEXT payload ]);
          Sqlite3.Rc.check (Sqlite3.step stmt))
      in
      let old_intent_payload = strip ["journal_day"; "journal_title"] (I.Pure_codec.encode legacy) in
      insert_legacy_intent legacy old_intent_payload;
      let corrupt = intent 813 in
      insert_legacy_intent corrupt "not historical legacy corruption";
      let insert_overlay namespace mutation_id payload evidence =
        let stmt = Sqlite3.prepare db
          "INSERT INTO overlay_intents_v1(namespace,mutation_id,payload,evidence) VALUES(?,?,?,?)" in
        Fun.protect ~finally:(fun () -> ignore (Sqlite3.finalize stmt)) (fun () ->
          Sqlite3.Rc.check (Sqlite3.bind_values stmt
            [ Sqlite3.Data.TEXT namespace
            ; Sqlite3.Data.TEXT (U.to_string mutation_id)
            ; Sqlite3.Data.BLOB payload
            ; (match evidence with None -> Sqlite3.Data.NULL | Some bytes -> Sqlite3.Data.BLOB bytes) ]);
          Sqlite3.Rc.check (Sqlite3.step stmt))
      in
      insert_overlay namespace legacy.operation_id old_input_bytes (Some old_proof_bytes);
      insert_overlay namespace old_proof_intent.operation_id old_unknown_bytes None;
      insert_overlay namespace (uuid 812) old_input_bytes (Some old_proof_bytes);
      ignore (Result.get_ok (M.prepare db ~namespace:(String.make 64 'c') ~mutation_id:(uuid 891) ~payload:"unrelated corrupt json {"));
      Sqlite3.Rc.check (Sqlite3.exec db "PRAGMA user_version = 0"));
    let db = Sqlite3.db_open ~mode:`READONLY path in
    Fun.protect ~finally:(fun () -> ignore (Sqlite3.db_close db)) (fun () ->
      let count table =
        let stmt = Sqlite3.prepare db ("SELECT count(*) FROM " ^ table) in
        Fun.protect ~finally:(fun () -> ignore (Sqlite3.finalize stmt)) (fun () ->
          ignore (Sqlite3.step stmt); Sqlite3.column_int stmt 0)
      in
      let intents_before = count "asset_upload_intents" and inputs_before = count "overlay_intents_v1" in
      Alcotest.(check bool) "readonly pre-init skips legacy rows without failing" true
        (match R.pending db ~owner ~after:None ~maximum_items:8 ~maximum_bytes:32768 with
         | Ok page ->
           let operations = List.map (fun (row : R.record) -> Logseq_db_types.Asset_import.Pure_intent.operation row.input) page.items in
           page.next = None
           && List.mem compatible.operation_id operations
           && not (List.mem legacy.operation_id operations)
         | Error _ -> false);
      Alcotest.(check bool) "readonly pre-init preserves legacy rows" true
        (count "asset_upload_intents" = intents_before && count "overlay_intents_v1" = inputs_before);
      Alcotest.(check bool) "compatible readonly confirmation still works before init" true
        (match get (R.read db ~owner ~operation:compatible.operation_id) with Some _ -> true | None -> false);
      Alcotest.(check bool) "legacy readonly read is treated as absent before init" true
        (get (R.read db ~owner ~operation:legacy.operation_id) = None));
    migrate path;
    with_db path (fun db ->
      let count table =
        let stmt = Sqlite3.prepare db ("SELECT count(*) FROM " ^ table) in
        Fun.protect ~finally:(fun () -> ignore (Sqlite3.finalize stmt)) (fun () ->
          ignore (Sqlite3.step stmt); Sqlite3.column_int stmt 0)
      in
      Alcotest.(check int) "legacy purge sets migration marker" 1
        (scalar db "PRAGMA user_version");
      Alcotest.(check bool) "legacy intents discarded, compatible and terminal rows kept" true
        (get (S.read db ~operation:legacy.operation_id) = None
         && get (S.read db ~operation:compatible.operation_id) = Some compatible
         && get (S.read db ~operation:compatible_terminal.operation_id) <> None);
      Alcotest.(check bool) "unrelated corrupt checkpoint still reports its error" true
        (Result.is_error (S.read db ~operation:(uuid 813)));
      Alcotest.(check bool) "legacy proofs discarded with their rows" true
        (get (R.read db ~owner ~operation:legacy.operation_id) = None
         && get (R.read db ~owner ~operation:old_proof_intent.operation_id) = None
         && get (R.read db ~owner ~operation:(uuid 812)) = None);
      Alcotest.(check bool) "compatible unacknowledged proof preserved" true
        (match get (R.read db ~owner ~operation:compatible.operation_id) with
         | Some row -> not row.acknowledged && row.evidence = Some (I.Pure_codec.encode compatible)
         | None -> false);
      Alcotest.(check bool) "unrelated opaque overlay row preserved" true
        (Option.is_some (Result.get_ok (M.read db ~namespace:(String.make 64 'c') ~mutation_id:(uuid 890)))
         && Option.is_some (Result.get_ok (M.read db ~namespace:(String.make 64 'c') ~mutation_id:(uuid 891))));
      Alcotest.(check bool) "unrelated table preserved" true
        (let stmt = Sqlite3.prepare db "SELECT v FROM unrelated_kv WHERE k='keep'" in
         Fun.protect ~finally:(fun () -> ignore (Sqlite3.finalize stmt)) (fun () ->
           ignore (Sqlite3.step stmt); Sqlite3.column_text stmt 0 = "yes"));
      Alcotest.(check bool) "compatible input recovery still complete and bounded" true
        (let page = get (R.pending db ~owner ~after:None ~maximum_items:8 ~maximum_bytes:32768) in
         List.exists (fun (row : R.record) ->
           Logseq_db_types.Asset_import.Pure_intent.operation row.input = compatible.operation_id) page.items);
      ignore (count "overlay_intents_v1"));
    migrate path;
    with_db path (fun db ->
      Alcotest.(check bool) "upgrade cleanup is idempotent on restart" true
        (get (S.read db ~operation:compatible.operation_id) = Some compatible
         && get (S.read db ~operation:legacy.operation_id) = None));
    with_open_db (migration_path path) (fun ledger ->
      Alcotest.(check int) "legacy purge step recorded once" 1
        (scalar ledger
           ("SELECT count(*) FROM migrations WHERE name='" ^ migration_name ^ "'"))))
;;

let named_migration_fresh_database () =
  fixture (fun path ->
    migrate path;
    Alcotest.(check bool) "fresh migration leaves missing upload store missing" false
      (Sys.file_exists path);
    with_open_db (migration_path path) (fun ledger ->
      Alcotest.(check int) "fresh ledger version" 1
        (scalar ledger "PRAGMA user_version");
      Alcotest.(check int) "fresh run records migration" 1
        (scalar ledger
           ("SELECT count(*) FROM migrations WHERE name='" ^ migration_name ^ "'")));
    let checkpoint = intent 1001 in
    let legacy_payload = legacy_checkpoint_payload checkpoint in
    with_open_writable path (fun db ->
      Alcotest.(check int) "fresh writable store creates upload schema" 2
        (scalar db
           "SELECT count(*) FROM sqlite_master WHERE type='table' AND name IN \
            ('asset_upload_intents','overlay_intents_v1')");
      Alcotest.(check int) "fresh writable store sets current marker" 1
        (scalar db "PRAGMA user_version");
      insert_upload_row db checkpoint legacy_payload);
    (* Ledger loss must not replay a purge over a fresh writable store. *)
    remove_database (migration_path path);
    migrate path;
    with_open_db path (fun db ->
      Alcotest.(check int) "ledger retry preserves fresh store marker" 1
        (scalar db "PRAGMA user_version");
      Alcotest.(check int) "ledger retry does not purge fresh store rows" 1
        (scalar db "SELECT count(*) FROM asset_upload_intents");
      Alcotest.(check (option string)) "fresh row payload unchanged" (Some legacy_payload)
        (stored_payload db checkpoint.operation_id));
    with_open_db (migration_path path) (fun ledger ->
      Alcotest.(check int) "ledger retry records migration again" 1
        (scalar ledger
           ("SELECT count(*) FROM migrations WHERE name='" ^ migration_name ^ "'"))))
;;

let named_migration_preserves_existing_versioned_store () =
  fixture (fun path ->
    let kept = intent 1002 in
    let legacy_shaped = intent 1003 in
    let legacy_payload = legacy_checkpoint_payload legacy_shaped in
    with_schema_db path (fun db ->
      get (S.save db ~expected:None kept);
      insert_upload_row db legacy_shaped legacy_payload;
      exec db "PRAGMA user_version = 1");
    migrate path;
    with_open_db (migration_path path) (fun ledger ->
      Alcotest.(check int) "existing versioned store records migration" 1
        (scalar ledger
           ("SELECT count(*) FROM migrations WHERE name='" ^ migration_name ^ "'")));
    let check_preserved () =
      with_open_db path (fun db ->
        Alcotest.(check int) "existing migration marker unchanged" 1
          (scalar db "PRAGMA user_version");
        Alcotest.(check bool) "current checkpoint preserved" true
          (get (S.read db ~operation:kept.operation_id) = Some kept);
        Alcotest.(check int) "versioned store rows not purged" 2
          (scalar db "SELECT count(*) FROM asset_upload_intents");
        Alcotest.(check (option string)) "versioned row payload unchanged"
          (Some legacy_payload)
          (stored_payload db legacy_shaped.operation_id))
    in
    check_preserved ();
    migrate path;
    check_preserved ())
;;

let named_migration_failed_purge_rolls_back () =
  fixture (fun path ->
    let kept = intent 1004 in
    let legacy = intent 1005 in
    let legacy_payload = legacy_checkpoint_payload legacy in
    let legacy_input =
      Printf.sprintf
        {|{"namespace":"%s","operation":"%s","source_file":"/isolated-picker/legacy.png","file_type":"png"}|}
        (String.make 64 'a')
        (U.to_string legacy.operation_id)
    in
    with_schema_db path (fun db ->
      get (S.save db ~expected:None kept);
      insert_upload_row db legacy legacy_payload;
      let stmt =
        Sqlite3.prepare
          db
          "INSERT INTO overlay_intents_v1(namespace,mutation_id,payload,evidence) \
           VALUES(?,?,?,?)"
      in
      Fun.protect
        ~finally:(fun () -> ignore (Sqlite3.finalize stmt))
        (fun () ->
          Sqlite3.Rc.check
            (Sqlite3.bind_values
               stmt
               [ Sqlite3.Data.TEXT (String.make 64 'a')
               ; Sqlite3.Data.TEXT (U.to_string legacy.operation_id)
               ; Sqlite3.Data.BLOB legacy_input
               ; Sqlite3.Data.NULL
               ]);
          Sqlite3.Rc.check (Sqlite3.step stmt));
      exec db
        "CREATE TRIGGER deny_legacy_upload_purge BEFORE DELETE ON \
         asset_upload_intents BEGIN SELECT RAISE(FAIL, 'synthetic purge failure'); \
         END";
      exec db "PRAGMA user_version = 0");
    Alcotest.(check bool) "failed purge reports error" true
      (Result.is_error
         (Logseq_db_storage.App_migrations.run ~application_support_directory:(Filename.dirname path)));
    with_open_db path (fun db ->
      Alcotest.(check int) "failed purge leaves migration marker" 0
        (scalar db "PRAGMA user_version");
      Alcotest.(check int) "failed purge rolls back asset delete" 2
        (scalar db "SELECT count(*) FROM asset_upload_intents");
      Alcotest.(check int) "failed purge rolls back overlay delete" 1
        (scalar db "SELECT count(*) FROM overlay_intents_v1");
      Alcotest.(check bool) "compatible checkpoint preserved after failure" true
        (get (S.read db ~operation:kept.operation_id) = Some kept);
      Alcotest.(check (option string)) "legacy payload unchanged after failure"
        (Some legacy_payload)
        (stored_payload db legacy.operation_id));
    with_open_db (migration_path path) (fun ledger ->
      Alcotest.(check int) "failed step not recorded" 0
        (scalar ledger
           ("SELECT count(*) FROM migrations WHERE name='" ^ migration_name ^ "'")));
    with_open_db path (fun db -> exec db "DROP TRIGGER deny_legacy_upload_purge");
    migrate path;
    with_open_db path (fun db ->
      Alcotest.(check int) "retry sets migration marker" 1
        (scalar db "PRAGMA user_version");
      Alcotest.(check int) "retry removes legacy upload row" 1
        (scalar db "SELECT count(*) FROM asset_upload_intents");
      Alcotest.(check int) "retry removes legacy overlay row" 0
        (scalar db "SELECT count(*) FROM overlay_intents_v1");
      Alcotest.(check bool) "retry keeps compatible checkpoint" true
        (get (S.read db ~operation:kept.operation_id) = Some kept));
    with_open_db (migration_path path) (fun ledger ->
      Alcotest.(check int) "retry records migration" 1
        (scalar ledger
           ("SELECT count(*) FROM migrations WHERE name='" ^ migration_name ^ "'"))))
;;

let named_migration_record_failure_retries_committed_purge () =
  fixture (fun path ->
    let kept = intent 1006 in
    let legacy = intent 1007 in
    let legacy_payload = legacy_checkpoint_payload legacy in
    with_schema_db path (fun db ->
      get (S.save db ~expected:None kept);
      insert_upload_row db legacy legacy_payload;
      exec db "PRAGMA user_version = 0");
    with_open_db (migration_path path) (fun ledger ->
      exec ledger "CREATE TABLE migrations (name TEXT PRIMARY KEY NOT NULL)";
      exec ledger "PRAGMA user_version = 1";
      exec ledger
        "CREATE TRIGGER deny_migration_record BEFORE INSERT ON migrations BEGIN \
         SELECT RAISE(FAIL, 'synthetic ledger failure'); END");
    let failed =
      Logseq_db_storage.App_migrations.run
        ~application_support_directory:(Filename.dirname path)
    in
    Alcotest.(check bool) "ledger record failure reported" true (Result.is_error failed);
    with_open_db path (fun db ->
      Alcotest.(check int) "callback purge committed before record failure" 1
        (scalar db "PRAGMA user_version");
      Alcotest.(check int) "committed purge retains only compatible row" 1
        (scalar db "SELECT count(*) FROM asset_upload_intents");
      Alcotest.(check bool) "compatible checkpoint retained after record failure" true
        (get (S.read db ~operation:kept.operation_id) = Some kept));
    with_open_db (migration_path path) (fun ledger ->
      Alcotest.(check int) "failed ledger record not stored" 0
        (scalar ledger "SELECT count(*) FROM migrations");
      exec ledger "DROP TRIGGER deny_migration_record");
    migrate path;
    with_open_db (migration_path path) (fun ledger ->
      Alcotest.(check int) "retry records committed migration" 1
        (scalar ledger
           ("SELECT count(*) FROM migrations WHERE name='" ^ migration_name ^ "'")));
    with_open_db path (fun db ->
      Alcotest.(check int) "retry keeps single retained row" 1
        (scalar db "SELECT count(*) FROM asset_upload_intents");
      Alcotest.(check bool) "retry keeps checkpoint" true
        (get (S.read db ~operation:kept.operation_id) = Some kept));
    migrate path;
    with_open_db (migration_path path) (fun ledger ->
      Alcotest.(check int) "later run leaves ledger unchanged" 1
        (scalar ledger
           ("SELECT count(*) FROM migrations WHERE name='" ^ migration_name ^ "'"))))
;;

let app_migrations_registry_order_add_and_failure_retry () =
  fixture (fun path ->
    let root = Filename.dirname path in
    let trace = ref [] in
    let template = List.hd Logseq_db_storage.App_migrations.registry in
    let step name action =
      let renamed = { template with name } in
      { renamed with
        run =
          (fun env ->
             ignore env.Logseq_db_storage.App_migrations.application_support_directory;
             trace := name :: !trace;
             action ())
      }
    in
    let first = step "test-first" (fun () -> Ok ()) in
    let second = step "test-second" (fun () -> Ok ()) in
    let failing = ref true in
    let third =
      step "test-third" (fun () -> if !failing then Error "synthetic failure" else Ok ())
    in
    let fourth = step "test-fourth" (fun () -> Ok ()) in
    let run steps =
      Logseq_db_storage.App_migrations.run_steps
        ~application_support_directory:root steps
    in
    (match run [ first; second; third; fourth ] with
     | Ok () -> Alcotest.fail "failing registry step did not stop execution"
     | Error message ->
       Alcotest.(check bool) "failure names failing step" true (contains message "test-third");
       Alcotest.(check bool) "failure preserves callback cause" true
         (contains message "synthetic failure"));
    Alcotest.(check (list string)) "callbacks run in registry order and stop at failure"
      [ "test-third"; "test-second"; "test-first" ] !trace;
    with_open_db (migration_path path) (fun ledger ->
      Alcotest.(check int) "earlier successes recorded, failed step absent" 2
        (scalar ledger "SELECT count(*) FROM migrations");
      Alcotest.(check int) "successful first step recorded" 1
        (scalar ledger "SELECT count(*) FROM migrations WHERE name='test-first'");
      Alcotest.(check int) "later step never started" 0
        (scalar ledger "SELECT count(*) FROM migrations WHERE name='test-fourth'"));
    failing := false;
    trace := [];
    run [ first; second; third; fourth ] |> get;
    Alcotest.(check (list string)) "retry skips recorded steps and finishes remaining"
      [ "test-fourth"; "test-third" ] !trace;
    with_open_db (migration_path path) (fun ledger ->
      Alcotest.(check int) "failed step recorded after successful retry" 1
        (scalar ledger "SELECT count(*) FROM migrations WHERE name='test-third'"));
    trace := [];
    let fifth = step "test-fifth" (fun () -> Ok ()) in
    run [ first; second; third; fourth; fifth ] |> get;
    Alcotest.(check (list string)) "adding a later step runs only the new callback"
      [ "test-fifth" ] !trace;
    with_open_db (migration_path path) (fun ledger ->
      Alcotest.(check int) "registry additions append ledger rows" 5
        (scalar ledger "SELECT count(*) FROM migrations");
      Alcotest.(check int) "registry ledger version remains one" 1
        (scalar ledger "PRAGMA user_version")))
;;

let checkpoint_field_error_survives () =
  let module D = Logseq_db_types.Failure_diagnostic in
  let payload = I.Pure_codec.encode (intent 991) in
  let before = "\"title\":\"Fixture image\"" in
  let rec replace offset =
    if offset + String.length before > String.length payload then Alcotest.fail "title fixture missing"
    else if String.sub payload offset (String.length before) = before then
      String.sub payload 0 offset ^ "\"title\":[\"SECRET-invalid-title\"]"
      ^ String.sub payload (offset + String.length before)
          (String.length payload - offset - String.length before)
    else replace (offset + 1) in
  match I.Pure_codec.decode (replace 0) with
  | Ok _ -> Alcotest.fail "invalid title was accepted"
  | Error source ->
    let diagnostic = D.of_source ~operation:"restoreUploads" ~reason:"invalidContent" source in
    Alcotest.(check string) "concrete failing field" "upload-checkpoint-field-title" (D.source_class diagnostic);
    Alcotest.(check bool) "raw field value excluded" false (String.contains (D.encode diagnostic) 'S')
;;

let () =
  Alcotest.run
    "asset upload storage"
    [ ( "SQLite"
      , List.map
          (fun (n, f) -> Alcotest.test_case n `Quick f)
          [ "checkpoint field cause", checkpoint_field_error_survives
          ; "fresh named migration ledger", named_migration_fresh_database
          ; "registry order, add later and failure retry", app_migrations_registry_order_add_and_failure_retry
          ; "existing versioned store preserves checkpoints", named_migration_preserves_existing_versioned_store
          ; "failed upload purge rolls back", named_migration_failed_purge_rolls_back
          ; "ledger record failure retries committed purge", named_migration_record_failure_retries_committed_purge
          ; "terminal cleanup both orders and idempotence", terminal_cleanup_both_orders_and_idempotent
          ; "legacy upgrade discards only legacy rows", legacy_upgrade_discards_legacy_preserves_compatible_and_corruption
          ; "legacy paging uses last visible cursor", input_legacy_paging_uses_last_visible_cursor
          ; "account cleanup rollback", account_cleanup_rolls_back_on_checkpoint_failure
          ; "account cleanup retires complete inputs", account_cleanup_retires_complete_inputs
          ; "foreign persisted input evidence rejected", input_persisted_foreign_evidence_is_not_adoption
          ; "legacy manifest preserves new source records", legacy_capture_never_captures_new_input_rows
          ; "input exact retirement and changed ACK", input_retirement_exact_snapshot_and_changed_ack
          ; "input read never initializes schema", input_reads_do_not_initialize_schema
          ; "input reservation restart conflict and unknown ACK", input_reservation_restart_conflict_and_unknown_ack
          ; "input Prepared atomic transaction and ACK", input_prepared_atomic_commit_and_ack
          ; "input rejects mismatched journal_day proof", input_rejects_mismatched_journal_day_proof
          ; "input recovery bounds and legacy conflict", input_recovery_bounds_and_legacy_conflict
          ; "additive input schema and readonly reopen", input_schema_additive_and_readonly_reopen
          ; "retirement capture decode causes", retirement_capture_decode_causes
          ; "retirement preserves changed operations", exact_retirement_preserves_new_and_changed_operations
          ; "retirement restart and replacement isolation", exact_retirement_survives_restart_and_replacement
          ; "generated checkpoint validation", generated_checkpoint_validation
          ; "scoped cleanup", scoped_cleanup
          ; "restart", restart
          ; "atomic revision", atomic_revision
          ; "bounded recovery", paging
          ] )
    ]
;;
