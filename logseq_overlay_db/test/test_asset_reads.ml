module D = Logseq_overlay_db.Database
module Types = Logseq_overlay_db.Types
module T = Test_support
module G = Logseq_db_types.Graph_types
module A = Logseq_db_types.Asset_descriptor
module Transit = Transit_core.Json
module Codec = Transit_native.Transit.Json

let id n = T.uuid (Printf.sprintf "78000000-0000-4000-8000-%012d" n)
let get x = T.require_ok ~behavior:"asset discovery" x
let add n a v = Transit.Array [ Keyword "db/add"; Int (40000 + n); Keyword a; v ]

let apply database number ops =
  let transaction =
    Codec.to_string ~mode:Codec.Verbose (Transit.Array ops)
    |> Types.encoded_transaction_of_string ~maximum_bytes:4194304
    |> get
  in
  let cursor =
    Types.Server_cursor.of_int64 (Int64.of_int number)
    |> Result.map_error (fun `Negative_cursor -> "negative cursor")
    |> get
  in
  let batch =
    Types.authoritative_batch
      ~maximum_count:16
      ~maximum_bytes:4194304
      ~transactions:[ Types.authoritative_transaction ~cursor ~transaction ]
      ~through:cursor
      ~checksum:None
    |> get
  in
  let sync = D.inspect_sync database |> get in
  let preparation, crypto =
    D.begin_authoritative database ~expected:(Types.sync_view_token sync) batch |> get
  in
  let decrypted = Option.map (fun r -> r, D.unprotection_ciphertexts r) crypto in
  match D.apply_authoritative database preparation ~decrypted |> get with
  | D.Authoritative_applied _ -> ()
  | _ -> Alcotest.fail "fixture deferred"
;;

let seed database =
  let lookup name = Transit.Array [ Keyword "db/ident"; Keyword name ] in
  let asset n =
    [ add n "block/uuid" (Uuid (G.Uuid.to_string (id n)))
    ; add n "block/title" (String "Image")
    ; add n "block/tags" (lookup "logseq.class/Asset")
    ; add n "logseq.property.asset/type" (String "png")
    ; add n "logseq.property.asset/checksum" (String (String.make 64 'b'))
    ; add
        n
        "logseq.property.asset/remote-metadata"
        (Map
           [ Keyword "checksum", String (String.make 64 'a')
           ; Keyword "type", String "png"
           ])
    ]
  in
  let page n =
    [ add n "block/uuid" (Uuid (G.Uuid.to_string (id n)))
    ; add n "block/name" (String ("asset-page-" ^ string_of_int n))
    ; add n "block/title" (String "Page")
    ]
  in
  let block n parent =
    [ add n "block/uuid" (Uuid (G.Uuid.to_string (id n)))
    ; add n "block/title" (String "Block")
    ; add n "block/parent" (Int (40000 + parent))
    ; add n "block/page" (Int 40000)
    ; add n "block/order" (String ("a" ^ string_of_int n))
    ]
  in
  apply
    database
    1
    (page 0
     @ page 9
     @ block 1 0
     @ block 2 1
     @ asset 3
     @ asset 4
     @ asset 5
     @ asset 6
     @ [ add 1 "block/refs" (Int 40003)
       ; add 2 "logseq.property/asset" (Int 40004)
       ; add 1 "block/refs" (Int 40009)
       ; add 9 "logseq.property/asset" (Int 40005)
       ; add 0 "logseq.property/asset" (Int 40006)
       ])
;;

let with_snapshot database f =
  let s = D.current_snapshot database |> get in
  Fun.protect ~finally:(fun () -> D.release_snapshot s) (fun () -> f s)
;;

let collect ?(recursive = true) snapshot roots =
  let rec loop cursor acc count =
    T.require (count < 200) "asset cursor never terminates";
    let page =
      D.get_assets_under_roots snapshot ~recursive ~roots ~limit:1 ~cursor |> get
    in
    T.require (List.length page.assets <= 1) "asset page overflow";
    let acc = List.rev_append page.assets acc in
    match page.next_cursor with
    | None -> acc
    | Some _ as cursor -> loop cursor acc (count + 1)
  in
  loop None [] 0 |> List.map (fun a -> a.A.uuid) |> List.sort_uniq G.Uuid.compare
;;

let discovery database =
  seed database;
  with_snapshot database (fun snapshot ->
    Alcotest.(check bool)
      "subtree and page properties without ordinary links"
      true
      (collect snapshot [ id 0 ] = [ id 3; id 4; id 6 ]);
    Alcotest.(check bool)
      "favorite block includes descendants"
      true
      (collect snapshot [ id 1 ] = [ id 3; id 4 ]);
    match D.get_asset_descriptors snapshot [ id 3 ] |> get with
    | [ { A.source = Managed (Some version); current_checksum = Some current; _ } ] ->
      Alcotest.(check string)
        "remote descriptor selected"
        (String.make 64 'a')
        version.checksum;
      Alcotest.(check string) "pending version retained" (String.make 64 'b') current
    | _ -> Alcotest.fail "asset descriptor missing")
;;

let direct_assets database =
  seed database;
  with_snapshot database (fun snapshot ->
    Alcotest.(check bool)
      "visible page excludes descendant assets"
      true
      (collect ~recursive:false snapshot [ id 0 ] = [ id 6 ]);
    Alcotest.(check bool)
      "visible block excludes collapsed children and ordinary links"
      true
      (collect ~recursive:false snapshot [ id 1 ] = [ id 3 ]);
    Alcotest.(check bool)
      "visible asset resolves itself"
      true
      (collect ~recursive:false snapshot [ id 3 ] = [ id 3 ]);
    let first =
      D.get_assets_under_roots
        snapshot
        ~recursive:true
        ~roots:[ id 0 ]
        ~limit:1
        ~cursor:None
      |> get
    in
    Alcotest.(check bool)
      "cursor cannot change discovery scope"
      true
      (Result.is_error
         (D.get_assets_under_roots
            snapshot
            ~recursive:false
            ~roots:[ id 0 ]
            ~limit:1
            ~cursor:first.next_cursor)))
;;

let stale database =
  seed database;
  with_snapshot database (fun old ->
    let first =
      D.get_assets_under_roots old ~recursive:true ~roots:[ id 0 ] ~limit:1 ~cursor:None
      |> get
    in
    T.require (Option.is_some first.next_cursor) "missing bounded continuation";
    (match
       D.get_assets_under_roots
         old
         ~recursive:true
         ~roots:[ id 9 ]
         ~limit:1
         ~cursor:first.next_cursor
     with
     | Error (Types.Invalid_read_request _) -> ()
     | _ -> Alcotest.fail "cursor escaped selected roots");
    apply database 2 [ add 1 "block/title" (String "Changed") ];
    with_snapshot database (fun current ->
      match
        D.get_assets_under_roots
          current
          ~recursive:true
          ~roots:[ id 0 ]
          ~limit:1
          ~cursor:first.next_cursor
      with
      | Error Types.Stale_read_cursor -> ()
      | _ -> Alcotest.fail "stale cursor accepted"))
;;

let generated_asset_cursor database =
  seed database;
  with_snapshot database (fun snapshot ->
    let first =
      D.get_assets_under_roots
        snapshot
        ~recursive:true
        ~roots:[ id 0 ]
        ~limit:1
        ~cursor:None
      |> get
    in
    let cursor = Option.get first.next_cursor in
    let source = G.Cursor.to_string cursor in
    T.require
      (String.length source > 0 && source.[0] = '{')
      "asset cursor must use generated record format";
    let reject source =
      let cursor = G.Cursor.of_string source |> get in
      T.require
        (Result.is_error
           (D.get_assets_under_roots
              snapshot
              ~recursive:true
              ~roots:[ id 0 ]
              ~limit:1
              ~cursor:(Some cursor)))
        "invalid asset cursor accepted"
    in
    reject "[\"assets-v1\",\"old-version\",\"old-roots\",[]]";
    reject
      "{\"version\":\"x\",\"roots\":\"x\",\"frames\":[[\"Asset_node\",\"not-a-uuid\",-1]]}";
    T.require (Result.is_error (G.Cursor.of_string (String.make 16385 'x')))
      "oversized cursor constructor accepted")
;;

let deletion database =
  seed database;
  with_snapshot database (fun before ->
    let revision =
      match D.get_outline_blocks before [ id 1 ] |> get with
      | [ Types.Present_block b ] -> b.revision
      | _ -> Alcotest.fail "missing block"
    in
    let expected =
      D.write_precondition ~blocks:[ id 1, revision ] ~pages:[] ~scopes:[] |> get
    in
    ignore
      (D.commit_local
         database
         ~expected
         (Types.Delete_blocks { mutation_id = T.mutation_uuid 980; root = id 1 })
       |> get);
    with_snapshot database (fun after ->
      Alcotest.(check bool)
        "effective overlay excludes deleted subtree"
        true
        (collect after [ id 0 ] = [ id 6 ]));
    Alcotest.(check bool)
      "pinned projection unchanged"
      true
      (collect before [ id 0 ] = [ id 3; id 4; id 6 ]))
;;

let large_reference_set database =
  seed database;
  let class_ref = Transit.Array [ Keyword "db/ident"; Keyword "logseq.class/Asset" ] in
  let assets =
    List.init 210 (fun offset ->
      let n = 100 + offset in
      [ add n "block/uuid" (Uuid (G.Uuid.to_string (id n)))
      ; add n "block/tags" class_ref
      ; add
          n
          "logseq.property.asset/remote-metadata"
          (Map
             [ Keyword "checksum", String (String.make 64 'a')
             ; Keyword "type", String "png"
             ])
      ; add 1 "block/refs" (Int (40000 + n))
      ])
    |> List.concat
  in
  apply database 2 assets;
  with_snapshot database (fun snapshot ->
    let rec pages cursor all empty count =
      T.require (count < 1000) "large asset enumeration failed to terminate";
      let page =
        D.get_assets_under_roots snapshot ~recursive:true ~roots:[ id 0 ] ~limit:1 ~cursor
        |> get
      in
      T.require (List.length page.assets <= 1) "large query exceeded page bound";
      let all = List.rev_append page.assets all in
      let empty = empty || (page.assets = [] && Option.is_some page.next_cursor) in
      match page.next_cursor with
      | None -> all, empty
      | cursor -> pages cursor all empty (count + 1)
    in
    let all, _ = pages None [] false 0 in
    let unique = List.map (fun a -> a.A.uuid) all |> List.sort_uniq G.Uuid.compare in
    Alcotest.(check int)
      "complete references beyond UI result limits"
      213
      (List.length unique))
;;

let local_asset_import database =
  seed database;
  let version = A.version ~checksum:(String.make 64 'c') ~file_type:"png" |> get in
  let mutation =
    Types.Insert_blocks
      { mutation_id = T.mutation_uuid 990
      ; parent = id 0
      ; tree = { uuid = id 90; title = "Local image"; children = [] }
      ; initial_task_status = None ; asset = Some { replace_reference = None; version; size = 7L }
      }
  in
  let expected = T.insert_precondition database ~parent:(id 0) ~behavior:"import asset" in
  T.require
    (D.inspect_local_mutation database mutation |> get = None)
    "fresh import has a receipt";
  ignore (D.commit_local database ~expected mutation |> get);
  T.require
    (Option.is_some (D.inspect_local_mutation database mutation |> get))
    "durable import receipt missing";
  with_snapshot database (fun snapshot ->
    match D.get_asset_descriptors snapshot [ id 90 ] |> get with
    | [ { A.uuid
        ; source = Managed None
        ; current_checksum = Some checksum
        ; size = Some 7L
        ; _
        }
      ] ->
      T.require
        (uuid = id 90 && checksum = version.checksum)
        "local asset metadata differs from staged source";
      T.require
        (List.mem (id 90) (collect snapshot [ id 0 ]))
        "local asset missing from subtree"
    | _ -> Alcotest.fail "pending asset descriptor missing");
  ignore (D.commit_local database ~expected mutation |> get);
  with_snapshot database (fun snapshot ->
    T.require
      (List.length (D.get_asset_descriptors snapshot [ id 90 ] |> get) = 1)
      "duplicate import created another asset");
  let expected =
    with_snapshot database (fun snapshot ->
      match D.get_outline_blocks snapshot [ id 90 ] |> get with
      | [ Types.Present_block b ] ->
        D.write_precondition ~blocks:[ id 90, b.revision ] ~pages:[] ~scopes:[] |> get
      | _ -> Alcotest.fail "imported asset block missing")
  in
  ignore
    (D.publish_asset_metadata
       database
       ~expected
       ~mutation_id:(T.mutation_uuid 991)
       ~asset:(id 90)
       ~version
     |> get);
  with_snapshot database (fun snapshot ->
    match D.get_asset_descriptors snapshot [ id 90 ] |> get with
    | [ { A.source = Managed (Some actual); _ } ] ->
      T.require (actual = version) "published metadata differs from uploaded version"
    | _ -> Alcotest.fail "uploaded metadata missing")
;;

let local_page_asset_import database =
  let page = id 95
  and text = id 96
  and asset = id 97 in
  let expected =
    with_snapshot database (fun snapshot ->
      match D.get_pages snapshot [ page ] |> get with
      | [ Types.Missing_page { revision; _ } ] ->
        D.write_precondition ~blocks:[] ~pages:[ page, revision ] ~scopes:[] |> get
      | _ -> Alcotest.fail "local journal page unexpectedly exists")
  in
  ignore
    (D.commit_local
       database
       ~expected
       (Types.Create_journal_page
          { mutation_id = T.mutation_uuid 1200
          ; page
          ; title = "2026-10-09"
          ; journal_day = 20261009
          })
     |> get);
  let expected =
    T.insert_precondition database ~parent:page ~behavior:"local capture text"
  in
  ignore
    (D.commit_local
       database
       ~expected
       (Types.Insert_blocks
          { mutation_id = T.mutation_uuid 1201
          ; parent = page
          ; tree = { uuid = text; title = "Local capture"; children = [] }
          ; initial_task_status = None ; asset = None
          })
     |> get);
  let expected =
    with_snapshot database (fun snapshot ->
      let revision =
        match D.get_outline_blocks snapshot [ text ] |> get with
        | [ Types.Present_block block ] -> block.revision
        | _ -> Alcotest.fail "local capture text missing"
      in
      match
        D.get_structure
          snapshot
          (Types.Children { parent = text; limit = 1; cursor = None })
        |> get
      with
      | Types.Children_result { revision_scope; scope_revision; _ } ->
        D.write_precondition
          ~blocks:[ text, revision ]
          ~pages:[]
          ~scopes:[ revision_scope, scope_revision ]
        |> get
      | _ -> Alcotest.fail "local capture children missing")
  in
  let version = A.version ~checksum:(String.make 64 'e') ~file_type:"png" |> get in
  let mutation =
    Types.Insert_blocks
      { mutation_id = T.mutation_uuid 1202
      ; parent = text
      ; tree = { uuid = asset; title = "Pending local PNG"; children = [] }
      ; initial_task_status = None ; asset = Some { replace_reference = None; version; size = 11L }
      }
  in
  ignore (D.commit_local database ~expected mutation |> get);
  T.require
    (Option.is_some (D.inspect_local_mutation database mutation |> get))
    "local capture asset has no durable receipt";
  with_snapshot database (fun snapshot ->
    let descriptors = D.get_asset_descriptors snapshot [ asset ] |> get in
    (match descriptors with
     | [ { A.uuid
         ; source = Managed None
         ; current_checksum = Some checksum
         ; size = Some 11L
         ; _
         }
       ] ->
       T.require
         (G.Uuid.equal uuid asset && checksum = version.checksum)
         "local pending descriptor differs from durable import"
     | _ -> Alcotest.fail "local pending Managed None descriptor missing");
    let direct =
      D.get_assets_under_roots
        snapshot
        ~recursive:false
        ~roots:[ asset ]
        ~limit:1
        ~cursor:None
      |> get
    in
    T.require
      (direct.assets = descriptors)
      "local asset root lost its logical page ancestry";
    T.require
      (collect snapshot [ page ] = [ asset ])
      "local page subtree omitted pending asset";
    T.require
      (collect snapshot [ text ] = [ asset ])
      "local text subtree omitted pending asset";
    T.require
      (collect ~recursive:false snapshot [ page; text ] = [])
      "direct page/text query included child assets";
    T.require (collect snapshot [ id 99999 ] = []) "missing logical root became live";
    let expected =
      T.delete_precondition database ~block:text ~behavior:"delete local capture"
    in
    ignore
      (D.commit_local
         database
         ~expected
         (Types.Delete_blocks { mutation_id = T.mutation_uuid 1203; root = text })
       |> get);
    with_snapshot database (fun current ->
      T.require
        (collect current [ page; text; asset ] = [])
        "tombstoned local ancestor retained a pending asset");
    T.require
      (collect snapshot [ page ] = [ asset ])
      "local asset deletion changed pinned snapshot")
;;

let journal_asset_append database =
  let day = 20261010 in
  let anchor =
    Option.get (Logseq_db_types.Journal_title.journal_page_anchor ~day)
  in
  let asset = id 130 in
  let version = A.version ~checksum:(String.make 64 'f') ~file_type:"png" |> get in
  let mutation =
    Types.Append_journal
      { mutation_id = T.mutation_uuid 1300
      ; page = anchor
      ; title = "2026-10-10"
      ; journal_day = day
      ; root =
          { uuid = asset
          ; title = "Local journal PNG"
          ; task_status = None
          ; bot_page = None
          ; children = T.Rrbvec.empty
          }
      ; asset = Some { replace_reference = None; version; size = 13L }
      }
  in
  let expected = D.write_precondition ~blocks:[] ~pages:[] ~scopes:[] |> get in
  T.require
    (D.inspect_local_mutation database mutation |> get = None)
    "fresh journal asset append has a receipt";
  ignore (D.commit_local database ~expected mutation |> get);
  T.require
    (Option.is_some (D.inspect_local_mutation database mutation |> get))
    "journal asset append durable receipt missing";
  with_snapshot database (fun snapshot ->
    (match D.get_pages snapshot [ anchor ] |> get with
     | [ Types.Present_page { value; _ } ] ->
       T.require
         (value.page.kind = G.Journal_page { journal_day = day }
          && value.page.title = "2026-10-10")
         "journal asset append did not atomically create the day page"
     | _ -> Alcotest.fail "journal asset append missing its created day page");
    (match D.get_outline_blocks snapshot [ asset ] |> get with
     | [ Types.Present_block { value; _ } ] ->
       T.require
         (G.Uuid.equal value.block.uuid asset
          && G.Uuid.equal value.block.parent anchor
          && G.Uuid.equal value.block.page anchor
          && value.block.title = "Local journal PNG")
         "journal asset root lost its real block position"
     | _ -> Alcotest.fail "journal asset root missing");
    (match D.get_asset_descriptors snapshot [ asset ] |> get with
     | [ { A.uuid
         ; source = Managed None
         ; current_checksum = Some checksum
         ; size = Some 13L
         ; _
         } ] ->
       T.require
         (G.Uuid.equal uuid asset && checksum = version.checksum)
         "journal asset metadata differs from staged version"
     | _ -> Alcotest.fail "journal asset local descriptor missing");
    T.require
      (collect snapshot [ anchor ] = [ asset ])
      "journal asset root lost its day page ancestry");
  let sync = D.inspect_sync database |> get in
  T.require
    (List.length (Types.sync_view_submissions sync) = 1)
    "journal page and asset did not share one atomic outbox mutation";
  ignore (D.commit_local database ~expected mutation |> get);
  with_snapshot database (fun snapshot ->
    let children =
      match
        D.get_structure
          snapshot
          (Types.Children { parent = anchor; limit = 10; cursor = None })
        |> get
      with
      | Types.Children_result { items; _ } -> items
      | _ -> Alcotest.fail "journal asset children missing"
    in
    T.require
      (List.length children = 1
       && List.length
            (D.get_asset_descriptors snapshot [ asset ] |> get)
          = 1)
      "journal asset retry duplicated the block or descriptor");
  let block_expected =
    with_snapshot database (fun snapshot ->
      match D.get_outline_blocks snapshot [ asset ] |> get with
      | [ Types.Present_block block ] ->
        D.write_precondition
          ~blocks:[ asset, block.revision ]
          ~pages:[]
          ~scopes:[]
        |> get
      | _ -> Alcotest.fail "journal asset revision missing")
  in
  ignore
    (D.publish_asset_metadata
       database
       ~expected:block_expected
       ~mutation_id:(T.mutation_uuid 1301)
       ~asset
       ~version
     |> get);
  with_snapshot database (fun snapshot ->
    (match D.get_asset_descriptors snapshot [ asset ] |> get with
     | [ { A.source = Managed (Some actual); _ } ] ->
       T.require
         (actual = version)
         "journal asset published version differs from uploaded version"
     | _ -> Alcotest.fail "journal asset publication missing");
    T.require
      (List.length (D.get_asset_descriptors snapshot [ asset ] |> get) = 1
       && collect snapshot [ anchor ] = [ asset ])
      "journal asset publication duplicated or moved the block");
  let sync = D.inspect_sync database |> get in
  T.require
    (List.length (Types.sync_view_submissions sync) = 2)
    "journal asset publication did not use the same-block durable path";
  (* Existing day with a different authoritative UUID is resolved by day, not candidate UUID. *)
  let day2 = 20261011 in
  let existing = id 141 in
  let page_expected =
    with_snapshot database (fun snapshot ->
      match D.get_pages snapshot [ existing ] |> get with
      | [ Types.Missing_page { revision; _ } ] ->
        D.write_precondition ~blocks:[] ~pages:[ existing, revision ] ~scopes:[]
        |> get
      | _ -> Alcotest.fail "existing journal page unexpectedly exists")
  in
  ignore
    (D.commit_local
       database
       ~expected:page_expected
       (Types.Create_journal_page
          { mutation_id = T.mutation_uuid 1302
          ; page = existing
          ; title = "2026-10-11"
          ; journal_day = day2
          })
     |> get);
  let candidate =
    Option.get (Logseq_db_types.Journal_title.journal_page_anchor ~day:day2)
  in
  T.require (not (G.Uuid.equal candidate existing))
    "existing-day fixture candidate unexpectedly matches";
  let asset2 = id 131 in
  let mutation2 =
    Types.Append_journal
      { mutation_id = T.mutation_uuid 1303
      ; page = candidate
      ; title = "2026-10-11"
      ; journal_day = day2
      ; root =
          { uuid = asset2
          ; title = "Existing day PDF"
          ; task_status = None
          ; bot_page = None
          ; children = T.Rrbvec.empty
          }
      ; asset =
          Some
            { replace_reference = None
            ; version = A.version ~checksum:(String.make 64 'e') ~file_type:"pdf" |> get
            ; size = 603L
            }
      }
  in
  let expected = D.write_precondition ~blocks:[] ~pages:[] ~scopes:[] |> get in
  ignore (D.commit_local database ~expected mutation2 |> get);
  with_snapshot database (fun snapshot ->
    (match D.get_outline_blocks snapshot [ asset2 ] |> get with
     | [ Types.Present_block { value; _ } ] ->
       T.require
         (G.Uuid.equal value.block.parent existing
          && G.Uuid.equal value.block.page existing)
         "journal asset append assumed its candidate UUID instead of resolving by day"
     | _ -> Alcotest.fail "existing-day asset root missing");
    (match D.get_pages snapshot [ candidate ] |> get with
     | [ Types.Missing_page _ ] -> ()
     | _ -> Alcotest.fail "existing-day append created a second candidate page");
    let children =
      match
        D.get_structure
          snapshot
          (Types.Children { parent = existing; limit = 10; cursor = None })
        |> get
      with
      | Types.Children_result { items; _ } -> items
      | _ -> Alcotest.fail "existing-day children missing"
    in
    T.require
      (List.length children = 1
       && G.Uuid.equal (List.hd children).block.block.uuid asset2)
      "existing-day append did not place the asset directly at journal root");
  (* Invalid asset append metadata or occupied asset UUID fails without a write. *)
  let invalid
        ?(root : Types.append_node option)
        ?(asset : Types.asset_metadata option)
        ?(mutation_id = T.mutation_uuid 1310)
        page
    =
    Types.Append_journal
      { mutation_id
      ; page
      ; title = "Invalid"
      ; journal_day = day2
      ; root =
          (match root with
           | Some root -> root
           | None ->
             { uuid = id 132
             ; title = "Invalid asset"
             ; task_status = None
             ; bot_page = None
             ; children = T.Rrbvec.empty
             })
      ; asset =
          Some
            (match asset with
             | Some asset -> asset
             | None -> { replace_reference = None; version; size = 1L })
      }
  in
  let rejected label mutation =
    T.require
      (Result.is_error
         (D.persist_local_intent database
            ~namespace:(String.make 64 'b')
            ~payload:label
            ~expected mutation))
      "journal asset append accepted %s" label
  in
  rejected "child-bearing asset root"
    (invalid ~root:{ uuid = id 132; title = "Invalid asset"
                   ; task_status = None; bot_page = None
                   ; children = T.Rrbvec.singleton
                       ({ uuid = id 133; title = "Child"
                        ; task_status = None; bot_page = None
                        ; children = T.Rrbvec.empty } : Types.append_node)
                   }
       candidate);
  rejected "status-bearing asset root"
    (invalid ~root:{ uuid = id 132; title = "Invalid asset"
                   ; task_status = Some T.builtin_todo_uuid; bot_page = None
                   ; children = T.Rrbvec.empty }
       candidate);
  rejected "bot-addressed asset root"
    (invalid ~root:{ uuid = id 132; title = "Invalid asset"
                   ; task_status = None; bot_page = Some (id 1)
                   ; children = T.Rrbvec.empty }
       candidate);
  rejected "replacement asset root"
    (invalid ~asset:{ replace_reference = Some (id 3); version; size = 1L }
       candidate);
  rejected "oversize asset root"
    (invalid ~asset:{ replace_reference = None; version; size = 209715201L }
       candidate);
  let fresh_day = 20261012 in
  let fresh_candidate =
    Option.get (Logseq_db_types.Journal_title.journal_page_anchor ~day:fresh_day)
  in
  let duplicate mutation_id page title journal_day =
    Types.Append_journal
      { mutation_id
      ; page
      ; title
      ; journal_day
      ; root =
          { uuid = asset2
          ; title = "Duplicate journal asset"
          ; task_status = None
          ; bot_page = None
          ; children = T.Rrbvec.empty
          }
      ; asset = Some { replace_reference = None; version; size = 1L }
      }
  in
  let duplicate_rollback label mutation =
    let observed () =
      let sync = D.inspect_sync database |> get in
      with_snapshot database (fun snapshot ->
        ( D.get_pages snapshot [ fresh_candidate ] |> get
        , D.get_journals
            snapshot
            ~from_day:fresh_day
            ~through_day:fresh_day
            ~limit:10
            ~cursor:None
          |> get
        , D.get_asset_descriptors snapshot [ asset2 ] |> get
        , D.get_outline_blocks snapshot [ asset2 ] |> get
        , collect snapshot [ existing ]
        , Types.sync_view_submissions sync ))
    in
    let before = observed () in
    (match before with
     | ( [ Types.Missing_page _ ]
       , { items = []; _ }
       , [ { A.uuid
           ; source = Managed None
           ; current_checksum = Some checksum
           ; size = Some 603L
           ; _
           } ]
       , [ Types.Present_block _ ]
       , [ asset ]
       , _ :: _ ) ->
       T.require
         (G.Uuid.equal uuid asset2
          && checksum = String.make 64 'e'
          && G.Uuid.equal asset asset2)
         "%s duplicate fixture is inconsistent"
         label
     | _ -> Alcotest.failf "%s duplicate fixture is incomplete" label);
    T.require
      (match D.commit_local database ~expected mutation with
       | Error (Types.Invalid_local_mutation _) -> true
       | _ -> false)
      "%s journal asset append reused an occupied asset UUID"
      label;
    T.require (observed () = before) "%s duplicate changed rollback state" label
  in
  duplicate_rollback
    "existing-day"
    (duplicate (T.mutation_uuid 1311) candidate "2026-10-11" day2);
  duplicate_rollback
    "fresh-day"
    (duplicate (T.mutation_uuid 1312) fresh_candidate "2026-10-12" fresh_day)
;;

let restore_journal_asset_append () =
  T.with_temp_directory "journal-asset-append-restart" (fun support ->
    ignore (T.seed_mirror support);
    let dependencies = T.dependencies ~behavior:"journal asset append restart" in
    Eio_main.run (fun _ ->
      Eio.Switch.run (fun sw ->
        let open_database () =
          let inspection =
            D.inspect_mirror
              ~application_support_directory:support
              ~graph_id:T.graph_uuid
            |> get
          in
          D.open_ ~sw dependencies inspection ~graph_name:"journal append restart"
          |> get
        in
        let database = open_database () in
        journal_asset_append database;
        let before =
          Types.sync_view_submissions (D.inspect_sync database |> get)
        in
        D.close database |> get;
        let restored = open_database () in
        Fun.protect
          ~finally:(fun () -> D.close restored |> get)
          (fun () ->
             let day = 20261010 in
             let anchor =
               Option.get (Logseq_db_types.Journal_title.journal_page_anchor ~day)
             in
             with_snapshot restored (fun snapshot ->
               (match D.get_outline_blocks snapshot [ id 130 ] |> get with
                | [ Types.Present_block { value; _ } ] ->
                  T.require
                    (G.Uuid.equal value.block.uuid (id 130)
                     && G.Uuid.equal value.block.parent anchor
                     && G.Uuid.equal value.block.page anchor)
                    "reopen moved the atomic journal asset root"
                | _ -> Alcotest.fail "reopen lost the journal asset root");
               (match D.get_asset_descriptors snapshot [ id 130 ] |> get with
                | [ { A.source = Managed (Some version); size = Some 13L; _ } ] ->
                  T.require
                    (version.checksum = String.make 64 'f')
                    "reopen changed the published asset version"
                | _ -> Alcotest.fail "reopen lost the published journal asset");
               T.require
                 (collect snapshot [ anchor ] = [ id 130 ])
                 "reopen lost the journal asset placement";
               let fresh_candidate =
                 Option.get
                   (Logseq_db_types.Journal_title.journal_page_anchor ~day:20261012)
               in
               T.require
                 (match D.get_pages snapshot [ fresh_candidate ] |> get with
                  | [ Types.Missing_page _ ] -> true
                  | _ -> false)
                 "reopen exposed a rejected new day page");
             let sync = D.inspect_sync restored |> get in
             T.require
               (before <> []
                && Types.sync_view_submissions sync = before)
               "reopen duplicated or dropped journal asset submissions"))))
;;

let recycled_asset_ancestry database =
  seed database;
  apply database 2 [ add 0 "logseq.property/deleted-at" (Int64 1_788_192_000_001L) ];
  with_snapshot database (fun snapshot ->
    (match D.get_pages snapshot [ id 0 ] |> get with
     | [ Types.Present_page { value; _ } ] ->
       T.require value.page.recycled "fixture page is not recycled"
     | _ -> Alcotest.fail "recycled page missing");
    T.require (collect snapshot [ id 0; id 1 ] = []) "recycled ancestry became live";
    T.require
      (collect ~recursive:false snapshot [ id 3 ] = [ id 3 ])
      "standalone authoritative asset was lost")
;;

let cyclic_asset_ancestry database =
  seed database;
  apply database 2 [ add 1 "block/parent" (Int 40002) ];
  with_snapshot database (fun snapshot ->
    match
      D.get_assets_under_roots
        snapshot
        ~recursive:false
        ~roots:[ id 1 ]
        ~limit:1
        ~cursor:None
    with
    | Error (Types.Fatal_read_state _) -> ()
    | _ -> Alcotest.fail "cyclic ancestry did not fail explicitly")
;;

let bounded_asset_ancestry database =
  seed database;
  apply
    database
    2
    (List.init 257 (fun offset ->
       let n = 1000 + offset
       and parent = if offset = 0 then 0 else 999 + offset in
       [ add n "block/uuid" (Uuid (G.Uuid.to_string (id n)))
       ; add n "block/title" (String "Deep asset ancestor")
       ; add n "block/parent" (Int (40000 + parent))
       ; add n "block/page" (Int 40000)
       ; add n "block/order" (String "a")
       ])
     |> List.concat);
  with_snapshot database (fun snapshot ->
    match
      D.get_assets_under_roots
        snapshot
        ~recursive:false
        ~roots:[ id 1256 ]
        ~limit:1
        ~cursor:None
    with
    | Error Types.Read_limit_exceeded -> ()
    | _ -> Alcotest.fail "asset ancestry exceeded its explicit depth bound")
;;

let reuse_asset_reference database =
  seed database;
  let expected block =
    with_snapshot database (fun snapshot ->
      match D.get_outline_blocks snapshot [ block ] |> get with
      | [ Types.Present_block b ] ->
        D.write_precondition ~blocks:[ block, b.revision ] ~pages:[] ~scopes:[] |> get
      | _ -> Alcotest.fail "reference holder missing")
  in
  let before =
    with_snapshot database (fun s -> D.get_asset_descriptors s [ id 3; id 4 ] |> get)
  in
  let first_precondition = expected (id 1) in
  let link ~mutation_id ~expected ~previous ~asset =
    D.set_asset_reference database ~expected ~mutation_id ~block:(id 1) ~previous ~asset
  in
  ignore
    (link
       ~mutation_id:(T.mutation_uuid 992)
       ~expected:first_precondition
       ~previous:None
       ~asset:(id 4)
     |> get);
  with_snapshot database (fun s ->
    T.require
      (collect ~recursive:false s [ id 1 ] = [ id 3; id 4 ])
      "new reference is not discoverable";
    T.require
      (D.get_asset_descriptors s [ id 3; id 4 ] |> get = before)
      "reference reuse changed asset metadata");
  (match
     link
       ~mutation_id:(T.mutation_uuid 992)
       ~expected:first_precondition
       ~previous:None
       ~asset:(id 4)
     |> get
   with
   | Types.Local_existing (Existing_applied _) -> ()
   | _ -> Alcotest.fail "reference retry was not idempotent");
  T.require
    (Result.is_error
       (link
          ~mutation_id:(T.mutation_uuid 993)
          ~expected:(expected (id 1))
          ~previous:None
          ~asset:(id 3)))
    "stale reference intent overwrote the current reference";
  T.require
    (Result.is_error
       (link
          ~mutation_id:(T.mutation_uuid 994)
          ~expected:(expected (id 1))
          ~previous:(Some (id 4))
          ~asset:(id 9)))
    "ordinary page was accepted as an asset";
  ignore
    (link
       ~mutation_id:(T.mutation_uuid 995)
       ~expected:(expected (id 1))
       ~previous:(Some (id 4))
       ~asset:(id 3)
     |> get);
  with_snapshot database (fun s ->
    T.require
      (collect ~recursive:false s [ id 1 ] = [ id 3 ])
      "intended reference did not change";
    T.require
      (collect ~recursive:false s [ id 2 ] = [ id 4 ])
      "replacement changed another holder";
    T.require
      (D.get_asset_descriptors s [ id 3; id 4 ] |> get = before)
      "replacement mutated the old asset")
;;

let reference_pending_asset database =
  local_asset_import database;
  let expected =
    with_snapshot database (fun s ->
      match D.get_outline_blocks s [ id 1 ] |> get with
      | [ Types.Present_block holder ] ->
        D.write_precondition ~blocks:[ id 1, holder.revision ] ~pages:[] ~scopes:[] |> get
      | _ -> Alcotest.fail "holder missing")
  in
  ignore
    (D.set_asset_reference
       database
       ~expected
       ~mutation_id:(T.mutation_uuid 996)
       ~block:(id 1)
       ~previous:None
       ~asset:(id 90)
     |> get);
  with_snapshot database (fun s ->
    T.require
      (collect ~recursive:false s [ id 1 ] = [ id 3; id 90 ])
      "reference to a local asset without a remote entity was lost")
;;

let replace_asset_binary database =
  seed database;
  apply database 2 [ add 1 "logseq.property/asset" (Int 40004) ];
  let parent = id 2 in
  let version = A.version ~checksum:(String.make 64 'd') ~file_type:"pdf" |> get in
  let expected =
    with_snapshot database (fun snapshot ->
      let revision =
        match D.get_outline_blocks snapshot [ parent ] |> get with
        | [ Types.Present_block holder ] -> holder.revision
        | _ -> Alcotest.fail "replacement holder missing"
      in
      match
        D.get_structure snapshot (Types.Children { parent; limit = 1; cursor = None })
        |> get
      with
      | Types.Children_result { revision_scope; scope_revision; _ } ->
        D.write_precondition
          ~blocks:[ parent, revision ]
          ~pages:[]
          ~scopes:[ revision_scope, scope_revision ]
        |> get
      | _ -> Alcotest.fail "replacement children missing")
  in
  let old = with_snapshot database (fun s -> D.get_asset_descriptors s [ id 4 ] |> get) in
  let mutation =
    Types.Insert_blocks
      { mutation_id = T.mutation_uuid 997
      ; parent
      ; tree = { uuid = id 91; title = "Replacement PDF"; children = [] }
      ; initial_task_status = None ; asset = Some { version; size = 5L; replace_reference = Some (id 4) }
      }
  in
  let stale =
    match mutation with
    | Types.Insert_blocks fields ->
      Types.Insert_blocks
        { fields with
          asset = Some { version; size = 5L; replace_reference = Some (id 3) }
        }
    | _ -> assert false
  in
  T.require
    (Result.is_error (D.commit_local database ~expected stale))
    "stale binary replacement was accepted";
  with_snapshot database (fun s ->
    T.require
      (D.get_asset_descriptors s [ id 91 ] |> get = [])
      "failed replacement left an orphan asset");
  ignore (D.commit_local database ~expected mutation |> get);
  with_snapshot database (fun s ->
    T.require
      (collect ~recursive:false s [ parent ] = [ id 91 ])
      "binary replacement did not atomically redirect the intended reference";
    T.require
      (collect ~recursive:false s [ id 1 ] = [ id 3; id 4 ])
      "binary replacement changed another holder";
    T.require
      (D.get_asset_descriptors s [ id 4 ] |> get = old)
      "binary replacement overwrote the old asset");
  match D.commit_local database ~expected mutation |> get with
  | Types.Local_existing (Existing_applied _) -> ()
  | _ -> Alcotest.fail "binary replacement retry duplicated insertion"
;;

let reference_replan database =
  reuse_asset_reference database;
  apply database 2 [ add 1 "logseq.property/asset" (Int 40005) ];
  with_snapshot database (fun s ->
    T.require
      (collect ~recursive:false s [ id 1 ] = [ id 3; id 5 ])
      "queued replacement overwrote a remote reference edit";
    T.require
      (collect ~recursive:false s [ id 2 ] = [ id 4 ])
      "remote replanning changed another reference")
;;

let replacement_replan database =
  replace_asset_binary database;
  apply database 3 [ add 2 "logseq.property/asset" (Int 40005) ];
  with_snapshot database (fun s ->
    T.require
      (collect ~recursive:false s [ id 2 ] = [ id 5 ])
      "binary replacement overwrote remote reference";
    T.require
      (D.get_asset_descriptors s [ id 91 ] |> get = [])
      "blocked atomic replacement retained an orphan insertion")
;;

let restore_binary_replacement () =
  T.with_temp_directory "asset-replacement-restart" (fun support ->
    ignore (T.seed_mirror support);
    Eio_main.run (fun _ ->
      Eio.Switch.run (fun sw ->
        let open_db () =
          let inspection =
            D.inspect_mirror ~application_support_directory:support ~graph_id:T.graph_uuid
            |> get
          in
          D.open_
            ~sw
            (T.dependencies ~behavior:"binary replacement restart")
            inspection
            ~graph_name:"replacement restart"
          |> get
        in
        let database = open_db () in
        replace_asset_binary database;
        D.close database |> get;
        let restored = open_db () in
        Fun.protect
          ~finally:(fun () -> D.close restored |> get)
          (fun () ->
             with_snapshot restored (fun s ->
               T.require
                 (collect ~recursive:false s [ id 2 ] = [ id 91 ])
                 "restart lost the atomic replacement";
               T.require
                 (collect ~recursive:false s [ id 1 ] = [ id 3; id 4 ])
                 "restart modified another holder")))))
;;

let restore_asset_references () =
  T.with_temp_directory "asset-reference-restart" (fun support ->
    ignore (T.seed_mirror support);
    let dependencies = T.dependencies ~behavior:"asset reference restart" in
    Eio_main.run (fun _ ->
      Eio.Switch.run (fun sw ->
        let open_database () =
          let inspection =
            D.inspect_mirror ~application_support_directory:support ~graph_id:T.graph_uuid
            |> get
          in
          D.open_ ~sw dependencies inspection ~graph_name:"reference restart" |> get
        in
        let database = open_database () in
        reuse_asset_reference database;
        D.close database |> get;
        let restored = open_database () in
        Fun.protect
          ~finally:(fun () -> D.close restored |> get)
          (fun () ->
             with_snapshot restored (fun s ->
               T.require
                 (collect ~recursive:false s [ id 1 ] = [ id 3 ])
                 "restored reference differs";
               T.require
                 (collect ~recursive:false s [ id 2 ] = [ id 4 ])
                 "restored unrelated reference differs");
             apply restored 2 [ add 1 "logseq.property/asset" (Int 40005) ];
             with_snapshot restored (fun s ->
               T.require
                 (collect ~recursive:false s [ id 1 ] = [ id 3; id 5 ])
                 "restored intent overwrote remote reference")))))
;;

let restore_asset_mutations () =
  T.with_temp_directory "asset-outbox-restart" (fun support ->
    ignore (T.seed_mirror support);
    let dependencies = T.dependencies ~behavior:"asset outbox restart" in
    Eio_main.run (fun _ ->
      Eio.Switch.run (fun sw ->
        let open_database () =
          let inspection =
            D.inspect_mirror ~application_support_directory:support ~graph_id:T.graph_uuid
            |> get
          in
          D.open_ ~sw dependencies inspection ~graph_name:"asset restart" |> get
        in
        let database = open_database () in
        local_asset_import database;
        D.close database |> get;
        let restored = open_database () in
        Fun.protect
          ~finally:(fun () -> D.close restored |> get)
          (fun () ->
             with_snapshot restored (fun snapshot ->
               match D.get_asset_descriptors snapshot [ id 90 ] |> get with
               | [ { A.source = Managed (Some version); size = Some 7L; _ } ] ->
                 T.require
                   (version.checksum = String.make 64 'c')
                   "restored upload version changed";
                 T.require
                   (List.mem (id 90) (collect snapshot [ id 0 ]))
                   "restored attachment missing"
               | _ -> Alcotest.fail "asset mutations did not survive reopen")))))
;;

let property_holder_changes database register =
  seed database;
  let ident = "asset-test.property/reference" in
  let definition =
    [ add 8 "block/uuid" (Uuid (G.Uuid.to_string (id 8)))
    ; add 8 "block/title" (String "Asset reference")
    ; add 8 "block/tags" (Array [ Keyword "db/ident"; Keyword "logseq.class/Property" ])
    ; add 8 "logseq.property/type" (Keyword "node")
    ]
  in
  apply
    database
    2
    ([ add 8 "db/ident" (Keyword ident)
     ; add 8 "db/valueType" (Keyword "db.type/ref")
     ; add 8 "db/cardinality" (Keyword "db.cardinality/one")
     ; add 1 ident (Int 40006)
     ; add 9 ident (Int 40006)
     ]
     @ if register then [] else definition);
  let subscriber, predecessor = D.listen database |> get in
  D.release_snapshot predecessor;
  let changes = ref [] in
  D.activate_subscription subscriber ~notify:(fun change -> changes := change :: !changes)
  |> get;
  apply
    database
    3
    (if register
     then definition
     else
       [ Transit.Array
           [ Keyword "db/retract"
           ; Int 40008
           ; Keyword "block/tags"
           ; Array [ Keyword "db/ident"; Keyword "logseq.class/Property" ]
           ]
       ]);
  D.unlisten subscriber;
  with_snapshot database (fun snapshot ->
    T.require
      (List.mem (id 6) (collect ~recursive:false snapshot [ id 1 ]) = register)
      "property membership did not change";
    T.require
      (List.mem (id 6) (collect ~recursive:false snapshot [ id 9 ]) = register)
      "page property membership did not change");
  match !changes with
  | [ Types.Exact { block_uuids; page_uuids; _ } ] ->
    T.require (List.mem (id 1) block_uuids) "property definition omitted block holder";
    T.require (List.mem (id 9) page_uuids) "property definition omitted page holder"
  | _ -> Alcotest.fail "bounded property definition change must publish one exact event"
;;

let property_holder_overflow () =
  let behavior = "bounded property holder fanout" in
  let limits = { (T.limits ~behavior) with change_max_items = 2 } in
  T.with_database_using_limits ~behavior limits (fun database ->
    seed database;
    let ident = "asset-test.property/many" in
    apply
      database
      2
      [ add 8 "db/ident" (Keyword ident)
      ; add 8 "db/valueType" (Keyword "db.type/ref")
      ; add 8 "db/cardinality" (Keyword "db.cardinality/one")
      ; add 1 ident (Int 40005)
      ; add 2 ident (Int 40005)
      ; add 9 ident (Int 40005)
      ];
    let subscriber, predecessor = D.listen database |> get in
    let revision = (D.snapshot_version predecessor).projection_revision in
    D.release_snapshot predecessor;
    let changes = ref [] in
    D.activate_subscription subscriber ~notify:(fun change ->
      changes := change :: !changes)
    |> get;
    apply
      database
      3
      [ add 8 "block/uuid" (Uuid (G.Uuid.to_string (id 8)))
      ; add 8 "block/title" (String "Many asset references")
      ; add 8 "block/tags" (Array [ Keyword "db/ident"; Keyword "logseq.class/Property" ])
      ; add 8 "logseq.property/type" (Keyword "node")
      ];
    D.unlisten subscriber;
    T.require
      (match !changes with
       | [ Types.Projection_resync_required _ ] -> true
       | _ -> false)
      "property fanout overflow did not publish resync";
    with_snapshot database (fun snapshot ->
      T.require
        (not
           (Types.Projection_revision.equal
              revision
              (D.snapshot_version snapshot).projection_revision))
        "property fanout resync did not advance projection revision"))
;;

let asset_target_classification_budget () =
  let behavior = "bounded eligibility classification" in
  let limits = { (T.limits ~behavior) with change_max_items = 2 } in
  T.with_database_using_limits ~behavior limits (fun database ->
    apply
      database
      1
      (List.init 8 (fun n ->
         add (100 + n) "block/uuid" (Uuid (G.Uuid.to_string (id (100 + n))))));
    with_snapshot database (fun snapshot ->
      T.require
        (List.for_all
           (function
             | Types.Missing_block _ -> true
             | _ -> false)
           (D.get_outline_blocks snapshot (List.init 8 (fun n -> id (100 + n))) |> get))
        "unresolved reference stubs must not be projected blocks");
    let subscriber, predecessor = D.listen database |> get in
    let revision = (D.snapshot_version predecessor).projection_revision in
    D.release_snapshot predecessor;
    let changes = ref [] in
    D.activate_subscription subscriber ~notify:(fun change ->
      changes := change :: !changes)
    |> get;
    apply
      database
      2
      (List.init 8 (fun n -> add (100 + n) "block/title" (String "Unresolved reference")));
    D.unlisten subscriber;
    T.require
      (match !changes with
       | [ Types.Projection_resync_required _ ] -> true
       | _ -> false)
      "eligibility classification exhausted its budget without explicit resync";
    with_snapshot database (fun snapshot ->
      T.require
        (not
           (Types.Projection_revision.equal
              revision
              (D.snapshot_version snapshot).projection_revision))
        "classification resync must advance projection revision"))
;;

let negative_asset_holder_changes
      ?(property_type = "asset")
      ?(holder_page = false)
      ?(expect_resync = false)
      typed
      database
  =
  seed database;
  let attribute = if typed then "asset-test.property/negative" else "block/refs" in
  let definition =
    if typed
    then
      [ add 8 "db/ident" (Keyword attribute)
      ; add 8 "db/valueType" (Keyword "db.type/ref")
      ; add 8 "db/cardinality" (Keyword "db.cardinality/one")
      ; add 8 "block/uuid" (Uuid (G.Uuid.to_string (id 8)))
      ; add 8 "block/title" (String "Reference")
      ; add 8 "block/tags" (Array [ Keyword "db/ident"; Keyword "logseq.class/Property" ])
      ; add 8 "logseq.property/type" (Keyword property_type)
      ]
    else []
  in
  apply
    database
    2
    (definition
     @ [ add 90 "block/uuid" (Uuid (G.Uuid.to_string (id 90)))
       ; add 90 "block/name" (String "negative-assets")
       ; add 90 "block/title" (String "Page")
       ; add 91 "block/uuid" (Uuid (G.Uuid.to_string (id 91)))
       ; add 91 "block/title" (String "Hidden holder")
       ; add 91 "block/parent" (Int 40090)
       ; add 91 "block/page" (Int 40090)
       ; add 91 "block/order" (String "a")
       ; add 92 "block/uuid" (Uuid (G.Uuid.to_string (id 92)))
       ; add 92 "block/title" (String "Initially not an asset")
       ; add
           (if holder_page then 90 else 91)
           attribute
           (Array [ Keyword "block/uuid"; Uuid (G.Uuid.to_string (id 92)) ])
       ]);
  with_snapshot database (fun snapshot ->
    T.require
      (collect snapshot [ id 90 ] = [])
      "negative page must initially have no assets");
  let subscription, predecessor = D.listen database |> get in
  D.release_snapshot predecessor;
  let changes = ref [] in
  D.activate_subscription subscription ~notify:(fun change ->
    changes := change :: !changes)
  |> get;
  apply
    database
    3
    [ add 92 "block/tags" (Array [ Keyword "db/ident"; Keyword "logseq.class/Asset" ])
    ; add 92 "logseq.property.asset/type" (String "png")
    ];
  D.unlisten subscription;
  with_snapshot database (fun snapshot ->
    T.require
      (collect snapshot [ id 90 ] = [ id 92 ])
      "new asset must become discoverable");
  T.require
    (List.exists
       (function
         | Types.Projection_resync_required _ when expect_resync -> true
         | Types.Exact { block_uuids; page_uuids; _ } when not expect_resync ->
           if holder_page
           then List.mem (id 90) page_uuids
           else List.mem (id 91) block_uuids
         | _ -> false)
       !changes)
    "asset eligibility change omitted unchanged hidden reference holder"
;;

let negative_favorite_target_changes ?(link_changed = false) database =
  seed database;
  let favorite_page =
    with_snapshot database (fun snapshot ->
      Option.value
        (D.get_favorites snapshot ~limit:50 ~cursor:None |> get).favorites_page
        ~default:(id 99))
  in
  let page_fields =
    if G.Uuid.equal favorite_page (id 99)
    then
      [ add 99 "block/uuid" (Uuid (G.Uuid.to_string (id 99)))
      ; add 99 "block/name" (String "$$$favorites")
      ; add 99 "block/title" (String "Favorites")
      ]
    else []
  in
  let favorite_page_ref =
    Transit.Array [ Keyword "block/uuid"; Uuid (G.Uuid.to_string favorite_page) ]
  in
  apply
    database
    2
    (page_fields
     @ [ add 98 "block/uuid" (Uuid (G.Uuid.to_string (id 98)))
       ; add 98 "block/title" (String "")
       ; add 98 "block/parent" favorite_page_ref
       ; add 98 "block/page" favorite_page_ref
       ; add 98 "block/order" (String "a0")
       ; add 96 "block/uuid" (Uuid (G.Uuid.to_string (id 96)))
       ]
     @
     if link_changed
     then
       [ add 96 "block/title" (String "New favorite")
       ; add 96 "block/parent" (Int 40000)
       ; add 96 "block/page" (Int 40000)
       ; add 96 "block/order" (String "a1")
       ]
     else
       [ add
           98
           "block/link"
           (Array [ Keyword "block/uuid"; Uuid (G.Uuid.to_string (id 96)) ])
       ]);
  with_snapshot database (fun snapshot ->
    T.require
      ((D.get_favorites snapshot ~limit:50 ~cursor:None |> get).items = [])
      "incomplete favorite target must initially be absent");
  let subscription, predecessor = D.listen database |> get in
  D.release_snapshot predecessor;
  let changes = ref [] in
  D.activate_subscription subscription ~notify:(fun change ->
    changes := change :: !changes)
  |> get;
  apply
    database
    3
    (if link_changed
     then
       [ add
           98
           "block/link"
           (Array [ Keyword "block/uuid"; Uuid (G.Uuid.to_string (id 96)) ])
       ]
     else
       [ add 96 "block/title" (String "New favorite")
       ; add 96 "block/parent" (Int 40000)
       ; add 96 "block/page" (Int 40000)
       ; add 96 "block/order" (String "a1")
       ]);
  D.unlisten subscription;
  with_snapshot database (fun snapshot ->
    let favorites = D.get_favorites snapshot ~limit:50 ~cursor:None |> get in
    if List.length favorites.items <> 1
    then (
      let target =
        match D.get_outline_blocks snapshot [ id 96 ] |> get with
        | [ Types.Present_block { value; _ } ] ->
          Printf.sprintf
            "%s parent=%s page=%s"
            value.block.title
            (G.Uuid.to_string value.block.parent)
            (G.Uuid.to_string value.block.page)
        | _ -> "missing"
      in
      let children =
        match
          D.get_structure
            snapshot
            (Types.Children { parent = favorite_page; limit = 200; cursor = None })
          |> get
        with
        | Children_result { items; _ } -> List.length items
        | _ -> -1
      in
      Alcotest.failf
        "completed target not favorite: target=%s members=%d favoritesPage=%s"
        target
        children
        (Option.fold ~none:"none" ~some:G.Uuid.to_string favorites.favorites_page)));
  T.require
    (List.exists
       (function
         | Types.Exact { block_uuids; _ } -> List.mem (id 98) block_uuids
         | _ -> false)
       !changes)
    "target eligibility change omitted its unchanged favorite membership UUID"
;;

let () =
  Alcotest.run
    "asset reads"
    [ ( "durable asset mutations"
      , [ Alcotest.test_case "reopen pending outbox" `Quick restore_asset_mutations
        ; Alcotest.test_case "reopen atomic journal asset append" `Quick
            restore_journal_asset_append
        ; Alcotest.test_case "reopen references" `Quick restore_asset_references
        ; Alcotest.test_case "reopen replacement" `Quick restore_binary_replacement
        ] )
    ; ( "property membership changes"
      , [ T.database_case "register existing reference holders" (fun db ->
            property_holder_changes db true)
        ; T.database_case "unregister existing reference holders" (fun db ->
            property_holder_changes db false)
        ; Alcotest.test_case
            "bounded holder fanout advances revision"
            `Quick
            property_holder_overflow
        ; T.database_case
            "negative favorite target becomes valid"
            (negative_favorite_target_changes ~link_changed:false)
        ; T.database_case
            "negative favorite membership gains link"
            (negative_favorite_target_changes ~link_changed:true)
        ; T.database_case
            "negative refs holder becomes discoverable"
            (negative_asset_holder_changes false)
        ; T.database_case
            "negative typed asset holder becomes discoverable"
            (negative_asset_holder_changes true)
        ; Alcotest.test_case
            "asset eligibility classification is bounded"
            `Quick
            asset_target_classification_budget
        ; Alcotest.test_case
            "bounded negative asset fanout requires resync"
            `Quick
            (fun () ->
               let behavior = "bounded negative reference fanout" in
               let limits = { (T.limits ~behavior) with change_max_items = 2 } in
               T.with_database_using_limits
                 ~behavior
                 limits
                 (negative_asset_holder_changes ~expect_resync:true false))
        ; T.database_case
            "negative typed node holder becomes discoverable"
            (negative_asset_holder_changes ~property_type:"node" true)
        ; T.database_case
            "negative typed page holder becomes discoverable"
            (negative_asset_holder_changes ~holder_page:true true)
        ] )
    ; ( "bounded graph metadata"
      , List.map
          (fun (n, f) -> T.database_case n f)
          [ "replacement remote conflict", replacement_replan
          ; "atomic binary replacement", replace_asset_binary
          ; "reference to local asset", reference_pending_asset
          ; "reference remote conflict", reference_replan
          ; "reuse asset reference", reuse_asset_reference
          ; "direct visible assets", direct_assets
          ; "local asset import", local_asset_import
          ; "local journal capture asset ancestry", local_page_asset_import
          ; "atomic journal asset append", journal_asset_append
          ; "recycled asset ancestry", recycled_asset_ancestry
          ; "cyclic asset ancestry", cyclic_asset_ancestry
          ; "bounded asset ancestry", bounded_asset_ancestry
          ; "direct and subtree discovery", discovery
          ; "generated cursor validation", generated_asset_cursor
          ; "cursor fences", stale
          ; "effective overlay", deletion
          ; "complete large reference set", large_reference_set
          ] )
    ]
;;
